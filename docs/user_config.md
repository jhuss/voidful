# User & System Configuration

This document covers user creation, password management, hostname, locale, and keymap configuration inside the target chroot environment.


In clone mode, the target system already contains a fully functional Void Linux installation copied from the live environment. The chroot configuration steps below **override** the live system settings with the user's custom configuration:

- Hostname, locale, keymap, and passwords are overwritten
- User accounts from the live environment are removed (see `docs/clone_mode.md`)
- New user accounts are created based on configuration
- The cloned system retains all live system packages until cleanup removes them

## System Configuration

The installer configures system-wide settings inside the chroot:

### Hostname

Written to `/etc/hostname` inside the target. The actual hostname is applied at boot by the `hostname` service (enabled by default in Void Linux).

### Locale

Set inside the target by writing `LANG=${LOCALE}` to `/etc/locale.conf` (no generation or availability check is performed). The default locale is `en_US.UTF-8` when `${LOCALE}` is unset.

### Keymap

Persisted in the target's `/etc/rc.conf` as `KEYMAP=${KEYMAP}` (replacing the existing `#KEYMAP=...` line, appended when absent). At boot, the runit stage 1 script sources `/etc/rc.conf` and `core-services/03-console-setup.sh` applies the value with `loadkeys -q -u ${KEYMAP}`. `/etc/vconsole.conf` is a systemd mechanism — nothing reads it on Void, so it is not written. The value is not validated by the installer; it must be a valid `loadkeys` keymap name (verify on the installed system with `loadkeys <name>`; e.g. `us`, `es`, `la-latin1`).

### Timezone

When `TIMEZONE` is set, the installer validates in stage 2 (before any disk operation) that `/usr/share/zoneinfo/${TIMEZONE}` exists as a regular file, then sets inside the chroot:

```bash
ln -sf /usr/share/zoneinfo/${TIMEZONE} /etc/localtime
```

When unset or empty, the target keeps the cloned live system's default timezone (UTC on the stock live ISO).

## Root Password

The root password is set using `chpasswd -c SHA512` (consistent with void-installer):

### Environment Variable

Set via `chroot "${TARGET_DIR}" sh -c "printf '%s\n' 'root:${ROOT_PASS}' | chpasswd -c SHA512"`. `printf` is used instead of `echo` to avoid exposing the password in the process list.

### When Unset

If `ROOT_PASS` is empty, the root password is **skipped** (a `log_info` message is emitted; no interactive prompt is shown and no password is set on the target).

## Regular User Creation

### Flow

When `CREATE_USER="yes"`, the installer executes the following steps inside chroot:

1. **Validate username**: Check against `^[a-z][a-z0-9_-]{0,31}$` (chroot stage)
2. **Create primary group** (only when `CREATE_USER_GROUP="yes"`): `groupadd ${USER_LOGIN}` when the group is absent (idempotent on reinstall); `users` is appended to the supplementary groups unless already listed or equal to the login name. Default (`"no"`): primary group is the shared `users` group, no `<login>` group is created
3. **Create user**: Single `useradd` command with primary group, groups and comment
4. **Set password**: Via `chpasswd -c SHA512` (skipped with a log message when `USER_PASS` is unset)
5. **Set home ownership**: `chown -R ${USER_LOGIN}:` on `/home/${USER_LOGIN}` (no `chmod 700` is applied)

### Example

```bash
# CREATE_USER_GROUP="no" (default): shared primary group
chroot "${TARGET_DIR}" useradd -m -g users -G "wheel" -s "/bin/bash" -c "Juan Perez" "juan"

# CREATE_USER_GROUP="yes": per-user primary group, 'users' supplementary
chroot "${TARGET_DIR}" groupadd "juan"
chroot "${TARGET_DIR}" useradd -m -g juan -G "wheel,users" -s "/bin/bash" -c "Juan Perez" "juan"
```

## Sudo Configuration

