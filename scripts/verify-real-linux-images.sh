#!/usr/bin/env bash
# Verify Montserrat's real macOS binaries and C bridges against real Linux
# kernel-generated disk images produced by scripts/generate-real-linux-images.sh.
#
# Usage: ./scripts/verify-real-linux-images.sh [compressed-images-dir]
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
IN_DIR="${1:-$HERE/linux-test-images}"

if [ ! -f "$IN_DIR/expected-sha256.txt" ]; then
    echo "Error: expected-sha256.txt not found in $IN_DIR" >&2
    exit 1
fi

LEGACYFS_BIN="$HERE/dist/engines/bin/legacyfs"
MONTSERRAT_BIN="$HERE/dist/bin/montserrat"
E2FSCK_BIN="$HERE/dist/engines/sbin/e2fsck"
XFSCK_BIN="$HERE/dist/engines/sbin/xfsck"
BTRFSCK_BIN="$HERE/dist/engines/sbin/btrfsck"

for bin in "$LEGACYFS_BIN" "$MONTSERRAT_BIN" "$E2FSCK_BIN" "$XFSCK_BIN" "$BTRFSCK_BIN"; do
    if [ ! -x "$bin" ]; then
        echo "Error: required built binary missing or not executable: $bin" >&2
        exit 1
    fi
done

WORK="$(mktemp -d -t montserrat-verify-linux-XXXXXX)"
cleanup() {
    rm -rf "$WORK"
}
trap cleanup EXIT

echo "============================================================"
echo " Montserrat macOS Verification of Real Linux Disk Images"
echo "============================================================"

cp "$IN_DIR/expected-sha256.txt" "$WORK/expected-sha256.txt"

IMAGES=(
    ext4.img
    xfs.img
    btrfs-zstd.img
    btrfs-raid5-d1.img
    btrfs-raid5-d2.img
    btrfs-raid5-d3.img
    ntfs.img
    luks2-pbkdf2.img
    luks2-argon2id.img
)

echo "==> Decompressing Linux kernel-generated images..."
for img in "${IMAGES[@]}"; do
    if [ ! -f "$IN_DIR/${img}.gz" ]; then
        echo "Error: missing compressed image $IN_DIR/${img}.gz" >&2
        exit 1
    fi
    gzip -d -c "$IN_DIR/${img}.gz" > "$WORK/$img"
done

SHA_SMALL="$(awk '$2 == "small.txt" { print $1 }' "$WORK/expected-sha256.txt")"
SHA_COMP="$(awk '$2 == "compressible.txt" { print $1 }' "$WORK/expected-sha256.txt")"
SHA_STRIPE="$(awk '$2 == "striped.bin" { print $1 }' "$WORK/expected-sha256.txt")"
SHA_NESTED="$(awk '$2 == "subdir/nested.txt" { print $1 }' "$WORK/expected-sha256.txt")"

if [ -z "$SHA_SMALL" ] || [ -z "$SHA_COMP" ] || [ -z "$SHA_STRIPE" ] || [ -z "$SHA_NESTED" ]; then
    echo "Error: incomplete expected-sha256.txt" >&2
    exit 1
fi

