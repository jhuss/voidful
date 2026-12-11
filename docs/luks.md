# LUKS Implementation Details

This document covers the LUKS (Linux Unified Key Setup) implementation for the Void Linux installer.

## Overview

LUKS provides disk encryption for target partitions. The installer supports both passphrase and keyfile authentication methods.

## cryptsetup Flow

### 1. Open LUKS Partition

Format the partition with LUKS and open the mapper device. The flow depends on which credentials are configured:

The key is always passed as **raw bytes** (via `printf '%s'` for the passphrase — no
trailing newline — or the keyfile path directly). cryptsetup keyfiles are read as raw
bytes, so the exact bytes written to a slot must match what crypttab reads at boot.

#### Passphrase Only (slot 0 = passphrase)

```bash
cryptsetup luksFormat --batch-mode --type luks2 \
    --cipher aes-xts-plain64 --key-size 512 --hash sha256 \
    --iter-time 5000 --use-random \
    --key-file <(printf '%s' "${LUKS_PASSPHRASE}") /dev/sda2
cryptsetup --batch-mode open --type luks2 \
    --key-file <(printf '%s' "${LUKS_PASSPHRASE}") /dev/sda2 luks-root
```

#### Keyfile Only (slot 0 = raw keyfile)

```bash
# The keyfile is used raw as slot 0 (no read into memory, no newline handling)
cryptsetup luksFormat --batch-mode --type luks2 \
    --cipher aes-xts-plain64 --key-size 512 --hash sha256 \
    --iter-time 5000 --use-random \
    --key-file "${LUKS_KEYFILE}" /dev/sda2
# Open with the same raw keyfile
cryptsetup --batch-mode open --type luks2 \
    --key-file "${LUKS_KEYFILE}" /dev/sda2 luks-root
```

#### Both Passphrase and Keyfile (slot 0 = passphrase, slot 1 = keyfile)

```bash
# slot 0 = passphrase
cryptsetup luksFormat --batch-mode --type luks2 \
    --cipher aes-xts-plain64 --key-size 512 --hash sha256 \
    --iter-time 5000 --use-random \
    --key-file <(printf '%s' "${LUKS_PASSPHRASE}") /dev/sda2

# slot 1 = keyfile (the passphrase authenticates the add; the keyfile is the new key)
printf '%s' "${LUKS_PASSPHRASE}" | cryptsetup luksAddKey --batch-mode \
    --key-file - /dev/sda2 "${LUKS_KEYFILE}"

# Open the mapper device (passphrase = slot 0)
printf '%s' "${LUKS_PASSPHRASE}" | cryptsetup --batch-mode open --type luks2 \
    --key-file - /dev/sda2 luks-root
```

This creates `/dev/mapper/luks-root` which is then used for formatting and mounting.

### 2. Format Filesystem

```bash
mkfs.ext4 /dev/mapper/luks-root
```

### 3. Mount LUKS Partition

```bash
mount /dev/mapper/luks-root /mnt
```

## Passphrase and Keyfile

Both `LUKS_PASSPHRASE` and `LUKS_KEYFILE` can be used independently or **together on the same LUKS partition**. The passphrase unlocks at boot (interactive console prompt); the keyfile is written to a second key slot and copied to `/etc/cryptsetup-keys/` and is used by the **runtime** (post-boot) crypttab mount — the keyfile is **not** in the initramfs, so it does **not** auto-unlock the initial boot.

### LUKS2 Multiple Key Slots

LUKS2 supports multiple key slots. Slot 0 is **always the credential that unlocks the
partition during the install and (when a passphrase is present) the interactive boot
fallback**. The keyfile slot is chosen by credential mode:

- **Passphrase only** — slot 0 = passphrase (written via `printf '%s'` to a temp file,
  no trailing newline).
- **Keyfile only** — slot 0 = the **raw keyfile** (`--key-file "${LUKS_KEYFILE}"`, used
  directly, never read into memory). crypttab points at the keyfile for the **runtime**
  (post-boot) mount. The user keyfile is **not** in the initramfs, so the initial boot
  still prompts (dracut has no key to unlock with) — the keyfile is not an
  unattended-boot mechanism.
- **Both (combined)** — slot 0 = passphrase (via `luksFormat`), slot 1 = keyfile (via
  `luksAddKey`, authenticated by the passphrase). crypttab points at the keyfile for the
  **runtime** (post-boot) mount. The user keyfile is **not** in the initramfs, so the
  initial boot prompts for the passphrase (slot 0); the keyfile (slot 1) is not tried
  by the initramfs.

The bytes written to slot 0 match what the **runtime** crypttab reads (passphrase → the
passphrase bytes; keyfile → the raw keyfile bytes). The initramfs only ever decrypts
with the passphrase (interactive prompt) or the single-prompt-mode shared keyfile; it
never reads the user keyfile.

### Passphrase

- Set via `LUKS_PASSPHRASE` environment variable before running the installer
- Written to LUKS header slot 0 during `cryptsetup luksFormat`
- Prompted at boot time via initramfs cryptsetup hook
- **Unattended mode:** Pass the passphrase via process substitution to avoid interactive prompt

### Keyfile