The installer configures sudo access for the `wheel` group inside chroot. The configuration is **unconditional** — it does not depend on whether the user is a member of `wheel`:

- `/etc/sudoers.d/wheel` is always written with `%wheel ALL=(ALL) SETENV: ALL` and `chmod 0440` applied.
- No per-user sudoers file is created and no `visudo -c` validation is run.
- Users created with `USER_GROUPS` containing `wheel` (the default) gain sudo access through the group rule.


## Password Handling

### Resolution

1. **Value set** (config file or environment variable, config wins): hashed with `chpasswd -c SHA512` via `printf` (no password in the process list)
2. **Value unset**: the password step is **skipped** with a `log_info` message — no interactive prompt, no TTY requirement, no error

### Security Notes

- Passwords must never be committed to version control
- Use `ROOT_PASS` and `USER_PASS` (env var or config) in CI/CD or automated environments
- No minimum password length is enforced
- `chpasswd -c SHA512` is used consistently for both root and user passwords

## Validation Rules

| Rule | Check | Error |
|---|---|---|
| Username format | `^[a-z][a-z0-9_-]{0,31}$` (chroot stage) | "Invalid username format" |
| `USER_LOGIN` set when `CREATE_USER="yes"` | Required for user creation; when unset, user creation is **silently skipped** with a log message (no error) | — |
| `USER_GROUPS` validation | **Not performed** — `useradd -G` failures are logged but non-fatal | — |
| CREATE_USER_GROUP | **Not performed** — anything but "yes" behaves as "no"; consulted only when CREATE_USER="yes" | — |
| Password | `USER_PASS`/`ROOT_PASS` used as-is when set; no length check; skipped when unset | — |

## Chroot Preparation (Ordered Steps)

Execute these steps **in order** before entering chroot:

### Step 1: Mount Bind Filesystems

Mount bind filesystems:
- `proc`: `mount --rbind /proc ${TARGET_DIR}/proc`
- `dev`: `mount --rbind /dev ${TARGET_DIR}/dev`
- `devpts`: `mount -t devpts devpts ${TARGET_DIR}/dev/pts`
- `sys`: `mount --rbind --read-only /sys ${TARGET_DIR}/sys`

**Note:** Only `sys` is mounted read-only. `proc` and `dev` require read-write access.

### Step 2: Mount efivarfs (UEFI Only)

Mount `efivarfs` at `${TARGET_DIR}/sys/firmware/efi/efivars`.

### Step 3: Copy XBPS Signing Keys

Copy XBPS signing keys from `/etc/xbps.d` to `${TARGET_DIR}/etc/xbps.d` before any package operation or validation.

### Step 4: Copy Network Configuration

Copy `/etc/resolv.conf` from the live ISO before any package operations inside chroot. This file is removed by `_unmount_bind_filesystems()` at the end of the chroot stage (not during Teardown) to prevent host network configuration from persisting on the target system. See `docs/clone_mode.md`.


## Initramfs / dracut Rebuild

This step runs **inside the chroot**, after all system configuration is complete but before bootloader installation. It rebuilds the initramfs with appropriate flags depending on whether LUKS encryption is used.

### When it runs

It is **step 16** in the chroot configuration sequence (see table above). It executes after:
- Fix root ownership (step 1)
- Copy /etc/skel files (step 2)
- Set hostname, locale, keymap (steps 3–5)
- Set passwords (steps 8–10)
- Create user and configure sudo (steps 9–11)
- Enable runit services (step 13)
- Configure network (step 12)

It executes **before**:
- Configure GRUB terminal (step 17)
- Create swap file (step 18)

### Chroot preparation vs. dracut execution

Chroot preparation (bind mounts, efivarfs, XBPS keys, resolv.conf) happens **outside the chroot** before entering it. The dracut command itself runs **inside the chroot** after all configuration steps are done.

### Configuration details