verify_legacyfs_cat() {
    local label="$1"
    local target="$2"
    local expected_probe="$3"

    echo "==> [legacyfs] Verifying $label..."
    if [ -n "$expected_probe" ]; then
        local probe_out
        probe_out="$("$LEGACYFS_BIN" probe "$target")"
        echo "    probe: $probe_out"
        echo "$probe_out" | grep -qi "$expected_probe" || {
            echo "FAIL [$label]: probe did not contain '$expected_probe'" >&2
            exit 1
        }
    fi

    local got_small got_comp got_stripe got_nested
    got_small="$("$LEGACYFS_BIN" cat "$target" /small.txt | shasum -a 256 | awk '{print $1}')"
    got_comp="$("$LEGACYFS_BIN" cat "$target" /compressible.txt | shasum -a 256 | awk '{print $1}')"
    got_stripe="$("$LEGACYFS_BIN" cat "$target" /striped.bin | shasum -a 256 | awk '{print $1}')"
    got_nested="$("$LEGACYFS_BIN" cat "$target" /subdir/nested.txt | shasum -a 256 | awk '{print $1}')"

    [ "$got_small" = "$SHA_SMALL" ]   || { echo "FAIL [$label]: small.txt sha256 mismatch ($got_small != $SHA_SMALL)" >&2; exit 1; }
    [ "$got_comp" = "$SHA_COMP" ]     || { echo "FAIL [$label]: compressible.txt sha256 mismatch ($got_comp != $SHA_COMP)" >&2; exit 1; }
    [ "$got_stripe" = "$SHA_STRIPE" ] || { echo "FAIL [$label]: striped.bin sha256 mismatch ($got_stripe != $SHA_STRIPE)" >&2; exit 1; }
    [ "$got_nested" = "$SHA_NESTED" ] || { echo "FAIL [$label]: subdir/nested.txt sha256 mismatch ($got_nested != $SHA_NESTED)" >&2; exit 1; }

    local ext_dir="$WORK/extract"
    rm -rf "$ext_dir"
    "$LEGACYFS_BIN" extract "$target" "$ext_dir"
    local lnk
    lnk="$(readlink "$ext_dir/link.txt")"
    [ "$lnk" = "small.txt" ] || { echo "FAIL [$label]: symlink mismatch ('$lnk' != 'small.txt')" >&2; exit 1; }
    rm -rf "$ext_dir"

    echo "    [PASS] $label (all 4 payloads + symlink verified byte-for-byte)"
}

# 1. Verify legacyfs CLI on XFS, Btrfs Zstd, 3-disk Btrfs RAID5 (healthy + degraded missing disk 2)
verify_legacyfs_cat "XFS (real Linux mkfs.xfs)" "$WORK/xfs.img" "xfs"
verify_legacyfs_cat "Btrfs single (compress-force=zstd)" "$WORK/btrfs-zstd.img" "btrfs"
verify_legacyfs_cat "Btrfs 3-disk RAID5 (healthy)" \
    "$WORK/btrfs-raid5-d1.img,$WORK/btrfs-raid5-d2.img,$WORK/btrfs-raid5-d3.img" ""
verify_legacyfs_cat "Btrfs 3-disk RAID5 (degraded: missing disk 2)" \
    "$WORK/btrfs-raid5-d1.img,$WORK/btrfs-raid5-d3.img" ""

# 2. Verify fsck tools on real Linux images
echo "==> [fsck] Running e2fsck -fn on real Linux ext4.img..."
"$E2FSCK_BIN" -fn "$WORK/ext4.img"

echo "==> [fsck] Running xfsck -n on real Linux xfs.img..."
"$XFSCK_BIN" -n "$WORK/xfs.img"

echo "==> [fsck] Running btrfsck -n on real Linux btrfs-zstd.img..."
"$BTRFSCK_BIN" -n "$WORK/btrfs-zstd.img"

# 3. Verify montserrat CLI probe on every real Linux image
verify_montserrat_probe() {
    local img="$1"
    local expected_fs="$2"
    local out
    out="$("$MONTSERRAT_BIN" probe "$WORK/$img")"
    echo "    montserrat probe $img -> $(echo "$out" | grep 'File System:' | xargs)"
    echo "$out" | grep -qi "$expected_fs" || {
        echo "FAIL: montserrat probe $img did not report '$expected_fs'" >&2
        echo "$out" >&2
        exit 1
    }
}

echo "==> [montserrat CLI] Probing all real Linux images..."
verify_montserrat_probe "ext4.img" "ext4"
verify_montserrat_probe "xfs.img" "XFS"
verify_montserrat_probe "btrfs-zstd.img" "Btrfs"
verify_montserrat_probe "ntfs.img" "NTFS"
verify_montserrat_probe "luks2-pbkdf2.img" "LUKS2"
verify_montserrat_probe "luks2-argon2id.img" "LUKS2"

# 4. Run Swift/C-bridge real Linux verification tests (SuperblockProbe, CExt2FS, CCowFS, CLegacyFS, LUKS2 PBKDF2 + Argon2id)
echo "==> [swift test] Running RealLinuxImageVerificationTests against $WORK..."
(cd "$HERE" && MONTSERRAT_LINUX_IMAGES_DIR="$WORK" swift test --filter RealLinuxImageVerificationTests)

echo "============================================================"
echo " All Real Linux Disk Image Verifications Passed on macOS!"
echo "============================================================"
