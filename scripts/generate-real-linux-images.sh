#!/usr/bin/env bash
# Generate real Linux kernel-formatted & populated disk images for cross-platform
# macOS verification of Montserrat (ext4, XFS, Btrfs Zstd, 3-disk Btrfs RAID5,
# NTFS, LUKS2 PBKDF2, and LUKS2 Argon2id).
#
# Intended to run on Ubuntu Linux (e.g. GitHub Actions ubuntu-latest) with sudo.
# Usage: ./scripts/generate-real-linux-images.sh [output-dir]
set -euo pipefail

OUT_DIR="${1:-./linux-test-images}"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

WORK="$(mktemp -d -t montserrat-linux-imgs-XXXXXX)"
MNT="$WORK/mnt"
SRC="$WORK/src"
mkdir -p "$MNT" "$SRC/subdir"

LOOPS=()
ACTIVE_MNT=""
ACTIVE_CRYPT=""

cleanup() {
    set +e
    if [ -n "$ACTIVE_MNT" ]; then
        sudo umount "$ACTIVE_MNT" >/dev/null 2>&1 || true
        ACTIVE_MNT=""
    fi
    if [ -n "$ACTIVE_CRYPT" ]; then
        sudo cryptsetup close "$ACTIVE_CRYPT" >/dev/null 2>&1 || true
        ACTIVE_CRYPT=""
    fi
    for lo in "${LOOPS[@]}"; do
        if [ -n "$lo" ]; then
            sudo losetup -d "$lo" >/dev/null 2>&1 || true
        fi
    done
    LOOPS=()
    rm -rf "$WORK"
}
trap cleanup EXIT

detach_loops() {
    for lo in "${LOOPS[@]}"; do
        if [ -n "$lo" ]; then
            sudo losetup -d "$lo"
        fi
    done
    LOOPS=()
}

umount_clean() {
    sync
    sudo umount "$MNT"
    ACTIVE_MNT=""
}

populate_mount() {
    sudo cp -a "$SRC/." "$MNT/"
    sync
}

compress_out() {
    local src_img="$1"
    local dst_name="$2"
    gzip -1 -c "$src_img" > "$OUT_DIR/${dst_name}.gz"
    rm -f "$src_img"
}

# Build deterministic test fixture payload:
# - small.txt:          63 bytes (inline / tail-packed)
# - compressible.txt:   ~262 KiB repeating text (multi-extent + Zstd compression)
# - striped.bin:        384 KiB high-entropy stream (6 x 64 KiB stripes across all 3 RAID5 disks)
# - subdir/nested.txt:  nested subdirectory file
# - link.txt:           relative symlink -> small.txt
printf 'montserrat real Linux image verification payload - small file\n' > "$SRC/small.txt"
printf 'nested directory verification payload inside subdir for montserrat\n' > "$SRC/subdir/nested.txt"
ln -s small.txt "$SRC/link.txt"

python3 - "$SRC/compressible.txt" "$SRC/striped.bin" <<'PY'
import hashlib, sys

comp_path, stripe_path = sys.argv[1], sys.argv[2]
with open(comp_path, "wb") as f:
    for i in range(4096):
        f.write(f"montserrat-compressible-line-{i:05d}-abcdefghijklmnopqrstuvwxyz0123456789\n".encode("ascii"))

with open(stripe_path, "wb") as f:
    total = 384 * 1024
    written = 0
    ctr = 0
    while written < total:
        blk = hashlib.sha256(f"montserrat-stripe-{ctr}".encode("ascii")).digest()
        take = min(len(blk), total - written)
        f.write(blk[:take])
        written += take
        ctr += 1
PY

{
    printf '%s  small.txt\n' "$(sha256sum "$SRC/small.txt" | awk '{print $1}')"
    printf '%s  compressible.txt\n' "$(sha256sum "$SRC/compressible.txt" | awk '{print $1}')"
    printf '%s  striped.bin\n' "$(sha256sum "$SRC/striped.bin" | awk '{print $1}')"
    printf '%s  subdir/nested.txt\n' "$(sha256sum "$SRC/subdir/nested.txt" | awk '{print $1}')"
} > "$OUT_DIR/expected-sha256.txt"

echo "==> Expected payload SHA-256 manifest:"
cat "$OUT_DIR/expected-sha256.txt"

# 1. ext4.img.gz
echo "==> [1/7] Generating real Linux ext4 image..."
IMG="$WORK/ext4.img"
truncate -s 32M "$IMG"
mkfs.ext4 -q -F -L EXT4_CI "$IMG"
LO0="$(sudo losetup --show -f "$IMG")"; LOOPS=("$LO0")
sudo mount -t ext4 "$LO0" "$MNT"; ACTIVE_MNT="$MNT"
populate_mount
umount_clean
detach_loops
compress_out "$IMG" "ext4.img"

# 2. xfs.img.gz (mkfs.xfs on Ubuntu 24.04 requires >= 300 MiB)
echo "==> [2/7] Generating real Linux XFS image..."
IMG="$WORK/xfs.img"
truncate -s 320M "$IMG"
mkfs.xfs -q -f -L XFS_CI "$IMG"
LO0="$(sudo losetup --show -f "$IMG")"; LOOPS=("$LO0")
sudo mount -t xfs "$LO0" "$MNT"; ACTIVE_MNT="$MNT"
populate_mount
umount_clean
detach_loops
compress_out "$IMG" "xfs.img"