For detailed dracut initramfs rebuild instructions (both LUKS and non-LUKS), see `docs/luks.md`.

## Chroot Configuration Steps

After chroot preparation, execute the following configuration steps in order.

### Complete Chroot Configuration Sequence

All configuration steps inside the chroot environment, in order:

| # | Step | Description |
|---|------|-------------|
| 1 | Fix root ownership | `chown root:root /` and `chmod 755 /` |
| 2 | Copy /etc/skel files | Copy dotfiles and non-dotfiles to root home |
| 3 | Set hostname | Write to `/etc/hostname` |
| 4 | Configure locale | Generate and set locale via `/etc/locale.conf` |
| 5 | Configure keymap | Persist `KEYMAP=` in `/etc/rc.conf` (applied at boot by `core-services/03-console-setup.sh`) |
| 6 | Configure timezone | `ln -sf /usr/share/zoneinfo/${TIMEZONE} /etc/localtime` (only when TIMEZONE is set) |
| 7 | Set issue file | Write custom `/etc/issue` content |
| 8 | Set root password | Via `chpasswd -c SHA512` (skipped with a log message when `ROOT_PASS` is unset) |
| 9 | Create regular user | `useradd` with primary group (`users`, or `<USER_LOGIN>` when `CREATE_USER_GROUP="yes"`), groups and comment |
| 10 | Set user password | Via `chpasswd -c SHA512` (skipped with a log message when `USER_PASS` is unset) |
| 11 | Configure sudo | Always `/etc/sudoers.d/wheel` (`%wheel ALL=(ALL) SETENV: ALL`) |
| 12 | Configure network | DHCP or static setup |
| 13 | Enable runit services | Replace the live image's real (unwatched) `/var/service` directory with the stock symlink `/var/service -> ../run/runit/runsvdir/current` (recreated on every boot by the stage-2 script), then `ln -sfn /etc/sv/<svc> /etc/runit/runsvdir/default/<svc>` for each service in `ENABLED_SERVICES` (missing `/etc/sv/<svc>` → warn, non-fatal). The live default runsvdir (12 services) is preserved. |
| 14 | Copy LUKS keyfile | Copy keyfile to `/etc/cryptsetup-keys/` (LUKS only) |
| 14b | Write shared LUKS keyfile | Single-prompt mode only: write `LUKS_PASSPHRASE` to `/etc/cryptsetup-keys/luks-shared.key` (`0400`) so all partitions unlock with one boot prompt (LUKS only) |
| 15 | Configure crypttab | Write `/etc/crypttab` entries for LUKS partitions (keyfile column: shared keyfile in single-prompt mode, user keyfile in keyfile mode, `none` otherwise) |
| 15b | Generate LUKS boot files | Stage the two voidful udev rules (`69-voidful-blkid.rules`, `71-voidful-dm-uuid.rules`) in `.voidful-dracut/` in **all** LUKS modes, plus — single-prompt mode only (`_luks_single_prompt`) — the udev rule, unlock script, and `finished` hook (LUKS only; see `docs/luks.md`) |
| 16 | Rebuild initramfs | `dracut --force --add crypt --add-drivers ahci` (+ `dracut -i` includes of all staged files) or `dracut --no-hostonly --force` (non-LUKS) |
| 17 | Install GRUB + Configure terminal | `grub-install` + `grub-mkconfig` + terminal settings (UEFI: `/EFI/BOOT` fallback, NVRAM verification, Secure Boot detection — see "UEFI Boot Hardening") (BIOS: MBR via biosdisk, single attempt — see "BIOS GRUB Install") |
| 18 | Create swap file | `fallocate` + `mkswap` + `swapon` (if `SWAP_TYPE="file"`) |
| 19 | Set btrfs default subvolume | Resolve the named subvolume's numeric ID via `btrfs subvolume list /`, then `btrfs subvolume set-default <numeric-id> /` (for a btrfs root defined with `--subvol`, LUKS or not). `set-default` requires the numeric ID, not the name. |
| 20 | Generate fstab | Write `/etc/fstab` with UUIDs and mount options |

