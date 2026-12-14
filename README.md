```text
  __  __             _                           _   
 |  \/  | ___  _ __ | |_ ___  ___ _ __ _ __ __ _| |_ 
 | |\/| |/ _ \| '_ \| __/ __|/ _ \ '__| '__/ _` | __|
 | |  | | (_) | | | | |_\__ \  __/ |  | | | (_| | |_ 
 |_|  |_|\___/|_| |_|\__|___/\___|_|  |_|  \__,_|\__|
                                cwmoriarty/montserrat                                               
```

# Montserrat

Mount, read, write, check, and format Linux, Windows NTFS, and archival drives on macOS 13+ (Apple Silicon and Intel) — no kernel extensions required.

## Quick Start

1. **Install Montserrat:**
   - **App download (easiest):** Download `Montserrat-<version>.dmg` from [Releases](https://github.com/cwmoriarty/montserrat/releases/latest) (Developer ID signed and notarized) and drag `Montserrat.app` to `/Applications`.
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
   *(Optional)* Enable automatic mounting when you plug in a drive:
   ```bash
   sudo montserrat daemon install
   ```
3. **Plug in your drive:** It appears in Finder under `/Volumes/<Label>`. Always use Finder's **Eject** before unplugging.

> [!NOTE]
> On macOS 15.4+, Montserrat uses Apple's built-in **FSKit** for supported drives. On macOS 13–15.3 (or for NTFS and multi-disk arrays), install [FUSE-T](https://www.fuse-t.org/): `brew install --cask macos-fuse-t/homebrew-cask/fuse-t`.

## What Montserrat Opens

| Mode | Supported Formats |
| :--- | :--- |
| **Read & Write** | `ext2`, `ext3`, `ext4`, `XFS`, `Btrfs`, `NTFS`, and opt-in clean `HFS+` (`--rw`) |
| **Read-Only** | `F2FS`, `Bcachefs`, `OpenZFS` (single-disk, stripe, mirror, RAID-Z1/Z2), multi-device `Btrfs` (`RAID0/1/1C3/1C4/10/5/6`, Zstd, degraded recovery), `ReiserFS`, `UDF`, `UFS/UFS2`, `JFS`, `SquashFS` (Zlib/Zstd), `EROFS`, `ISO9660`, `CramFS`, `ROMFS`, `Minix`, `SysV`, `Classic HFS` |
| **Backups & Containers** | `.sparsebundle`, `.backupbundle`, Time Machine `Backups.backupdb`, APFS snapshots, `LUKS1` / `LUKS2` (`PBKDF2` & `Argon2id`), `LVM2`, Linux `mdadm` `RAID-0/1/5` |
| **Recovery** | One-click diagnostic handoff to [TestDisk-NG](https://github.com/cwmoriarty/TestDisk-NG) |

## Common CLI Commands

```bash
# List connected drives and inspect a partition
montserrat list
montserrat probe /dev/disk4s1

# Mount a drive (auto read-write for ext4/XFS/Btrfs/NTFS, read-only for archival formats)
sudo montserrat mount /dev/disk4s1
sudo montserrat mount /dev/disk4s1 --read-only
sudo montserrat mount /dev/disk4s1 --rw          # opt-in read-write on clean HFS+

# Mount a multi-disk OpenZFS or Btrfs pool (RAID0/1/1C3/1C4/10/5/6 or RAID-Z1/Z2)
sudo montserrat mount /dev/disk4s1,/dev/disk5s1,/dev/disk6s1
sudo montserrat mount --ro /dev/disk4s1 --extra-dev /dev/disk5s1 --extra-dev /dev/disk6s1

# Unmount or eject safely
sudo montserrat unmount /Volumes/Data
sudo montserrat eject disk4

# Check, repair, or format a drive
sudo montserrat check /dev/disk4s1
sudo montserrat repair /dev/disk4s1
sudo montserrat format /dev/disk4s1 --type ext4 --label "Data" --flash
```

<details>
<summary>Encrypted drives (LUKS), LVM2, RAID, Time Machine backups, NFS, and Recovery</summary>

```bash
# LUKS encrypted drives
montserrat luks info /dev/disk4s2
sudo montserrat luks unlock /dev/disk4s2

# Multi-disk LVM2 and Linux mdadm RAID
montserrat lvm scan /dev/disk4s3
sudo montserrat lvm activate /dev/disk4s3 /dev/disk5s1
montserrat raid scan /dev/disk6s1
sudo montserrat raid assemble /dev/disk6s1 /dev/disk7s1 /dev/disk8s1

# .sparsebundle, .backupbundle, Backups.backupdb, and APFS snapshots
montserrat sparsebundle info /Volumes/NAS/MacBackup.sparsebundle
montserrat sparsebundle mount /Volumes/NAS/MacBackup.sparsebundle

# Recover a damaged drive with TestDisk-NG
sudo montserrat recover /dev/disk4s1

# Share a mounted volume over local NFS
sudo montserrat share-nfs /Volumes/Data

# Check installed engines
montserrat engines
```

</details>

## Safety & Design

- **Protects your Mac's internal drive:** Internal APFS, Recovery, and EFI partitions are blocked by `SafetyPolicy`.
- **Safe fallback:** Unclean or write-protected drives mount read-only so you can copy files out safely.
- **Backup superblock recovery:** Scans backup superblocks automatically when a primary superblock is damaged.
- **Flash-friendly:** Disables Spotlight indexing and `fseventsd` on mounted drives and flushes buffers cleanly on unmount and sleep.
- **Built on open engines:** Uses [legacyfs](https://github.com/cwmoriarty/legacyfs), [apple-explorer](https://github.com/cwmoriarty/apple-explorer), `e2fsprogs`, and `ntfs-3g`.

## Licensing

- Montserrat Swift codebase, [legacyfs](https://github.com/cwmoriarty/legacyfs), and [apple-explorer](https://github.com/cwmoriarty/apple-explorer): MIT License.
- Engine utilities (`e2fsprogs`, `ntfs-3g`) and optional recovery tool ([TestDisk-NG](https://github.com/cwmoriarty/TestDisk-NG)): GNU General Public License (GPL-2.0).
- FUSE-T: Free for non-commercial use.

> [!NOTE]
> *All product names, trademarks, and registered trademarks (such as DiskInternals® or Paragon®) are property of their respective owners. Reference to them does not imply endorsement or affiliation.*
