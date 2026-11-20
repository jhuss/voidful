# End-to-End Boot Test

This document describes how to run end-to-end validation of the voidful installer, including QEMU automation and physical hardware testing.

## Overview

The end-to-end (E2E) boot test validates that the installed Void Linux system:

1. Boots correctly after installation
2. Has the correct hostname, locale, and keymap
3. Has a regular user account with sudo access
4. Has GRUB bootloader installed and functional
5. Has correct filesystem layout (Btrfs subvolumes, EFI partition, etc.)
6. Has correct `/etc/fstab` with UUID-based entries
7. Has the live user account removed
8. Has unnecessary packages removed and essential packages preserved
9. Has SSH host keys handled correctly

## Checklist Reference

All verification items are documented in ticket [#09](../.scratch/voidful-installer/issues/09-end-to-end-verification-boot-test.md).

## Test Scripts

### 1. Installed System Verification

**Script:** `tests/verify_installed_system.sh`

Run this script **inside the installed system** to check all configuration items.

```bash
# Run as root inside the installed system
ssh root@<installed-ip>
sudo bash /tests/verify_installed_system.sh
```

**What it checks:**

| Section | Checks |
|---------|--------|
| Hostname | `/etc/hostname` exists and is non-empty |
| Locale & Keymap | `/etc/locale.conf` exists with expected `LANG=`; `/etc/rc.conf` sets `KEYMAP=` (applied at boot by `core-services/03-console-setup.sh`) |
| User Account | Regular user(s) exist, wheel group has members, sudoers.d/wheel exists |
| Live User Removal | `anon` user removed, `/etc/sudoers.d/live` removed, `void-installer` binary removed |
| Package Cleanup | `dialog`, `xtools-minimal`, `xmirror` removed; `dracut`, `cryptsetup`, `runit`, `bash`, `grub` preserved |
| SSH Host Keys | No SSH host private keys present (or warned if found) |
| Filesystem Layout | `/etc/fstab` uses UUIDs, EFI partition mounted as vfat, Btrfs subvolumes checked |
| Bootloader | `/boot/grub` exists, `grub.cfg` present, UEFI boot entry present (if UEFI) |
| System Services | Runit services in `/var/service` listed |

**Exit codes:**

| Code | Meaning |
|------|---------|
| `0` | All checks passed |
| `1` | One or more checks failed |
| `2` | Script requires root |

### 2. QEMU Boot Test

**Script:** `tests/qemu_boot_test.sh`

Automated end-to-end test using QEMU/libvirt. Provisions a qcow2 root disk, boots the Void Linux live ISO in a VM, runs the installer against the fresh disk, then reboots into the installed system and verifies it.

```bash
# Full automated test (UEFI)
sudo ./tests/qemu_boot_test.sh --iso /path/to/void-live-x86_64.iso --config configs/example-uefi.conf

# BIOS firmware + LUKS
sudo ./tests/qemu_boot_test.sh --iso /path/to/iso --config configs/example-encrypted.conf --firmware bios

# Re-run the installer on the existing VM (skips VM setup)
sudo ./tests/qemu_boot_test.sh --reinstall

# Tear down the VM + root disk after a successful run
sudo ./tests/qemu_boot_test.sh --iso /path/to/iso --config configs/example-uefi.conf --destroy-vm
```

> VMs are never auto-destroyed except via `--destroy-vm` (which only fires on a successful install). After every run the VM is left running for log inspection; a broken VM from a failed run is cleaned up by the next run's startup teardown.

**What it does (full mode):**

1. **Phase 1 — Installation:**
   - `destroy_vm()` tears down any leftover test VM (power off + undefine; never `--remove-all-storage` — the ISO is a separate cdrom device and must be preserved)
   - `setup_disk()` creates a fresh qcow2 root disk and removes any stale OVMF NVRAM file for the domain (if `destroy_vm()`'s `undefine --nvram` ever fails, the NVRAM survives; a stale NVRAM makes OVMF with `--boot uefi,menu=on` halt at the boot menu waiting for F2/F8 input — a fresh NVRAM has no boot entries, so no menu appears and OVMF falls back to the default boot order: empty disk, then ISO cdrom)
   - `create_vm()` boots the live ISO from the cdrom device (disk-first boot order, then cdrom)
   - `_wire_serial_tcp()` rewires the domain's serial console to a tcp socket on `127.0.0.1:12750` (see "Serial console (tcp)" below); the define takes effect from the next start/reset, i.e. the `verify_boot` reboot
   - The installer runs inside the VM (SSH as the live-ISO user `anon`, which has passwordless sudo); the guest IP is detected via a live ping + ARP-MAC gate (see `_detect_guest_ip` in `tests/qemu_boot_test.sh`)
2. **Phase 2 — Boot verification** (on by default; `--skip-verify-boot` skips it):
   - Powers off the live-ISO session (graceful ACPI shutdown, `domstate` polling every 5s up to 120s; forced `virsh destroy` fallback if the guest ignores the shutdown)
   - BIOS: the domain is **recreated** (undefine without `--remove-all-storage` + fresh `virsh define` + start) with disk-first XML, an explicit `<driver type='qcow2'/>` (without it, QEMU reads the file as a raw image and SeaBIOS reports "not a bootable disk"), and the tcp serial console; no ISO cdrom. UEFI: if the domain XML lists the ISO cdrom first, removes the cdrom boot entry and the cdrom disk device, then redefines the domain (belt-and-braces: also re-wires the tcp serial)
   - **Before** starting the domain: starts the serial console protocol in a background subshell (`_run_console_protocol` → `tests/vmconsole.sh`): attaches to the tcp serial (≤60s retry covers the power gap), then — in **LUKS mode** (`LUKS_PASSPHRASE` set) — races the dracut passphrase prompt against the GRUB menu and answers whichever appears first: in the normal case (the installed GRUB is VGA-only, so the menu never reaches the serial) the prompt wins and `LUKS_PASSPHRASE` is sent on its FIRST appearance; in non-LUKS mode it wakes the GRUB menu with Enter; this is what lets a LUKS cold boot reach the network without manual intervention. Every console byte is appended to the transcript (`/tmp/voidful-console-<vm>.log`)
   - Boots the installed system (BIOS: the recreated domain; UEFI: existing domain started — OVMF NVRAM remembers the boot entry)
   - Waits for the guest IP (30 × 5s; 120 × 5s in LUKS mode — a LUKS cold boot takes several minutes. Each poll runs `_detect_guest_ip`, which takes the `virsh domifaddr` lease rows as candidates and accepts one only if it answers a ping **and** the host ARP resolves it to the domain's MAC — the `domifaddr` MAC column alone is not a liveness signal: libvirt prints the domain MAC even for a stale lease row of the domain's own tap, while the row for the guest's actual current lease can show a `-` MAC)
   - Waits for SSH with the installed-system credentials (12 × 10s, re-polling the IP each iteration so a changed lease is followed)
   - **LUKS single-prompt assertion** (`_collect_console_protocol`): reaps the background protocol, counts the `Enter passphrase` lines in the transcript, and fails unless the count is exactly 1 (single-prompt mode, see `docs/luks.md`); in LUKS mode it also fails when the transcript contains `Illegal number` — the dash error `cryptroot-ask` prints when the `rd.luks.*` cmdline is duplicated (an initramfs-baked cmdline on top of the GRUB one, `docs/luks.md`)
   - Runs `tests/verify_installed_system.sh` inside the installed system and reports findings

**Reinstall mode (`--reinstall`)**

Reinstall mode reuses the running VM: no disk recreation, no ISO boot. The installer runs with `--reinstall` against the existing disk.

- **Session requirement:** the VM must be in the **live ISO session** — the target disk must be *free* (not the VM's running root). If the VM already booted into the installed system, the installer's pre-install unmount would detach the guest's own live root (bricking the VM) and the install fails; the harness detects this (it authenticated as the installed-system user, not `anon`) and aborts with a clear error before touching the guest. Boot the ISO first (set the domain boot order to cdrom, or re-run a full install with `--iso`), then re-run `--reinstall`. For UEFI, a full `--iso` run also resets the OVMF NVRAM (see full mode above); if you re-add the cdrom manually, a stale NVRAM boot entry may make the domain boot the installed system instead of the ISO — the reinstall guard then aborts with this same error, so just retry after clearing the NVRAM (or use `--iso`).
- **Credential fallback:** `wait_for_ssh` first tries the live-ISO user (`anon` / `voidlinux`); in reinstall mode it then falls back to the user the config template creates (`USER_LOGIN` / `USER_PASS`, or `root` / `ROOT_PASS` when no user is created). The winning pair is used for all subsequent steps, and the remote staging directory is rebased to that user's home.
- **Sudo handling:** the live ISO grants `anon` passwordless sudo (plain `sudo`). When the installed-system user wins, sudo requires a password, which the harness feeds via `sudo -S` (`SUDO_MODE=pw`); the LUKS passphrase is injected as an environment variable on the same `sudo` invocation (no keyfile staging — `LUKS_PASSPHRASE=...` in the remote command).

> After a UEFI boot verification, the domain XML no longer lists the ISO cdrom (it was removed so the guest boots the installed system). A later `--reinstall` needs the ISO session again: re-add the cdrom device and a cdrom-first boot entry to the domain XML, or re-run a full install with `--iso`.

**Prerequisites:**

- libvirt (`virsh`, `virt-install`) with QEMU/KVM
- `sshpass` (guest SSH authentication)
- Root privileges (for libvirt/KVM access)
- Void Linux live ISO

**Options:**

| Option | Description | Default |
|--------|-------------|---------|
| `--iso FILE` | Path to Void Linux live ISO | *(required unless `--reinstall`)* |
| `--config FILE` | Installer configuration template | `configs/example-uefi.conf` |
| `--reinstall` | Skip VM setup, re-run installer on existing VM (passes `--reinstall` to the installer) |
| `--verify-only` | Fast re-test: reboot the existing installed VM (hard `virsh reset`) and verify it boots through the serial console gate (GRUB menu, LUKS prompt) before the bounded network/SSH phase; LUKS mode asserts exactly one passphrase prompt. No ISO boot, no install | off |
| `--destroy-vm` | Destroy VM + root disk at the end, only if the install succeeded | off |
| `--cpu-arch ARCH` | `x86_64` or `i686` | `x86_64` |
| `--firmware FW` | `uefi` or `bios` | `uefi` |
| `--display TYPE` | `none`, `vnc`, `spice`, or `sdl` | `none` |
| `--luks-passphrase PASS` | LUKS passphrase (or `LUKS_PASSPHRASE` env var). Injected into the installer environment (no keyfile); the harness also injects `VOIDFUL_SERIAL_CONSOLE=1`, which bakes `console=ttyS0` into the LUKS cmdline so the prompt reaches the serial pty (docs/luks.md); boot verification answers the single console prompt and fails if more than one prompt appears | — |
| `--skip-verify-boot` | Skip reboot + reachability check after install | off |

### Serial console (tcp)

The harness drives the guest console over a **tcp serial port** instead of a libvirt pty: the boot sequence (firmware, LUKS passphrase prompt, agetty login — the GRUB menu only when the user configures GRUB serial output; the installed GRUB is VGA-only, and with `loglevel=4` the kernel prints only its KERN_ERR-or-lower lines to the serial) is fully scriptable in parallel with the IP/SSH waits, and the whole boot is captured byte-for-byte in a transcript.

**Wiring — `_wire_serial_tcp()`** (`tests/qemu_boot_test.sh`): dumps the domain XML, replaces the `<serial>` device (pty/file/tcp) and the `<console>` alias with `<serial type='tcp'>` on `127.0.0.1:12750` (`CONSOLE_PORT`), then redefines the domain. Idempotent — a no-op when the domain already has a tcp serial on that port. The define takes effect from the next start/reset. Called from `main()` right after `create_vm` (full mode — the define covers the `verify_boot` reboot) and, belt-and-braces, when the UEFI domain's ISO cdrom is removed during boot verification.

**Driver — `tests/vmconsole.sh`** (sourced by the harness; raw `/dev/tcp` on fd 3):

| Function | Purpose |
|---|---|
| `console_open` / `console_close` | attach to the tcp serial (≤60s retry, 1s interval) / close fd 3 |
| `console_wait <regex> <budget>` | wait up to <budget>s for an ERE in the incoming stream; appends every byte to the transcript; matches both full lines and partial lines (the dracut prompt has no trailing newline, so a read timeout delivers it as a partial line); rolling ~2000-char window, trimmed only when longer, with an in-loop match check so a match returns immediately instead of waiting for EOF/budget |
| `console_wait_first <regex_a> <regex_b> <budget>` | like `console_wait` but checks both EREs on every iteration and sets `CONSOLE_MATCHED` to `a`/`b`; `<regex_b>` is checked before `<regex_a>` — b names the more urgent pattern (a live prompt burning the guest's retry budget) and must win when both are in the rolling window, because the other can be stale (the GRUB menu already auto-booted past); returns 0 on either match |
| `console_send` / `console_key_enter` | send raw text / a carriage return |
| `console_exec <cmd>` | run a command via the console with a canary marker (`__VOIDFUL_DONE__`) + ~2s drain |
| `console_dump_tail` | log the last 40 transcript lines |
| `console_boot_luks` | harness LUKS-mode protocol: race the GRUB menu against `Enter passphrase` (≤240s) — prompt wins → send `LUKS_PASSPHRASE` immediately (NO Enter — a blind Enter would land on the prompt as an empty attempt, burning a dracut retry); GRUB pattern wins (when GRUB output reaches the serial) → one Enter (cancels the countdown; safe: no prompt can be live while the menu is on screen), re-wait ≤30s, then branch — prompt already visible in the transcript (its bytes were consumed during the re-wait — the menu never re-emitted because GRUB auto-booted instead of reading the Enter) → answer it directly with NO second Enter (a blind Enter would land on the live prompt as an empty attempt, burning a dracut retry); menu re-emitted (interactive) → one Enter selects the default, wait ≤240s for the prompt (timeout → one Enter forces a re-prompt + re-wait ≤60s); neither menu nor prompt → countdown expired, GRUB auto-booted, wait ≤240s for the prompt (same timeout handling); nothing in 240s → one Enter (dracut re-prompts; harmless on an already-booted guest) + re-wait ≤60s |
| `console_grub` | harness non-LUKS mode: wait ≤240s for the GRUB menu, then Enter; if no menu was seen, one Enter (in the GRUB countdown Enter is the CANCEL key — the menu re-emits and stays interactive; on an already-booted guest the keystroke lands harmlessly on the kernel console), re-wait ≤30s, Enter again |
| `console_luks` | standalone helper (the harness LUKS mode uses `console_boot_luks` instead): wait ≤240s for `Enter passphrase`; on timeout one Enter (dracut re-prompts) + re-wait ≤60s; then send `LUKS_PASSPHRASE` + Enter |
| `console_login` | log in to the agetty prompt (≤2 cycles), verified by a canary line |

**Harness integration:** `_run_console_protocol()` runs the protocol in a background subshell **before** the installed system is rebooted/started: `console_open`'s retry covers the power gap (for `virsh reset` the tcp connection survives — same QEMU process), and attaching first means the transcript captures firmware output from the very start of boot. In LUKS mode (`console_boot_luks`) the prompt is answered the moment it appears — the protocol races it against the GRUB menu, because a sequential GRUB-first wait would leave a live prompt unanswered and its fallback Enters (designed to cancel a counting-down menu) would then land on the prompt, burning dracut's retry attempts; in the normal case the installed GRUB is VGA-only, so the prompt wins the race and the passphrase goes to the FIRST attempt. In non-LUKS mode (`console_grub`) the GRUB menu is woken with Enter. The LUKS answer unblocks the IP wait for a LUKS cold boot. `_collect_console_protocol()` reaps the subshell and — when `LUKS_PASSPHRASE` is set — counts the `Enter passphrase` lines in the transcript and fails unless the count is exactly 1 (single-prompt mode, `docs/luks.md`), and fails when the transcript contains `Illegal number` (the duplicated-cmdline dash error, `docs/luks.md`). The transcript lives at `CONSOLE_TRANSCRIPT` (`/tmp/voidful-console-voidful-test.log`).

## Manual Testing Workflow

When automation is not available, follow this manual workflow:

### Step 1: Prepare the Live ISO Environment

1. Boot the Void Linux live ISO on target hardware or QEMU
2. SSH into the live system (user: `anon`, password: per ISO defaults)
3. Copy the voidful installer to the live system:

```bash
# From the host
scp -r /path/to/voidful anon@<live-iso-ip>:/home/anon/

# Or use the live ISO's shared storage
```

### Step 2: Run the Installer

```bash
# On the live system
cd voidful
sudo bash install.sh \
    --target-disk /dev/sda \
    --config configs/example-btrfs.conf \
    --end-action reboot
```

### Step 3: Verify Boot

After the installer completes and the system reboots:

1. **At the GRUB menu:** Confirm GRUB menu appears (if configured with timeout)
2. **At the login prompt:** Verify the system reaches a login prompt
3. **SSH into the installed system:**

```bash
ssh user@<installed-ip>
sudo -i
```

### Step 4: Run Verification Script

```bash
# Copy the verification script to the installed system
scp tests/verify_installed_system.sh root@<installed-ip>:/root/

# Run it
ssh root@<installed-ip> bash /root/verify_installed_system.sh
```

### Step 5: Manual Spot Checks

```bash
# Check hostname
cat /etc/hostname

# Check locale
cat /etc/locale.conf
grep -E '^KEYMAP=' /etc/rc.conf

# Check users
grep -E "user|wheel" /etc/passwd
getent group wheel

# Check fstab
cat /etc/fstab

# Check mounted filesystems
mount | grep -E "efi|btrfs|subvol"

# Check packages
xbps-query -s "^dracut$|^cryptsetup$|^runit$|^bash$|^grub$"

# Check GRUB
ls -la /boot/grub/
ls -la /boot/efi/EFI/VoidLinux/  # UEFI only

# Check services
ls -la /var/service/
```

## Physical Hardware Testing

### Laptop/Desktop (x86_64)

1. Create a bootable USB with the voidful installer (or use the live ISO + installer)
2. Boot from USB on the target machine
3. Run the installer with `--target-disk` pointing to the internal drive
4. After reboot, verify the system boots from the internal drive

**Safety:** Always verify `--target-disk` before running. Double-check the device name:

```bash
lsblk -o NAME,SIZE,TYPE,MOUNTPOINT
```

### Raspberry Pi (aarch64)

1. Flash the Void Linux aarch64 live image to an SD card
2. Copy the voidful installer to the SD card
3. Boot the Pi from the SD card
4. Run the installer with `--target-disk /dev/mmcblk0`
5. After reboot, remove the SD card and boot from the internal storage

**Note:** GRUB on aarch64 requires UEFI firmware. Ensure the Pi is running a UEFI firmware build (e.g., `edk2`).

## Troubleshooting

### GRUB Menu Does Not Appear

- Check `GRUB_TIMEOUT` in `/etc/default/grub`
- Verify GRUB was installed correctly: `grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=VoidLinux`
- For UEFI: verify the EFI boot entry exists: `ls /boot/efi/EFI/VoidLinux/`

### System Does Not Boot (Black Screen)

- Check QEMU logs for kernel panic messages
- Verify the initramfs was built: `ls /boot/initramfs-*`
- For LUKS: verify dracut included LUKS support: `lsinitrd /boot/initramfs-* | grep luks`
- Check serial console output for errors

### Btrfs Subvolumes Not Mounted

- Verify `@`, `@home`, `@var` subvolumes exist: `btrfs subvolume list /`
- Check `/etc/fstab` has correct `subvol=@` mount options
- Verify the root subvolume is mounted: `findmnt -n -o SUBVOL /`

### Network Not Working After Boot

- Check if `dhcpcd` service is enabled: `ls /var/service/ | grep dhcpcd`
- Verify `dhcpcd.conf` has correct interface: `cat /etc/dhcpcd.conf`
- Check network device name: `ip link show`

### SSH Host Keys Missing

- Regenerate on first boot: `ssh-keygen -A`
- Or add to init script to run once at boot

## CI Integration

For CI/CD integration, run the QEMU boot test in a container or VM with KVM passthrough:

```yaml
# Example GitHub Actions snippet
- name: QEMU Boot Test
  run: |
    sudo ./tests/qemu_boot_test.sh \
      --iso ${{ secrets.LIVE_ISO_PATH }} \
      --config configs/example-btrfs.conf \
      --firmware uefi
  timeout-minutes: 35
```

## Related

- [Ticket #09](../.scratch/voidful-installer/issues/09-end-to-end-verification-boot-test.md) — Original specification
- [Live ISO Validation](./live_iso_validation.md) — Pre-implementation validation
- [Exit Codes](./exit_codes.md) — Standardized exit codes
- [End Actions](./end_actions.md) — Post-install behavior (`--end-action`)