### Error Handling Pattern for Chroot Commands

Under `set -e`, any chroot command failure will cause the script to exit immediately. Wrap chroot commands with error handling to provide clear error messages. Chroot configuration failures exit with code `1` (consistent with `docs/exit_codes.md`).

### Step 1: Fix Root Ownership

Set root ownership and permissions: `chroot "${TARGET_DIR}" chown root:root /` and `chroot "${TARGET_DIR}" chmod 755 /`.

### Step 2: Copy /etc/skel Files to Root

Copy default shell configuration files from `/etc/skel` to the root home directory using `find` to copy only regular files (not subdirectories):

```bash
find "${TARGET_DIR}/etc/skel" -maxdepth 1 -type f -exec cp {} "${TARGET_DIR}/root/" \;
```

### Step 6: Set Issue File

Write `/etc/issue` from `CHROOT_ISSUE_MESSAGE` (config `ISSUE_MESSAGE`), falling back to the built-in ASCII art. The content is escaped for agetty's interpretation before being written: literal backslashes are doubled so they survive rendering, while agetty escape sequences are preserved and evaluated at login time (`\r` kernel release, `\m` machine, `\n` hostname, `\e` color, `\S` os-release, `\d`/`\t` date/time).

### Step 17: GRUB Terminal and Kernel Cmdline

The installer preserves all existing settings in `/etc/default/grub` and only updates what's needed:

- **`GRUB_TERMINAL_OUTPUT`**: Set to `console` only when `TEXTCONSOLE` is a truthy value (`1`/`yes`/`true`/`on`); otherwise left at its default (text + console combined)
- **`GRUB_CMDLINE_LINUX`**: For LUKS systems, set to `rd.luks.uuid=<uuid> rd.luks.name=<uuid>=luks-<name>` for each LUKS partition that dracut should unlock (all of them in per-device mode — **only the root** in single-prompt mode, where the non-root partitions are unlocked by the staged unlock script), plus `root=/dev/mapper/luks-root` when the root partition is LUKS, plus `rootflags=subvol=<subvol>` when the root is a btrfs subvolume (without it the kernel mounts the empty top-level subvolume) (preserves any existing args like `quiet`). The initramfs only decrypts partitions with an `rd.luks.uuid` entry — single-prompt mode deliberately omits the non-root ones so the boot prompt appears once. See `docs/luks.md` for the full mechanism.

`GRUB_TERMINAL_OUTPUT` is forced to `console` (text-mode) only when `TEXTCONSOLE` is a truthy value (`1`, `yes`, `true`, or `on`); otherwise it is left at its default (text + console combined):

```bash
# Force text-mode console only when TEXTCONSOLE is truthy
if [[ "${TEXTCONSOLE:-no}" =~ ^(yes|1|true|on)$ ]]; then
    if grep -q "^#*GRUB_TERMINAL_OUTPUT=" /etc/default/grub; then
        sed -i 's|^#*GRUB_TERMINAL_OUTPUT=.*|GRUB_TERMINAL_OUTPUT=console|' /etc/default/grub
    else
        echo "GRUB_TERMINAL_OUTPUT=console" >> /etc/default/grub
    fi
fi

# For LUKS systems, add rd.luks parameters + root=/dev/mapper/luks-root to kernel cmdline
if _has_luks_partitions; then
    sed -i "s|^GRUB_CMDLINE_LINUX=.*|GRUB_CMDLINE_LINUX=\"rd.luks.uuid=xxx rd.luks.name=xxx=luks-root root=/dev/mapper/luks-root\"|" /etc/default/grub
fi
```

### UEFI Boot Hardening (after `grub-install`)