- Set via `LUKS_KEYFILE` environment variable before running the installer (source path on live ISO)
- Added to LUKS header in a separate slot during `cryptsetup luksAddKey`
- Copied to target's `/etc/cryptsetup-keys/` during installation
- Permissions set to `0400` via `chmod 0400` (no `chown` is run; the file is `root:root` because the installer runs as root and `cp` as root preserves root ownership)
- Referenced by the crypttab entry and used by the **runtime** (post-boot) cryptsetup mount — **not** by the initramfs (the keyfile is not baked into the initramfs, so the initial boot still prompts for the passphrase)
- **Unattended mode:** Pass the file path directly to `--key-file`
- **Important:** The keyfile must exist and be readable on the live ISO at the specified path.

#### Keyfile Copy Operation

Before entering chroot, the keyfile must be copied to the target system. The keyfile retains its original basename from the live ISO:

```bash
# Create the keyfile directory
mkdir -p "${TARGET_DIR}/etc/cryptsetup-keys/"

# Copy the keyfile from the live ISO (retains original basename)
cp "${LUKS_KEYFILE}" "${TARGET_DIR}/etc/cryptsetup-keys/$(basename "${LUKS_KEYFILE}")"

# Set restrictive permissions (no chown — root ownership comes from running as root)
chmod 0400 "${TARGET_DIR}/etc/cryptsetup-keys/$(basename "${LUKS_KEYFILE}")"
```

The keyfile is referenced by the crypttab entry and used by the **runtime** (post-boot) cryptsetup mount. It is **not** baked into the initramfs, so the initial boot still prompts for the passphrase; the keyfile automates the post-boot mount of the LUKS device.

### Configuration Scenarios

| Scenario | `LUKS_PASSPHRASE` | `LUKS_KEYFILE` | Behavior |
|----------|-------------------|----------------|----------|
| Passphrase only | Set | Unset | Prompt at boot; runtime mount prompts for the passphrase |
| Keyfile only | Unset | Set | Prompt at boot (the keyfile is not in the initramfs); runtime mount uses the keyfile non-interactively |
| Both | Set | Set | Prompt for the passphrase at boot (the keyfile is not in the initramfs); runtime mount uses the keyfile non-interactively |