# 3. btrfs-zstd.img.gz (single-device Btrfs with compress-force=zstd)
echo "==> [3/7] Generating real Linux Btrfs (compress-force=zstd) image..."
IMG="$WORK/btrfs-zstd.img"
truncate -s 256M "$IMG"
mkfs.btrfs -q -f -L BTRFS_ZSTD "$IMG"
LO0="$(sudo losetup --show -f "$IMG")"; LOOPS=("$LO0")
sudo mount -t btrfs -o compress-force=zstd "$LO0" "$MNT"; ACTIVE_MNT="$MNT"
populate_mount
umount_clean
detach_loops
compress_out "$IMG" "btrfs-zstd.img"

# 4. btrfs-raid5-d{1,2,3}.img.gz (3-disk Btrfs RAID5 -d raid5 -m raid1 with compress=zstd)
echo "==> [4/7] Generating real Linux 3-disk Btrfs RAID5 images..."
LOOPS=()
for idx in 1 2 3; do
    f="$WORK/btrfs-raid5-d${idx}.img"
    truncate -s 256M "$f"
    lo="$(sudo losetup --show -f "$f")"
    LOOPS+=("$lo")
done
sudo mkfs.btrfs -q -f -L BTRFS_RAID5 -d raid5 -m raid1 "${LOOPS[@]}"
sudo btrfs device scan "${LOOPS[@]}" >/dev/null 2>&1 || true
sudo mount -t btrfs -o compress=zstd "${LOOPS[0]}" "$MNT"; ACTIVE_MNT="$MNT"
populate_mount
umount_clean
detach_loops
for idx in 1 2 3; do
    compress_out "$WORK/btrfs-raid5-d${idx}.img" "btrfs-raid5-d${idx}.img"
done

# 5. ntfs.img.gz (mkfs.ntfs + ntfs-3g mount)
echo "==> [5/7] Generating real NTFS image via ntfs-3g..."
IMG="$WORK/ntfs.img"
truncate -s 32M "$IMG"
mkfs.ntfs -q -F -f -L NTFS_CI "$IMG"
LO0="$(sudo losetup --show -f "$IMG")"; LOOPS=("$LO0")
sudo mount -t ntfs-3g "$LO0" "$MNT"; ACTIVE_MNT="$MNT"
populate_mount
umount_clean
detach_loops
compress_out "$IMG" "ntfs.img"

# 6. luks2-pbkdf2.img.gz (LUKS2 PBKDF2 + inner ext4)
echo "==> [6/7] Generating real Linux LUKS2 (PBKDF2) + ext4 image..."
IMG="$WORK/luks2-pbkdf2.img"
truncate -s 48M "$IMG"
LO0="$(sudo losetup --show -f "$IMG")"; LOOPS=("$LO0")
printf '%s' "montserrat-ci-test" | sudo cryptsetup luksFormat \
    --batch-mode \
    --type luks2 \
    --pbkdf pbkdf2 \
    --pbkdf-force-iterations 1000 \
    --cipher aes-xts-plain64 \
    --key-size 512 \
    --sector-size 512 \
    --label LUKS2_PBKDF2 \
    "$LO0" -
MAP_NAME="montserrat_ci_pbkdf2_$$"
printf '%s' "montserrat-ci-test" | sudo cryptsetup open "$LO0" "$MAP_NAME" --key-file -
ACTIVE_CRYPT="$MAP_NAME"
sudo mkfs.ext4 -q -F -L LUKS_PBKDF2_IN "/dev/mapper/$MAP_NAME"
sudo mount -t ext4 "/dev/mapper/$MAP_NAME" "$MNT"; ACTIVE_MNT="$MNT"
populate_mount
umount_clean
sudo cryptsetup close "$MAP_NAME"
ACTIVE_CRYPT=""
detach_loops
compress_out "$IMG" "luks2-pbkdf2.img"

# 7. luks2-argon2id.img.gz (LUKS2 Argon2id + inner ext4)
echo "==> [7/7] Generating real Linux LUKS2 (Argon2id) + ext4 image..."
IMG="$WORK/luks2-argon2id.img"
truncate -s 48M "$IMG"
LO0="$(sudo losetup --show -f "$IMG")"; LOOPS=("$LO0")
printf '%s' "montserrat-ci-test" | sudo cryptsetup luksFormat \
    --batch-mode \
    --type luks2 \
    --pbkdf argon2id \
    --pbkdf-memory 32768 \
    --pbkdf-parallel 1 \
    --pbkdf-force-iterations 4 \
    --cipher aes-xts-plain64 \
    --key-size 512 \
    --sector-size 512 \
    --label LUKS2_ARGON2 \
    "$LO0" -
MAP_NAME="montserrat_ci_argon2_$$"
printf '%s' "montserrat-ci-test" | sudo cryptsetup open "$LO0" "$MAP_NAME" --key-file -
ACTIVE_CRYPT="$MAP_NAME"
sudo mkfs.ext4 -q -F -L LUKS_ARGON2_IN "/dev/mapper/$MAP_NAME"
sudo mount -t ext4 "/dev/mapper/$MAP_NAME" "$MNT"; ACTIVE_MNT="$MNT"
populate_mount
umount_clean
sudo cryptsetup close "$MAP_NAME"
ACTIVE_CRYPT=""
detach_loops
compress_out "$IMG" "luks2-argon2id.img"

echo "==> Generated compressed Linux test images in $OUT_DIR:"
ls -lh "$OUT_DIR"