For UEFI targets, after a successful `grub-install`, the installer performs three checks that make the installed disk discoverable by real firmware and surface a common silent failure mode (the firmware reporting "no bootable OS" at first boot):

1. **`/EFI/BOOT` fallback guarantee.** `grub-install` 2.12 installs only the vendor directory (`EFI/void_grub/grubx64.efi` or `grubi386.efi`) and does **not** create the standard firmware fallback path. If `/boot/efi/EFI/BOOT/BOOTX64.EFI` (or `BOOTIA32.EFI` on 32-bit firmware) is missing, the installer copies the vendor file there. This matters because a firmware that cannot use the NVRAM entry (e.g. Secure Boot rejecting the unsigned image) falls back to `/EFI/BOOT/BOOTX64.EFI` — without it, the disk is unbootable with no diagnostic.
2. **NVRAM entry verification.** `grub-install` creates the NVRAM boot entry only when it can reach `efivarfs`; the chroot-prep `efivarfs` mount tolerates failure (`|| true`), so the entry can be silently absent. The installer runs `efibootmgr` inside the chroot and warns if the `void_grub` entry is not present.
3. **Secure Boot detection.** The installer reads the `SecureBoot` EFI variable from the mounted `efivarfs` (efivarfs layout: `[4-byte attributes][data]`; first data byte `0x01` = enabled) and logs a prominent warning when Secure Boot is on: voidful installs **unsigned** GRUB, which a Secure Boot firmware refuses to load, producing the "no bootable OS" failure. There is no offline remedy (signing GRUB or shipping shim requires a key or network access), so the user must disable Secure Boot in the firmware settings before the first boot.

### BIOS GRUB Install (grub-install)

On BIOS targets the installer writes GRUB to the MBR of the **parent disk** of
`TARGET_DISK` (a partition resolves to its parent via `lsblk -no PKNAME`; a
disk resolves to itself). The install is a **single attempt**:

    chroot "${CHROOT_TARGET_DIR}" grub-install --no-floppy --recheck --force --skip-fs-probe "/dev/<parent-disk>"

`--recheck --force --skip-fs-probe` makes GRUB probe the block device directly,
so no retry loop is needed. If the disk is still not enumerable (e.g. a
LUKS+chroot environment where the firmware view lags), `grub-install` fails
with "cannot find a GRUB drive": the step logs the failure and the install
stops with exit code 1.

### Step 19: Set Btrfs Default Subvolume

When the root is a btrfs partition defined with `--subvol`, the installer sets the named subvolume as the default (inside the chroot, while the root is mounted). `btrfs subvolume set-default` requires the **numeric** subvolume ID, not the name — so the installer first resolves the named subvolume's numeric ID via `btrfs subvolume list /` (the path is the last field, matched exactly), then runs `btrfs subvolume set-default <numeric-id> /`. This is belt-and-suspenders with the `rootflags=subvol=<subvol>` kernel parameter: it guarantees the kernel mounts the rootfs subvolume (not the empty top-level subvolume) and makes post-boot btrfs operations (a bare mount) land on the right subvolume. It applies whether or not the root is LUKS-encrypted. The subvolume is created earlier, during partitioning (see `docs/luks.md` / `docs/partitioning.md`).

```bash
# For a btrfs root defined with --subvol (LUKS or not)
# 1. Resolve the named subvolume's numeric ID (the path is the last field)
subvol_id=$(btrfs subvolume list / | awk -v n='@' '$NF == n { print $2; exit }')
# 2. Set the numeric ID as the default subvolume
btrfs subvolume set-default "${subvol_id}" /
```

## Example Config

```bash
HOSTNAME="void-desktop"
LOCALE="en_US.UTF-8"
KEYMAP="us"
ROOT_PASS="SecureRoot123"
CREATE_USER="yes"
USER_LOGIN="juan"
USER_PASS="SecureJuan123"
USER_SHELL="/bin/bash"
USER_GROUPS="wheel"
```