**Multiple LUKS partitions + passphrase only** (the most common setup): the installer
generates a single shared keyfile on the target (see [Single-Prompt Mode](#single-prompt-mode-multiple-luks-partitions-same-passphrase)),
so the boot prompt appears **once**, not once per partition. The passphrase still
exists in LUKS slot 0 of every partition, so typing the passphrase manually at the
prompt (e.g. if the keyfile is missing) also works.

## Mount Order

1. Open LUKS with `cryptsetup open` (creates `/dev/mapper/luks-<name>`)
2. Format mapper device with `mkfs.*`
3. Create mount point with `mkdir -p /mnt/<mount>`
4. Mount `/dev/mapper/luks-<name>` to mount point

## LUKS + Btrfs Subvolumes

When combining LUKS encryption with Btrfs subvolumes, the mount order is critical. Each btrfs partition is mounted by `_mount_btrfs_partition()` (see `docs/partitioning.md`): the raw LUKS mapper device is mounted temporarily to create the subvolume, then unmounted and remounted with `subvol=<name>`.

### Step-by-Step

1. **Open LUKS** with `cryptsetup open` (creates `/dev/mapper/luks-<name>`; LUKS names are derived from the mount point via `_luks_name_from_mount`: `/` → `luks-root`, `/home` → `luks-home`).
2. **Mount the root btrfs partition FIRST**: mount the mapper to a temporary location, create its subvolume (`@`) if it does not yet exist (an existing one is reused), unmount the temporary location, then mount with `subvol=@` at `${TARGET_DIR}`.
3. **Mount the remaining partitions shallowest-first** (a parent is always mounted before anything nested inside it). Each partition's mount point directory is created **right before its mount**, so a nested mount point (e.g. `/boot/efi`) lands on the already-mounted parent partition (e.g. `/boot`), not in the rootfs. Btrfs partitions use the temporary-mount → create subvolume → mount subvolume sequence (e.g. `/home` with `subvol=@home`); non-btrfs partitions are mounted directly.
4. **Unmount deepest-first** (nested mount points before their parents, then the root), then close the LUKS mappers. See `docs/partitioning.md` (Unmount Order).

## Pre-Install Unmount (Reinstall / Reuse)

When re-running over a previous install on the same disk, `stage_partition()` first runs `_pre_install_unmount()` (in `install.sh`) so the pipeline's `cryptsetup open` does not fail with "Device already exists". It performs four best-effort steps, in order:

1. **Unmount existing raw partitions** of the target disk (`umount -f`).
2. **Unmount LUKS sub-device mounts of the target disk, deepest-first** — every mount point whose source is a `luks-*` mapper owned by the target disk (found in `/proc/mounts`), nested paths before their parents, exactly like `_teardown()`. This runs **before** the mapper close in step 3: closing a mapper that still has mounted subvolumes fails with "device is busy", the close is only a warning, and the mapper name stays allocated — so the next `cryptsetup open` of the same name fails with "Device already exists".
3. **Close existing `luks-*` mappers** of the target disk (`cryptsetup close`, best-effort).
4. **Swap off** any active swap backed by the target disk's partitions.

**Mapper ownership check:** a mapper counts as belonging to the target disk if *either* its resolved backing path (`readlink -f`) starts with the disk name, *or* `lsblk -lno NAME,PKNAME` lists the mapper as a child of one of the disk's partitions (the mapper's `PKNAME` matches `<disk-base><n>`). The `--list` (`-l`) flag is required: without it, `lsblk` prints a tree-decorated representation (child lines start with `|` or `` ` ``), the flat `NAME`/`PKNAME` columns do not align to field 1, and the mapper is silently missed. The `lsblk` check is the one that actually matches in practice: under eudev, `/dev/mapper/luks-*` is a symlink to the `dm-*` node, so the path prefix check alone silently misses and the mapper would be left open.

The same routine is gated on **reuse mode** (`REUSE_MODE=true`), which is derived from the config when a `REUSE` partition is declared (see `docs/GLOSSARY.md` section 14 and `.scratch/reuse-partitions/spec.md`), so that previously mounted state on kept `REUSE` partitions is cleared before the pipeline proceeds. Every step is best-effort: a failure logs a warning and the pipeline continues (the subsequent `wipefs`/`sfdisk`/format steps make stale state irrelevant for wiped partitions).

## REUSE: Pre-existing LUKS Container

When a `REUSE` partition is LUKS, the installer **never re-formats the container** — `format_luks_partitions` skips `REUSE` rows before `luksFormat` (log: "Reusing LUKS container … identity verified at mapping, skipping LUKS format"). Instead, the mapping step (`map_partitions_for_reuse`, which runs before any write) verifies and opens the pre-existing container:

1. **Container check** — the on-disk partition's fs type must be `crypto_LUKS` (`REUSE mismatch on <mount> (/dev/<name>) — fs: expected 'crypto_LUKS', on-disk is '<actual>'`).
2. **Open the mapper** — if `luks-<name>` is not already active, `_luks_open_with_credentials` opens it:
   - **passphrase first** (`printf '%s' "${LUKS_PASSPHRASE}" | cryptsetup --batch-mode open --key-file - <device> luks-<name>` — raw bytes, no trailing newline, no `--type` so both `luks1` and `luks2` headers are accepted);
   - **keyfile fallback** when `LUKS_KEYFILE` is set and readable;
   - if neither succeeds: a hard error (`REUSE LUKS open failed on <mount> (/dev/<name>) — wrong passphrase or no matching key (mapper: luks-<name>)`); in report mode the failure is recorded and the check continues, in production the run aborts.
3. **Inner fs check** — `blkid` on the opened mapper must match the config's `--fs` (`REUSE mismatch on <mount> (/dev/mapper/<name>) — inner fs: expected 'X', on-disk is 'Y'`), mirroring the plain (non-LUKS) fs check.

Opening a container is **reversible device-mapper state only — no disk writes**. A wrong passphrase aborts the run before any write, so a failed `REUSE`+LUKS run leaves the disk byte-identical (asserted by the e2e harness). The opened mappers stay active for the rest of the run, which is why:

- `open_luks_partitions` runs the combined-credential `luksAddKey` (slot 1 = keyfile, passphrase authenticates) **unconditionally** before the open guard — for `REUSE` rows this re-adds the keyfile to the pre-existing container (a duplicate key is a warning, not an error);
- `open_luks_partitions` skips the `cryptsetup open` **only when `REUSE_MODE=true` and the mapper is already active** (i.e. opened at mapping). Fresh installs keep the hard fail on a pre-existing mapper — an active `luks-<name>` there masks a different partition;
- the post-open mapper-existence check (`[[ -e /dev/mapper/luks-<name> ]]`) still runs in both modes.

**Foreign-disk containers (cross-disk REUSE).** A `REUSE` row on a disk other than `TARGET_DISK` (`--disk <path>`, checks 17–18 in `docs/configuration.md`) follows the same contract: the container is resolved by its `crypto_LUKS` UUID within that disk's partitions, opened with the same credentials, and the inner fs is verified. The mapper name is derived from the mount point (`luks-<name>`), so crypttab/fstab entries reference it exactly as for a same-disk container (example: `configs/machine-reuse.conf`, `/home` on a second disk).

## crypttab Configuration

LUKS partitions require a `/etc/crypttab` entry for initramfs decryption. The UUID must be sourced from the **raw block device** (not `/dev/mapper/`). `_setup_crypttab()` selects the keyfile column per credential mode:

| Mode | Keyfile column |
|------|----------------|
| Single-prompt mode (2+ LUKS partitions, `LUKS_PASSPHRASE` set, `LUKS_KEYFILE` unset) | `/etc/cryptsetup-keys/luks-shared.key` |
| `LUKS_KEYFILE` set (any other mode) | `/etc/cryptsetup-keys/<basename of LUKS_KEYFILE>` |
| Passphrase only, single LUKS partition | `none` (interactive prompt at boot) |

```bash
# Single-prompt mode: the shared keyfile is written by _write_shared_luks_keyfile()
echo "luks-root UUID=$(blkid -s UUID -o value /dev/sda2) /etc/cryptsetup-keys/luks-shared.key luks" >> "${TARGET_DIR}/etc/crypttab"

# Keyfile mode: the user-supplied keyfile is copied by _copy_luks_keyfile()
echo "luks-root UUID=$(blkid -s UUID -o value /dev/sda2) /etc/cryptsetup-keys/luks.key luks" >> "${TARGET_DIR}/etc/crypttab"

# Passphrase-only mode (single LUKS partition): interactive prompt
echo "luks-root UUID=$(blkid -s UUID -o value /dev/sda2) none luks" >> "${TARGET_DIR}/etc/crypttab"
```

In every mode the `luks` option keeps the interactive passphrase fallback available: if the keyfile is missing at boot, cryptsetup prompts for the passphrase stored in LUKS slot 0.

## fstab Configuration

The installer generates `/etc/fstab` using **UUIDs** for all partitions. For LUKS partitions, the UUID is read from the mapper device (which exposes the filesystem UUID of the decrypted content):

```
UUID=<luks-root-uuid>     /       btrfs  defaults,subvol=@   0 2
UUID=<boot-partition-uuid> /boot  ext4   defaults                      0 2
UUID=<luks-home-uuid>     /home   btrfs  defaults,subvol=@home        0 2
UUID=<efi-partition-uuid>  /boot/efi vfat defaults                    0 2
```

- **LUKS mapper names** are derived from the mount point via `_luks_name_from_mount` (`/` → `luks-root`, `/home` → `luks-home`), matching the names used in `crypttab`.
- **Btrfs subvolumes**: when a partition is defined with `--subvol`, the fstab entry includes `subvol=<name>` in its mount options. Without it, the default (top-level) subvolume would be mounted, which does not contain `@`/`@home`.

The `crypttab` entry handles the mapping from UUID to `/dev/mapper/luks-<name>`, so the fstab only needs the UUID.

## Chroot Preparation

Before entering chroot: ensure `/dev/mapper/luks-<name>` is mounted at the target mount point and mount required filesystems (`proc`, `sys`, `dev`, `devpts`, `efivarfs` for UEFI).

## Initramfs / dracut

LUKS decryption at boot requires proper initramfs configuration via dracut. The approach differs between LUKS and non-LUKS systems:

### LUKS Systems

The installer uses **Approach 1: unencrypted /boot**. GRUB reads the kernel and initramfs from the unencrypted boot partition. The initramfs handles LUKS decryption via the `rd.luks.*` kernel parameters.

1. Write `hostonly_cmdline=no` to `${TARGET_DIR}/etc/dracut.conf.d/hostonly.conf`. This keeps dracut in host-only mode (so the `crypt` module and LUKS support are included) but **suppresses dracut's automatic kernel command-line generation** — with it on, dracut would synthesize its own `rd.luks.uuid=` entries for every `/dev/mapper/luks-*` device it detects (with dracut's own default naming), which collide with the explicit `rd.luks.uuid=` / `rd.luks.name=` parameters the installer writes to GRUB. With `hostonly_cmdline=no`, dracut also skips its automatic `initqueue` `finished` checks, so the installer provides the mapper-wait check itself (step 2 below).
2. Stage the LUKS boot files in `${TARGET_DIR}/.voidful-dracut/` (`_generate_luks_boot_files`): the two voidful udev rules (`69-voidful-blkid.rules`, `71-voidful-dm-uuid.rules`) in **all** LUKS modes — see [Staged Udev Rules](#staged-udev-rules-all-luks-modes) — plus, in single-prompt mode only (`_luks_single_prompt`), a udev rule, an unlock script, and a `finished` hook — see [Single-Prompt Mode](#single-prompt-mode-multiple-luks-partitions-same-passphrase) for what each contains.
3. Build the LUKS kernel command line (`_build_luks_cmdline`: `rd.luks.uuid=<uuid>` for the root partition in single-prompt mode, one `rd.luks.uuid=<uuid>` per LUKS partition otherwise, plus `rd.luks.name=<uuid>=luks-<name>` to pin the mapper name, plus `root=/dev/mapper/luks-root` for a LUKS root, plus `rootflags=subvol=<subvol>` for a btrfs root with a subvolume).
4. Run `dracut --force --add crypt --add-drivers ahci -i <staging>/<file> /usr/lib/dracut/<target> …` (one `-i` per staged file) to rebuild the initramfs with LUKS support — **without passing the command line to dracut** (see below) — then remove the staging directory.

The `crypt` module (module `90crypt`) handles LUKS decryption and processes `/etc/crypttab`. In Void Linux's dracut, LUKS support is built into the `crypt` module — there is no separate `luks` module. The `--add-drivers ahci` ensures the AHCI disk driver is included for disk detection.

**Why `rd.luks.*` instead of `cryptdevice=`:** the kernel parameter dracut's `parse-crypt` hook actually consumes is `rd.luks.uuid` (see [Kernel Command Line](#kernel-command-line)). `cryptdevice=` is a kernel (dm-crypt) parameter, not a dracut one: in dracut 105 (Void's dracut) it is never read, so an initramfs built with only `cryptdevice=` parameters never decrypts the root. The installer therefore emits `rd.luks.uuid=`/`rd.luks.name=` (which also fixes boot for the single-partition LUKS case, which previously had no working `rd.luks` entry at all).

**Why GRUB is the single source of the LUKS cmdline:** dracut's `parse-crypt` hook
generates the LUKS udev rules from the kernel command line (`rd.luks.uuid`,
PARTUUID, SERIAL, or `rd.auto`) at **boot time**; `getcmdline` assembles that line
by concatenating the initramfs's `/etc/cmdline.d/*`, `/etc/cmdline`, and the
kernel's `/proc/cmdline`. The installer therefore writes the command line to
`GRUB_CMDLINE_LINUX` — the kernel receives the `rd.luks.*`/`root`/`rootflags`
parameters exactly once, from GRUB — and builds the initramfs without baking the
same string into `/etc/cmdline.d/`. Baking it there too would duplicate every
parameter: `parse-crypt` would iterate `rd.luks.uuid` **twice**, and its
`_cryptgetargsname` accumulates the mapper name per occurrence, producing a doubled
name (e.g. `luksname="luks-root luks-root"`) that `cryptroot-ask` rejects with an
`[: Illegal number: luks-root` dash error (inoffensive — the system still boots and
prompts once — but visible noise on every boot). `hostonly_cmdline=no` (step 1)
additionally keeps dracut from auto-generating its own `cmdline.d` entries from
`/etc/crypttab` at build time, so GRUB stays the only decrypt source at boot.

**Serial console (`console=ttyS0`) is e2e-only:** `_build_luks_cmdline` appends
`console=ttyS0` only when `VOIDFUL_SERIAL_CONSOLE=1` (injected by
`tests/qemu_boot_test.sh`, whose console feeder answers the prompt on the VM's
serial pty). On real hardware the variable is unset, the parameter is absent from
the kernel cmdline and from `GRUB_CMDLINE_LINUX`, and the kernel's active console
stays the default (vga/EFI video) — the prompt appears on the physical screen. (An
unconditional `console=ttyS0` makes the unconnected serial port the active console,
so the prompt is printed where no one can see it and the screen freezes after GRUB.)

### Non-LUKS Systems

Run `dracut --no-hostonly --force` to rebuild the initramfs from the cloned system without host-specific modules.

> **Important:** Do not mix `--no-hostonly` CLI flag with `hostonly=yes` in the config file. Use one approach or the other, not both.

## Boot Process (Approach 1: Unencrypted /boot)

The boot flow for LUKS-encrypted root with unencrypted /boot:

```
BIOS/UEFI
  ↓
GRUB (reads from unencrypted /boot or /boot/efi)
  ↓
vmlinuz + initramfs (read from unencrypted /boot)
  ↓
initramfs executes dracut → reads rd.luks.* from kernel cmdline
  ↓
69-voidful-blkid.rules probes the LUKS partitions (sets ID_FS_TYPE/ID_FS_UUID —
the ISO's eudev rules only probe cciss/nbd)
  ↓
the 70-luks-<name>.rules file 30-parse-crypt.sh generated at build time
(requires ID_FS_TYPE==crypto_LUKS + a UUID match) queues the root device →
cryptsetup prompts ONCE (single-prompt mode)
  ↓
root LUKS opens → /dev/mapper/luks-root → 66-voidful-crypt.rules queues the unlock script
  ↓
unlock script temporarily mounts the open root read-only, opens the remaining
LUKS partitions with the shared keyfile → /dev/mapper/luks-home, ...
  ↓
each opened mapper fires a change event → 59-persistent-storage-dm.rules imports
DM_UUID → 71-voidful-dm-uuid.rules creates the /dev/disk/by-id/dm-uuid-*
symlinks → the per-uuid finished check appended at build time passes
  ↓
the custom 90-voidful-crypt.sh finished hook sees all mappers present → boot loop ends
  ↓
kernel mounts /dev/mapper/luks-root / (subvol from rootflags, when the root is a btrfs subvolume)
  ↓
runit's mount service runs `mount -a` → mounts remaining fstab entries (e.g. /home with subvol=@home)
```

### Kernel Command Line

The `rd.luks.uuid` parameter tells the initramfs which partition to decrypt, and `rd.luks.name` pins the mapper name. dracut's `parse-crypt` hook creates one udev rule per `rd.luks.uuid` value, so a LUKS partition **without** an `rd.luks.uuid` parameter is never touched by dracut at boot — which is exactly what single-prompt mode relies on for the non-root partitions (they are unlocked by the installer's own unlock script instead).

Per-partition mode (any of: no LUKS root, `LUKS_KEYFILE` set, or a single LUKS partition) — one `rd.luks.uuid` **per LUKS partition**:

```
rd.luks.uuid=<luks-root-uuid> rd.luks.name=<luks-root-uuid>=luks-root rd.luks.uuid=<luks-home-uuid> rd.luks.name=<luks-home-uuid>=luks-home
```

Single-prompt mode (2+ LUKS partitions, root is LUKS, `LUKS_PASSPHRASE` set, `LUKS_KEYFILE` unset) — only the **root** partition gets an `rd.luks.uuid`:

```
rd.luks.uuid=<luks-root-uuid> rd.luks.name=<luks-root-uuid>=luks-root
```

- `rd.luks.uuid=<luks-uuid>`: UUID of the raw LUKS partition (not the mapper)
- `rd.luks.name=<uuid>=luks-<name>`: pins the mapper name (`/dev/mapper/luks-root`, `/dev/mapper/luks-home`) so the name matches the crypttab entry, the fstab references, and the unlock script regardless of dracut's default naming

The installer automatically generates these parameters in `/etc/default/grub`:

```bash
# Per-partition mode
GRUB_CMDLINE_LINUX="rd.luks.uuid=xxxx-xxxx rd.luks.name=xxxx-xxxx=luks-root rd.luks.uuid=yyyy-yyyy rd.luks.name=yyyy-yyyy=luks-home root=/dev/mapper/luks-root"

# Single-prompt mode
GRUB_CMDLINE_LINUX="rd.luks.uuid=xxxx-xxxx rd.luks.name=xxxx-xxxx=luks-root root=/dev/mapper/luks-root"
```

`root=/dev/mapper/luks-root` is only added when the root partition itself is LUKS.

When the root is a btrfs subvolume (defined with `--subvol`), `rootflags=subvol=<subvol>` is appended to the same line:

```bash
GRUB_CMDLINE_LINUX="rd.luks.uuid=xxxx-xxxx rd.luks.name=xxxx-xxxx=luks-root root=/dev/mapper/luks-root rootflags=subvol=@"
```

Without `rootflags`, the kernel mounts the **top-level (default) subvolume**, which is empty — the rootfs lives in the named subvolume (`@`), so the system would boot into an empty root.

### GRUB Configuration

GRUB does **NOT** use cryptodisk. It reads the kernel and initramfs from the unencrypted boot partition.

The installer **preserves** all existing settings in `/etc/default/grub` and only updates what's needed:

- `GRUB_TERMINAL_OUTPUT` → set to `console` if not already present
- `GRUB_CMDLINE_LINUX` → **created** with `rd.luks.uuid=xxxx rd.luks.name=xxxx=luks-<name>` for each LUKS partition that should be unlocked by dracut (all of them in per-partition mode, only the root in single-prompt mode), plus `root=/dev/mapper/luks-root` when the root partition is LUKS, plus `rootflags=subvol=<subvol>` when the root is a btrfs subvolume. The `rd.luks.*` parameters tell the initramfs which partitions to decrypt; `root=/dev/mapper/luks-root` tells the kernel which decrypted device is root (required for BIOS boot, and appended by grub-mkconfig for EFI too); `rootflags=subvol=@` tells the kernel which btrfs subvolume is root. (Void Linux default config has `GRUB_CMDLINE_LINUX_DEFAULT` but not `GRUB_CMDLINE_LINUX`, so we create `GRUB_CMDLINE_LINUX` with these parameters)

```bash
# /etc/default/grub (preserved settings + LUKS additions)
GRUB_TIMEOUT=5
GRUB_DEFAULT=0
GRUB_GFXMODE=auto
GRUB_DISABLE_OS_PROBER=false
GRUB_TERMINAL_OUTPUT=console
GRUB_CMDLINE_LINUX_DEFAULT="loglevel=4"
GRUB_CMDLINE_LINUX="rd.luks.uuid=xxxx-xxxx rd.luks.name=xxxx-xxxx=luks-root rd.luks.uuid=yyyy-yyyy rd.luks.name=yyyy-yyyy=luks-home root=/dev/mapper/luks-root"
```

The generated `grub.cfg` will look like:

```bash
menuentry 'Void GNU/Linux' {
    linux /boot/vmlinuz-6.12.11_1 root=/dev/mapper/luks-root ro rd.luks.uuid=xxxx-xxxx rd.luks.name=xxxx-xxxx=luks-root rd.luks.uuid=yyyy-yyyy rd.luks.name=yyyy-yyyy=luks-home loglevel=4
    initrd /boot/initramfs-6.12.11_1.img
}
```

### Why Unencrypted /boot?

| Approach | Pros | Cons |
|----------|------|------|
| **Unencrypted /boot** (current) | Simple, GRUB doesn't need cryptodisk modules, reliable | /boot is readable (no sensitive data) |
| GRUB cryptodisk | Everything encrypted | GRUB needs cryptodisk modules, more complex boot chain |

The unencrypted /boot approach is recommended because:
- GRUB only needs to read kernel/initramfs (no sensitive data)
- The actual encrypted root is protected by LUKS
- Simpler boot chain (no GRUB cryptodisk dependency)
- More reliable across different hardware

## Boot Partition Requirement

When LUKS is enabled, the installer **requires unencrypted partitions** so GRUB can read the kernel and initramfs. The exact requirements depend on the boot mode:

### UEFI + LUKS

Both partitions are **mandatory**:

| Partition | Purpose | Type |
|-----------|---------|------|
| `/boot/efi` | GRUB EFI binary (`grubx64.efi`) | vfat (ESP) |
| `/boot` | Kernel + initramfs (`vmlinuz`, `initramfs`) | ext4 (or any non-LUKS fs) |

### BIOS + LUKS

Only `/boot` is required:

| Partition | Purpose | Type |
|-----------|---------|------|
| `/boot` | Kernel + initramfs (`vmlinuz`, `initramfs`) | ext4 (or any non-LUKS fs) |

### Why Unencrypted /boot?

GRUB cannot read from an encrypted partition (without cryptodisk, which is not used). The boot flow:

1. **`/boot/efi`** (UEFI only) — UEFI firmware loads GRUB EFI binary from here
2. **`/boot`** — GRUB reads kernel and initramfs from here (unencrypted)
3. The initramfs handles LUKS decryption via the `rd.luks.*` parameters

### Validation

The installer validates this in `validate_config()`. If LUKS is used without the required partitions, installation fails:

```
# Missing /boot (UEFI or BIOS)
ERROR: LUKS partitions detected but no unencrypted /boot partition found — LUKS root requires GRUB to read kernel/initramfs from an unencrypted partition. Add a partition with --mount "/boot" and --luks "no"

# Missing /boot/efi (UEFI only)
ERROR: LUKS + UEFI detected but no EFI System Partition found — add a vfat partition with --mount "/boot/efi" and --luks "no"
```

## LUKS Name Derivation

The `luks-<name>` mapper name is derived from the partition's mount point:

| Mount Point | LUKS Name | Mapper Device |
|-------------|-----------|---------------|
| `/` | `root` | `/dev/mapper/luks-root` |
| `/home` | `home` | `/dev/mapper/luks-home` |
| `/var` | `var` | `/dev/mapper/luks-var` |

Derivation rule (step-by-step):
1. If mount point is `/`, the LUKS name is `root`
2. Otherwise, remove the leading `/` from the mount point
3. Replace any remaining `/` characters with `-`

Examples:
- `/` → `root`
- `/home` → `home`
- `/var/log` → `var-log`

The derived name is computed per-consumer by `_luks_name_from_mount()` (a local `luks_name` variable in each function — there is no global `LUKS_NAME`) and is used in:
- Mapper device path: `/dev/mapper/luks-${luks_name}`
- crypttab entry name: `luks-${luks_name}`

The keyfile on target retains its **original basename** from the live ISO (e.g., `luks.key` → `/etc/cryptsetup-keys/luks.key`). It is NOT named after the LUKS partition.

Derivation rule: `/` → `root`, other mount points have leading `/` removed and remaining `/` replaced with `-`.

## Multiple LUKS Partitions

All examples show a single LUKS partition. The configuration supports multiple encrypted partitions.

### Configuration Example

```bash
define_partition \
  --mount "/boot/efi" \
  --size "+100M" \
  --fs "vfat" \
  --luks "no"

define_partition \
  --mount "/" \
  --size "30G" \
  --fs "ext4" \
  --luks "yes"

define_partition \
  --mount "/home" \
  --size "50G" \
  --fs "ext4" \
  --luks "yes"
```

### LUKS Credential Handling

By default, all LUKS partitions share the **same passphrase** (`LUKS_PASSPHRASE`). During `cryptsetup open`, the same passphrase is used for every encrypted partition.

If `LUKS_KEYFILE` is set, the same keyfile is added to all LUKS partitions via `cryptsetup luksAddKey`, and the same keyfile path is used in each partition's crypttab entry.

### Staged Udev Rules (all LUKS modes)

Two udev rules are staged in **every** LUKS mode (per-partition, keyfile, and single-prompt) and included into the initramfs via `dracut -i`. They close two gaps in the ISO's initramfs (eudev, dracut 105) that otherwise leave the boot stuck:

| Staged file | Initramfs target | Purpose |
|---|---|---|
| `69-voidful-blkid.rules` | `/etc/udev/rules.d/69-voidful-blkid.rules` | Runs `IMPORT{builtin}="blkid"` on `add`/`change` for real disk partitions (`sd*`, `hd*`, `vd*`, `xvd*`, `nvme*n*`, `mmcblk*p*`, plus the ISO's own `cciss*`/`nbd*`). The ISO's eudev `59-persistent-storage.rules` only does this for `cciss`/`nbd`, so real partitions are never probed: `ID_FS_TYPE` stays unset and the `70-luks-<name>.rules` file that `30-parse-crypt.sh` generates at initramfs build time (which requires `ENV{ID_FS_TYPE}=="crypto_LUKS"` plus a UUID match) never fires — `cryptroot-ask` never runs, the **passphrase prompt never appears**, and dracut's loop times out after ~10-12 min (rd.retry 180, doubled by the per-iteration sleep; udevsettle + sleep 0.5) into `emergency_shell "Could not boot."` |
| `71-voidful-dm-uuid.rules` | `/etc/udev/rules.d/71-voidful-dm-uuid.rules` | Creates the `/dev/disk/by-id/dm-uuid-$env{DM_UUID}` symlinks (CRYPT-* only) that the per-uuid `finished` check `30-parse-crypt.sh` appends at build time requires: `[ -e /dev/disk/by-id/dm-uuid-CRYPT-LUKS?-*<32hex>*-* ] \|\| exit 1`. eudev does not reliably create them: the LVM2 `13-dm-disk.rules` in the ISO's initramfs sorts before `59-persistent-storage-dm.rules`, so at the `change` event (the one that carries `DM_UUID` — 59 imports it via `dmsetup info` and skips `add` events entirely) 13 has already run with an empty `ENV`; at the `add` event `DM_UUID` is present only if the kernel uevent carries it. 71 runs after 59, so on the change event it creates the symlink regardless. dm-uuid format (cryptsetup `dm_prepare_uuid`): `CRYPT-LUKS1/2-<32hex>-<mappername>`. Without the symlink, the finished check fails for the same ~10-12 min. |

Both rules sort around the dracut-generated `70-luks-<name>.rules` as required: 69 (the probe) before it, 71 (the symlink) after `59-persistent-storage-dm.rules`'s import.

Boot timeline (all LUKS modes): partition `add` → 69 probes (sets `ID_FS_TYPE`/`ID_FS_UUID`) → 70 queues `cryptroot-ask` → user is prompted → mapper opens → `change` event → 59 imports `DM_UUID` → 71 creates the `dm-uuid` symlink → the appended per-uuid finished check passes. Single-prompt mode adds the unlock script + finished hook (below).

### Single-Prompt Mode (multiple LUKS partitions, same passphrase)

When 2+ partitions are LUKS, the root partition is LUKS, `LUKS_PASSPHRASE` is set, and `LUKS_KEYFILE` is unset, the installer deduplicates the boot prompt: **one** interactive prompt unlocks **all** partitions instead of one prompt per partition. The predicate is `_luks_single_prompt()`; the mode engages before the initramfs is built and switches three things:

1. **A shared keyfile is written to the target** (`_write_shared_luks_keyfile`, chroot step 14b): `/etc/cryptsetup-keys/luks-shared.key`, `0400`, contains exactly the `LUKS_PASSPHRASE` bytes (no trailing newline). All crypttab entries point at it.
2. **Only the root partition gets an `rd.luks.uuid`** kernel parameter (`_build_luks_cmdline`). The non-root partitions have no `rd.luks` entry, so dracut's `crypt` module never prompts for them — only the root device is queued and prompted (once).
3. **Three staged files are included in the initramfs via `dracut -i`** (`_generate_luks_boot_files`, chroot step 15b, staging dir `${CHROOT_TARGET_DIR}/.voidful-dracut/`, removed after the build):

   | Staged file | Initramfs target | Purpose |
   |---|---|---|
   | `66-voidful-crypt.rules` | `/etc/udev/rules.d/66-voidful-crypt.rules` | On any `dm-*` block device addition, queue the unlock script (`/sbin/initqueue --unique --onetime`) |
   | `voidful-crypt-unlock.sh` | `/usr/lib/dracut/voidful-crypt-unlock.sh` | When the root mapper exists: `mount -r` the open root read-only, `cryptsetup luksOpen` each baked non-root device (by raw-disk UUID) with the shared keyfile from the mounted root, unmount. Wrapped in a subshell (initqueue job files are *sourced* into `init.sh`; a top-level `exit` would kill boot). Skips itself when the root mapper is absent (per-partition mode). |
   | `voidful-crypt-finished.sh` | `/lib/dracut/hooks/initqueue/finished/90-voidful-crypt.sh` | Required because `hostonly_cmdline=no` suppresses dracut's automatic `finished` checks: without it, `check_finished` passes while non-root mappers are still missing and the boot loop would break early. It gates on `/dev/mapper/luks-<name>` for **every** LUKS partition (root and non-root). |

   Boot sequence: the dracut loop prompts once (root, via `cryptroot-ask`), the root mapper appears → the udev rule queues the unlock script → the script unlocks the rest with the shared keyfile → the finished hook sees all mappers → the loop ends and the kernel mounts root.

   **90-hook image location (do not "fix" the target):** the staging target is `/lib/dracut/hooks/initqueue/finished/90-voidful-crypt.sh`, but the built image stores it under `var/lib/dracut/hooks/...`. This is deliberate dracut behavior: the build creates `var/lib/dracut/hooks` (canonical hook storage) and a symlink bridge (`lib/dracut/hooks -> var/lib/dracut/hooks`, plus `usr/lib/dracut/hooks -> var/lib/dracut/hooks`), and `dracut -i`'s `mkdir -p` follows the bridge, so the file lands under `var/lib/...`. At boot, dracut-init scans `$_dir/dracut/hooks/<stage>/*.sh` for every `$_dir` in its libdirs (`/lib`, `/usr/lib`, …); the `usr/lib/dracut/hooks` symlink resolves into the `var/lib` tree, so the hook **does** execute.

**Fallback:** because the passphrase is also in LUKS slot 0 of every partition, a missing shared keyfile (e.g. deleted on the target) degrades to the interactive per-partition prompt rather than a boot failure.

**Not engaged** (per-device prompting) when: fewer than 2 LUKS partitions, the root is not LUKS (the shared keyfile cannot be reached before the root is decrypted — the non-root devices are then unlocked by dracut with individual prompts), or `LUKS_KEYFILE` is set (the user keyfile is intentionally **not** baked into the initramfs — it lives on the decrypted root, so dracut falls back to the passphrase prompt at boot; see `docs/limitations.md`).

**Verification (e2e):** the QEMU boot-test harness boots the installed system and drives the serial console over tcp (`tests/vmconsole.sh`; see `docs/e2e_boot_test.md` — "Serial console (tcp)"): it races the dracut `Enter passphrase` prompt against the GRUB menu (in the normal case the installed GRUB is VGA-only, so the prompt wins and `LUKS_PASSPHRASE` is sent on its FIRST appearance — a sequential GRUB-first wait would leave the live prompt unanswered and its fallback Enters would land on it, burning dracut's retry attempts), and fails unless exactly one prompt line appears in the transcript — the single-prompt invariant.

## Security Considerations

- `LUKS_PASSPHRASE` and `LUKS_KEYFILE` must never be committed to version control — export them before running the installer
- Keyfiles stored on target at `/etc/cryptsetup-keys/` with restrictive permissions (`0400`, `root:root`); the single-prompt shared keyfile (`luks-shared.key`) holds the passphrase bytes and is scoped to the same directory/permissions
- Passphrase is stored only in the LUKS header, not on the filesystem; in single-prompt mode it is additionally present in `luks-shared.key` so non-root partitions unlock without re-prompting (the keyfile is on the encrypted root, unreadable without decrypting it first)
- The user-supplied keyfile (`LUKS_KEYFILE`) is deliberately **not** copied into the initramfs — it stays on the decrypted root only
- When both passphrase and keyfile are configured, the keyfile provides automated boot while the passphrase provides interactive fallback
- dracut hostonly mode reduces the attack surface by excluding unnecessary drivers from the initramfs
