```text
  __  __             _                           _   
 |  \/  | ___  _ __ | |_ ___  ___ _ __ _ __ __ _| |_ 
 | |\/| |/ _ \| '_ \| __/ __|/ _ \ '__| '__/ _` | __|
 | |  | | (_) | | | | |_\__ \  __/ |  | | | (_| | |_ 
 |_|  |_|\___/|_| |_|\__|___/\___|_|  |_|  \__,_|\__|
                                cwmoriarty/montserrat                                               
```

# Montserrat

Mount, read, write, check, and format Linux and Windows NTFS drives on macOS 13+ (Apple Silicon and Intel) with no kernel extensions.

## Quick Start

1. **Install Montserrat:**
   - **App download:** Download `Montserrat-<version>.dmg` from [Releases](https://github.com/cwmoriarty/montserrat/releases/latest) (Developer ID signed and notarized) and drag `Montserrat.app` to `/Applications`.
   - **Homebrew:**
     ```bash
     brew install --cask cwmoriarty/tap/montserrat   # menu bar app + CLI
     brew install cwmoriarty/tap/montserrat          # CLI only
     ```

     > [!NOTE]
     > If Homebrew says `Refusing to load formula ... from untrusted tap`, trust the tap once, then install again:
     > ```bash
     > brew trust cwmoriarty/tap
     > ```
2. **Open the menu bar app:**
   ```bash
   open -a Montserrat
   ```
   Enable **Launch at Login** in the menu bar popover to start Montserrat automatically using macOS Login Items (`SMAppService`).
3. **Plug in your drive (or drop a disk image):** Drives appear in Finder under `/Volumes/<Label>`, with live capacity, engine badges, and one-click inspect/terminal actions in the menu bar. You can also drag `.img`, `.iso`, `.squashfs`, `.dmg`, or `.sparsebundle` files onto the menu bar popover to mount them. Always use **Eject** before unplugging.

> [!NOTE]
> On macOS 15.4+, Montserrat uses Apple's built-in **FSKit** (`MontserratFSKit.appex` inside `Contents/Extensions/`) for ext2/3/4 and read-only Linux/Apple filesystems with no FUSE-T or root daemon required. After moving `Montserrat.app` to `/Applications`, enable **Montserrat File System** once in **System Settings → General → Login Items & Extensions → File System Extensions** (or click **Open Settings** in Montserrat Setup). On macOS 13–15.3—or for NTFS, encrypted containers, multi-disk pools, and `.sparsebundle` mounts—install [FUSE-T](https://www.fuse-t.org/): `brew install --cask macos-fuse-t/homebrew-cask/fuse-t` (free for non-commercial use).

## What Montserrat Opens

| Mode | Supported Formats | Engine |
| :--- | :--- | :--- |
| **Read & Write** | `ext2`, `ext3`, `ext4` | `e2fsprogs` (`libext2fs` / `fuse2fs`, `mke2fs`, `e2fsck`) |
| **Read & Write** | `NTFS` | `ntfs-3g` (`ntfs-3g`, `mkntfs`, `ntfsfix`) |
| **Read-Only** | `XFS`, `Btrfs` (single-disk, Zstd, multi-disk `RAID0/1/1C3/1C4/10/5/6`, degraded recovery), `OpenZFS` (single-disk, stripe, mirror, RAID-Z1/Z2), `F2FS`, `Bcachefs`, `ReiserFS`, `UDF`, `UFS/UFS2`, `JFS`, `SquashFS`, `EROFS`, `ISO9660`, `CramFS`, `ROMFS`, `Minix`, `SysV` | [legacyfs](https://github.com/cwmoriarty/legacyfs) |
| **Read-Only** | `Classic HFS`, `HFS+`, `.sparsebundle`, `.backupbundle`, Time Machine `Backups.backupdb`, APFS snapshots | [apple-explorer](https://github.com/cwmoriarty/apple-explorer) |
| **Containers (RO default)** | `LUKS1` / `LUKS2` (`PBKDF2` & `Argon2id`), `LVM2`, Linux `mdadm` `RAID-0/1/5` | `montserrat-mapper` |
| **Recovery** | One-click diagnostic handoff to [TestDisk-NG](https://github.com/cwmoriarty/TestDisk-NG) | Optional companion |

> [!IMPORTANT]
> **Eject cleanly on ext2/3/4 writes:** Both `fuse2fs` and the FSKit ext4 backend write through `libext2fs`, which does not replay live journal transactions after a sudden power loss or cable yank. Always eject before unplugging.

## Common CLI Commands

```bash
# List connected drives and inspect a partition
montserrat list
montserrat probe /dev/disk4s1

# Mount a drive (read-write for ext2/3/4 & NTFS, read-only for XFS/Btrfs/ZFS/HFS+/archival)
sudo montserrat mount /dev/disk4s1
sudo montserrat mount /dev/disk4s1 --read-only

# Mount a multi-disk OpenZFS or Btrfs pool (read-only)
sudo montserrat mount /dev/disk4s1,/dev/disk5s1,/dev/disk6s1
sudo montserrat mount --ro /dev/disk4s1 --extra-dev /dev/disk5s1 --extra-dev /dev/disk6s1

# Unmount or eject safely
sudo montserrat unmount /Volumes/Data
sudo montserrat unmount --all
sudo montserrat eject disk4

# Shell completions (zsh, bash, fish)
montserrat completions zsh > ~/.zsh/completions/_montserrat

# Check, repair, or format an ext2/3/4 or NTFS drive
sudo montserrat check /dev/disk4s1
sudo montserrat repair /dev/disk4s1
sudo montserrat format /dev/disk4s1 --type ext4 --label "Data" --flash
```

<details>
<summary>Encrypted drives (LUKS), LVM2, RAID, Time Machine backups, and Recovery</summary>

```bash
# LUKS encrypted drives (read-only by default)
montserrat luks info /dev/disk4s2
sudo montserrat luks unlock /dev/disk4s2

# Multi-disk LVM2 and Linux mdadm RAID (read-only by default)
montserrat lvm scan /dev/disk4s3
sudo montserrat lvm activate /dev/disk4s3 /dev/disk5s1
montserrat raid scan /dev/disk6s1
sudo montserrat raid assemble /dev/disk6s1 /dev/disk7s1 /dev/disk8s1

# .sparsebundle, .backupbundle, Backups.backupdb, and APFS snapshots (read-only)
montserrat sparsebundle info /Volumes/NAS/MacBackup.sparsebundle
montserrat sparsebundle mount /Volumes/NAS/MacBackup.sparsebundle

# Recover a damaged drive with TestDisk-NG
sudo montserrat recover /dev/disk4s1

# Remove a legacy v1.x montserratd LaunchDaemon after upgrading to v2.0
sudo montserrat cleanup-daemon

# Check system readiness (FSKit, FUSE-T, engines, CLI, legacy daemon)
montserrat doctor
montserrat engines
```

</details>

## Safety & Design

- **Protects your Mac's internal drive:** Internal APFS, Recovery, and EFI partitions are blocked by `SafetyPolicy`.
- **Honest read-only mode:** XFS, Btrfs, ZFS, F2FS, Bcachefs, and Apple backups mount strictly read-only so real Linux/macOS drives cannot be corrupted by partial write implementations.
- **No root LaunchDaemon:** Uses native macOS Login Items (`SMAppService`) and Apple FSKit instead of staging binaries into `/Library/Application Support/Montserrat`.
- **Backup superblock recovery:** Scans backup superblocks automatically when an ext primary superblock is damaged.
- **Flash-friendly:** Disables Spotlight indexing and `fseventsd` on mounted drives and flushes buffers on unmount and sleep.

## Licensing

- Montserrat Swift codebase, [legacyfs](https://github.com/cwmoriarty/legacyfs), and [apple-explorer](https://github.com/cwmoriarty/apple-explorer): MIT License.
- Engine utilities (`e2fsprogs`, `ntfs-3g`) and optional recovery tool ([TestDisk-NG](https://github.com/cwmoriarty/TestDisk-NG)): GNU General Public License (GPL-2.0).
- FUSE-T: Free for non-commercial use.
