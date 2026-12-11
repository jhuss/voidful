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
   - **Before** starting the domain: starts the serial console protocol in a background subshell (`_run_console_protocol` → `tests/vmconsole.sh`): attaches to the tcp serial (≤60s retry covers the power gap), then — when `LUKS_PASSPHRASE` is set (regardless of keyfile) — races the dracut passphrase prompt against the GRUB menu and answers whichever appears first: in the normal case (the installed GRUB is VGA-only, so the menu never reaches the serial) the prompt wins and `LUKS_PASSPHRASE` is sent on its FIRST appearance; in non-LUKS mode it wakes the GRUB menu with Enter; this is what lets a LUKS cold boot reach the network without manual intervention. In **keyfile (combined) mode** (`LUKS_KEYFILE` set alongside `LUKS_PASSPHRASE`), the passphrase is also fed at the boot prompt — the user keyfile is not in the initramfs, so the initial boot still prompts (once per LUKS device); the keyfile is used by the runtime (post-boot) crypttab mount (`docs/luks.md`). Every console byte is appended to the transcript (`/tmp/voidful-console-<vm>.log`)
   - Boots the installed system (BIOS: the recreated domain; UEFI: existing domain started — OVMF NVRAM remembers the boot entry)
   - Waits for the guest IP (30 × 5s; 120 × 5s in LUKS mode — a LUKS cold boot takes several minutes. Each poll runs `_detect_guest_ip`, which takes the `virsh domifaddr` lease rows as candidates and accepts one only if it answers a ping **and** the host ARP resolves it to the domain's MAC — the `domifaddr` MAC column alone is not a liveness signal: libvirt prints the domain MAC even for a stale lease row of the domain's own tap, while the row for the guest's actual current lease can show a `-` MAC)
   - Waits for SSH with the installed-system credentials (12 × 10s, re-polling the IP each iteration so a changed lease is followed)
   - **LUKS prompt-count assertion** (`_collect_console_protocol`): reaps the background protocol, counts the `Enter passphrase` lines in the transcript; **passphrase-only mode** fails unless the count is exactly 1 (answered by the console feeder); **keyfile (combined) mode** fails unless the count is exactly 1 (answered by the console feeder — the user keyfile is not in the initramfs, so boot still prompts; the keyfile is exercised by the post-boot crypttab mount); both modes also fail when the transcript contains `Illegal number` — the dash error `cryptroot-ask` prints when the `rd.luks.*` cmdline is duplicated (an initramfs-baked cmdline on top of the GRUB one, `docs/luks.md`)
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
| `--verify-only` | Fast re-test: reboot the existing installed VM (hard `virsh reset`) and verify it boots through the serial console gate (GRUB menu, LUKS prompt) before the bounded network/SSH phase; LUKS mode asserts the prompt count (passphrase-only: exactly 1, answered; keyfile (combined): exactly 1, answered — the user keyfile is not in the initramfs, so boot still prompts). No ISO boot, no install | off |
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

### 3. S3/S4 (Suspend/Hibernate) Validation: Manual Workflow + Known Issues

The harness boot test (section 2) validates the install + first boot.
S4 (hibernate) + resume-from-image is validated on the same test VM
with this manual workflow (automated version: section 4):

**Prerequisites** — a VM installed by section 2 (or `--reinstall`), and
the `suspend_hibernate` post-install task applied
(`sudo ./post_install.sh suspend_hibernate`) so the GRUB command line
carries `resume=UUID=<swap-uuid>` (the task writes it from the fstab
swap entry). S4 is fully supported on the test VM platform (q35 +
ICH9 + OVMF) — verified 5× on a 4 GiB-RAM VM with a 4 GB swap
partition (five successful resume cycles; a sixth cycle failed to
resume — see Known issue below).

**QEMU configuration notes (S3/S4 support)** — if `mem`/`disk` are
missing from `/sys/power/state` on a QEMU guest:
1. The domain XML must declare `<pm><suspend-to-mem
   enabled="yes"/><suspend-to-disk enabled="yes"/></pm>`.
2. **OVMF Secure Boot must be off** — with Secure Boot enabled,
   S3 and S4 do not work (observed with EDK II). A plain
   `edk2-x86_64-code.fd` loader with default (no-secure-boot)
   NVRAM is sufficient.
3. Known fully-working personal VM configuration (S3 + S4
   verified on both a real laptop and this VM): q35 machine,
   OVMF pflash loader + NVRAM template, the `<pm>` block above,
   qxl video, and `<watchdog model="itco" action="none"/>`.

**Workflow**

1. SSH into the installed system (credentials from the generated
   config). In one **foreground** session, record a marker
   (`date > /tmp/s4_marker`) and `/proc/uptime`.
2. Trigger the hibernate: `echo shutdown > /sys/power/disk`, then
   `echo disk > /sys/power/state`. The second command blocks; the guest
   writes RAM to the swap image and powers off. `virsh dominfo <vm>`
   State becomes `off`.
3. `virsh start <vm>` — restores the hibernation image. **Never** use
   `virsh reset` here: a reset discards the resume (cold boot).
4. SSH back in and verify all five, in order:
   1. `/proc/uptime` is continuous (it did not reset to zero — the
      kernel never rebooted);
   2. the marker file still exists with the pre-hibernate content;
   3. root `dmesg` shows the hibernation-resume lines. Note: the
      post-resume timestamps can carry a large offset (e.g.
      `[18446744050.92]` "Freeing hibernation memory") — a cosmetic
      kernel clock artifact, not a defect;
   4. `sudo sv status` shows the same service set as before the
      hibernate (runit did not restart services — the resumed kernel
      inherited the process table);
   5. `swapon --show` reports `USED=0B` on the swap partition (the
      image was fully restored out of swap).
5. One cycle with all five = PASS. In the test VM, six consecutive
   cycles were run; all five criteria held on all five successful
   resumes (cycle 7's resume failed — see Known issue below). The
   fresh full-pipeline validation (2026-11-22) also passed all
   five criteria — see `docs/post_install.md`.

**Known issues (test VM)** — (1) the test VM used to self-reboot
10–70 s after every *successful* resume (six observed events, all
raw `reboot(2)` — wtmp shows only "system boot" records, zero
shutdown records). **Resolved 2026-11-22**: the actor was QEMU's
iTCO watchdog (ich9, `action` defaults to `reset`); declaring
`<watchdog model="itco" action="none"/>` in the domain XML stops
it, and `tests/qemu_boot_test.sh` now sets that on UEFI test VMs
(applied in `create_vm()` and re-applied in `verify_boot()` after
the serial-console rewire, which would otherwise overwrite it in
the persistent config; VMs still carrying `action="reset"` — e.g.
created before the fix — self-reboot as before). (2) One of the six cycles (cycle 7) failed to
resume — the hibernation write stalled at ~4 min and the following
cold boot reported `PM: Image not found (code -22)`. The next
cycle's write completed in ~2 s, but the subsequent full-pipeline
validation cycle's write took ~2–3 min (slow, yet it completed and
the image resumed correctly); the cause is not resolvable from the
guest disk (the swap partition is contaminated by post-boot swap
activity). Neither invalidates the validation: the five criteria are
verified on the resumed session, and the failure was caught by the
kernel's boot-time verdict plus a `boot_id`/uptime check. Details:
   see the S3/S4 section in `docs/post_install.md`. (3) The default
   test-VM XML (`<pm> enabled='no'`, watchdog `action='reset'`, no
   explicit video) hangs the S3 transition mid-entry (domain stays
   `running` — a configuration matter, not a QEMU or guest
   limitation); recover a hung domain with `virsh
   qemu-monitor-command <vm> --hmp "system_reset"` (hard reset → cold
   boot). Not an open issue: the VM CONFIG stage applies the
   working-VM blocks before the cycles, and the verified 5-cycle E2E
   (2026-11-22) passed S3 5/5 — S3 also works on real hardware and
   the user's QEMU VM (see `docs/post_install.md`).

Applying the working-VM blocks surfaced a second, host-side issue:
libvirt 12.7.0 refuses to `virsh define` the test VM with
`<suspend-to-disk enabled='yes'/>` while `<os firmware='efi'>` is
present — "Unable to find 'efi' firmware that is compatible with the
current configuration". The explicit pflash loader does not disable
firmware auto-selection; libvirt requires the domain to match a
firmware descriptor, and this host's descriptor
(`/usr/share/qemu/firmware/50-edk2-x86_64-secure.json`, QEMU 8.2.1)
advertises `acpi-s3` but not `acpi-s4`, so `suspend-to-disk
enabled='yes'` rejects every candidate (`qemuFirmwareMatchDomain` in
libvirt 12.7.0; upstream: libvirt commit `19848f0`,
lists.libvirt.org 202510 msg00213, GitHub issue libvirt/libvirt#144).
The VM CONFIG stage therefore also strips the `firmware` attribute and
the `<firmware>` feature section from `<os>`: with the explicit
pflash `<loader>`/`<nvram>` intact, libvirt falls back to the
legacy/custom firmware path (identical QEMU launch), and S4 is
guest-initiated (sysfs) so the XML `pm` flag does not gate the
hibernate cycle — S4 passed 5/5 with the flag `no` in the pre-config
run. `tests/qemu_suspend_hibernate_test.sh` now applies the
working-VM blocks (both `enabled='yes'`, watchdog `action="none"`,
qxl) plus the `<os>` firmware strip before the cycles (the VM CONFIG
stage). Verified 2026-11-22 with a full 5-cycle E2E
(`tests/qemu_suspend_hibernate_test.sh --cycles 5`, exit 0): S3 5/5 —
a successful guest S3 puts the domain in `pmsuspended` in ~5 s per
cycle (libvirt's guest-initiated S3 state; `virsh resume` is
rejected on it: "Requested operation is not valid: domain is
pmsuspended"), `dompmwakeup` wakes it, the uptime stays continuous and
the marker and service state sets are intact — and S4 5/5 with all
five criteria (sentinel alive + fresh, uptime continuous, marker,
services, swap 0 B), the swap image written in ~6 s per cycle. Wake
edge case: when the guest runstate is `paused (prelaunch)` (a QEMU
8.2.1 state observed after a `system_reset`-style recovery while
libvirt still reports `pmsuspended`), `dompmwakeup` fails ("guest is
not in suspended state"); the test falls back to `virsh
qemu-monitor-command <vm> --hmp cont`, which empirically is a true S3
resume (the guest uptime stays continuous across the frozen period —
no cold boot).

### 4. S3/S4 Automated Test

**Script:** `tests/qemu_suspend_hibernate_test.sh` (sources `tests/vm.sh`
+ `lib/logging.sh`; the guest helpers are shared with section 2)

Automated end-to-end S3 (suspend-to-RAM) + S4 (hibernate) test on the
installed VM left behind by section 2. It runs a pre-cycle (baselines,
copies `post_install.sh` + `post_install/` into a guest scratch dir and
applies the `suspend_hibernate` task in standalone mode — no chroot —
then a cold reboot whose dmesg must show exactly one
`PM: Image not found`, proving `resume=` is effective), then N
S3+S4 cycles. It never touches the ISO or the VM's root disk; the
VM CONFIG stage (idempotent, before the pre-cycle) ensures the
domain XML carries the working-VM blocks — `<pm>` suspend-to-mem/
disk `enabled='yes'`, `<watchdog model="itco" action="none"/>`, and
a qxl video model (the section 2 VM is created with `<pm>
enabled='no'` + `action='reset'` + no explicit video — the config
that hangs the S3 transition, known issue 3) — and strips the `<os>`
`firmware` attribute + `<firmware>` feature section (libvirt 12.7.0
refuses to define `suspend-to-disk enabled='yes'` with the attribute
on this host; the explicit pflash loader/nvram keep the QEMU launch
identical — known issue 3). The blocks take effect
at QEMU process start, so a running domain is powered off, the XML
corrected and defined, and the domain started again (the
`on_poweroff=destroy` policy may undefine it after the graceful
shutdown; the corrected `virsh define` restores it). No-op when the
blocks already match.

**Prerequisites**

- The `voidful-test` domain from section 2, **running**, with the
  installed system reachable over SSH (credentials from the generated
  config; default `user` / `changeme`)
- Host: `virsh`, `sshpass`, `ping`, `ip`; run as root or a user with
  the libvirt system connection (e.g. a `libvirt`-group member)

**Usage**

```bash
# Full test (5 S3+S4 cycles, default credentials)
sudo ./tests/qemu_suspend_hibernate_test.sh

# Preflight + pre-cycle only (baseline, task application, reboot, sanity)
./tests/qemu_suspend_hibernate_test.sh --reboot-only

# Custom credentials / cycle count
./tests/qemu_suspend_hibernate_test.sh --user user --pass changeme --cycles 3
```

**Per-cycle flow**

1. Marker written to `/tmp/s4_marker` (`/tmp` is on the rootfs, not
   tmpfs: the marker survives cold boots — a sanity check, not a
   resume proof); the pre-hibernate uptime is recorded; the sentinel
   loop is started (base64 into `/tmp/s4_hb.sh` + PID file; writes
   `/tmp/s4_hb` every second).
2. **S3 (non-gating):** `sv once suspend` (detached); wait ≤120s for
   `domstate` = `paused` or `pmsuspended` (guest-initiated S3); wake:
   `virsh resume` (`paused`) or `virsh dompmwakeup` with the `--hmp
   cont` monitor fallback (the `paused (prelaunch)` edge case). On
   hang (the unconfigured-VM case — known issue 3, section 3) the
   domain is recovered with a hard `system_reset` + cold boot and the
   S3 cycle is counted as failed — reported in the summary, never the
   exit code (defensive: on an unconfigured test VM the hang was the
   observed outcome — 10/10, 2026-11-22; the VM CONFIG stage applies
   the working-VM blocks before the cycles, and the verified 5-cycle
   E2E (2026-11-22) passed S3 5/5 with `dompmwakeup` wake and no
   fallback needed).
3. **S4 (gating):** `sv once hibernate` (detached); wait ≤600s for
   `domstate` = `shut off` (the image write to swap — ~5s in
   practice). On a write timeout the cycle **fails**; the guest is
   waited for over SSH and only reset if unreachable. Then `virsh
   start` (restores the image — never `reset`, which would
   cold-boot) and all five criteria must hold:
   1. the sentinel process is alive **and** `/tmp/s4_hb` was written
      <15s ago (primary resume proof — hibernation freezes the loop,
      a true resume revives it; a cold boot leaves it dead and the
      file stale. Immune to the post-resume self-reboot (known issue
      1): even if the check runs after the reboot, the fresh-file
      requirement fails on the cold boot);
   2. `/proc/uptime` continuous (`post ≥ pre − 1s` and `post − pre ≤
      wall + 120s` — secondary: with a small pre-uptime a fast cold
      boot can also pass this check, the sentinel cannot);
   3. `/tmp/s4_marker` intact;
   4. the runit service state set is identical to the pre-cycle
      baseline (runit did not restart services);
   5. `swapon` reports `USED=0B` (the image was fully restored out of
      swap).
   There is deliberately no dmesg criterion: on this kernel the
   resume lines (`resuming from` / `freeing hibernation memory`) are
   printed before the image restore overwrites the ring buffer with
   the pre-hibernate contents, so a successful resume leaves no resume
   lines (verified on 7 true resumes); a cold boot's `PM: Image not
   found` survives, so a dmesg check could only ever see failures.
   S4 on the test VM is not flaky: the image write completes in ~5s
   and the resume succeeded on all E2E cycles and on 3/3 controlled
   experiments (the earlier "S4 failures" were this test's broken
   dmesg check plus a swap `$NF` column bug).

**Exit codes**

| Code | Meaning |
|------|---------|
| `0` | All S4 criteria passed for all cycles (S3 failures are counted + reported, not gating) |
| `1` | Preflight / pre-cycle / environment failure |
| `2` | One or more S4 criteria failed |

### 5. Reuse Test

Automated end-to-end test of the per-partition REUSE path (tickets 05–08).
A **base** is a full clean install on a fresh 30G qcow2 disk; each case
runs on a throwaway overlay of that base (backing = the base). Only the
overlay is discarded; the base is kept for reuse. The script is
`tests/qemu_reuse_test.sh`; it reuses the shared VM helpers
(`tests/vm.sh`) and the installer/verify flow of section 2
(`tests/qemu_boot_test.sh`), overriding only the globals that differ.

**Base / cached-base / overlay model**

1. **Base**: `ensure_base` boots the ISO on a fresh qcow2, runs the
   installer with `--base-config` (no `--reuse`), verifies the boot,
   drops a marker file (`.voidful_marker`) on `/data`, persists the
   stable identity tokens into a sidecar next to the base image —
   `data_uuid` (the backing partition's fs UUID, resolved through
   effective base passphrase; LUKS bases only), `esp_vsn` (best-effort,
   UEFI only), `extra_uuid` / `extra_disk` / `extra_pass_hash` (cross-disk
   cases, ticket 10 — the extra VM disk's `crypto_LUKS` container UUID,
   its device name, and the passphrase hash; the extra disk is prepared in
   the guest by `prepare_extra_disk` after the base's verify_boot) — then
   powers off. The sidecar is written **last**: a
   base whose image exists but whose sidecar is missing or malformed is
   deleted and rebuilt automatically (no manual cleanup needed).
2. **Cached base**: when the image + a valid sidecar exist, the base is
   reused without a fresh install. For a LUKS positive case the run's
   `--luks-passphrase` must hash-match the sidecar `luks_hash` (the
   container must open with it); `--expect-fail` runs skip the check
   (their passphrase is intentionally wrong). `--rebuild-base` forces a
   clean rebuild.
3. **Case**: a throwaway qcow2 with the base as backing store, booted
   from the ISO and installed with `--case-config`. `REUSE` partitions
   must resolve to the base's on-disk partitions 1:1 by position with
   FSTYPE + identity-token verification before any write. After the
   case the overlay is discarded and the base preserved.

**Negative case (`--expect-fail`)**

The installer is expected to **fail** at mapping validation before any
write (REUSE+LUKS containers are opened for inner-fs verification — a
reversible device-mapper state, no disk writes). Asserts: rc ≠ 0, the
on-disk state (`lsblk -lno NAME,TYPE,PARTTYPE,FSTYPE,UUID`) is
byte-identical before/after the case, and the error string
(`--expect-error STR`, fixed-string grep) is in the guest installer log
(`/var/log/voidful.log`). `verify_boot` and the marker oracle are
skipped (the system is expected not to boot). With a LUKS base,
`--base-luks-passphrase` is required (the run's `--luks-passphrase` is
the intentionally-wrong one).

**Marker oracle**

`--expect-marker present|absent` (default `absent`) asserts the base's
marker at `/data/.voidful_marker` after the case: `present` proves the
`REUSE` partition kept the base's data (the marker survives only if the
partition was never touched); `absent` is for cases where `/data` is
non-`REUSE` (wiped + reformatted in place, e.g. the self-demo).

**Cross-disk case (ticket 10)**

A case config may declare a REUSE row on a **second disk**: `--disk
__VOIDFUL_EXTRA_DISK__` plus `--uuid __VOIDFUL_EXTRA_UUID__` on that row.
The harness attaches a cached extra qcow2 (keyed by `BASE_KEY`, prepared
during the base build: one GPT partition, LUKS, btrfs `@home`, plus the
marker file) as the VM's second disk, and the sentinel placeholders are
replaced from the base sidecar. The positive case (`configs/reuse-crossdisk.conf`)
additionally asserts the extra-disk marker oracle automatically (the
marker must be PRESENT at `/home/.voidful_marker` on the installed
system — proving foreign mapping → crypttab/fstab → boot → mount). The
negative case (`configs/reuse-crossdisk-bad-uuid.conf`, run with
`--expect-fail --expect-error "no partition on"`) asserts the mapping
aborts before any write.

**Usage**

```bash
# Positive case (ticket 05): combined LUKS passphrase + keyfile
./tests/qemu_reuse_test.sh --iso /path/to/void-live-x86_64-base.iso \
    --base-config configs/reuse-base-luks.conf \
    --case-config configs/reuse-luks.conf \
    --luks-passphrase voidful --luks-keyfile /tmp/luks.key \
    --expect-marker present

# Negative case (ticket 05): wrong base passphrase — must fail at
# mapping, disk state byte-identical
./tests/qemu_reuse_test.sh --iso /path/to/void-live-x86_64-base.iso \
    --base-config configs/reuse-base-luks.conf \
    --case-config configs/reuse-luks.conf \
    --expect-fail --expect-error map_partitions_for_reuse \
    --base-luks-passphrase voidful --luks-passphrase WRONG

# Self-demo (fresh install, marker must be ABSENT)
./tests/qemu_reuse_test.sh --iso /path/to/void-live-x86_64-base.iso \
    --base-config configs/reuse-base.conf --case-config configs/reuse-fresh.conf \
    --expect-marker absent

# Cross-disk case (ticket 10): /home REUSEd from a second disk
./tests/qemu_reuse_test.sh --iso /path/to/void-live-x86_64-base.iso \
    --base-config configs/reuse-base.conf \
    --case-config configs/reuse-crossdisk.conf \
    --expect-marker present
```

**Options**

| Option | Meaning |
|--------|---------|
| `--iso FILE` | Void Linux live ISO (boots both base and case); required |
| `--base-config CONF` | Clean-install config used to build the base (no `--reuse`); required |
| `--case-config CONF` | Per-case config; `--reuse "yes" --uuid <uuid>` on `REUSE` partitions (the sentinel `--uuid "__VOIDFUL_DATA_UUID__"` makes the harness inject the base's real data UUID); required |
| `--base-key KEY` | Name of the cached base (default: `<base-config stem>-<firmware>-<cpu-arch>`) |
| `--expect-marker M` | Marker oracle expectation: `absent` (default) or `present` |
| `--expect-fail` | Negative case (see above) |
| `--expect-error STR` | Error string to assert with `--expect-fail` (fixed-string grep; default: the harness's built-in negative expectation) |
| `--rebuild-base` | Force a clean rebuild of the cached base |
| `--firmware FW` | `uefi` (default) or `bios` |
| `--cpu-arch ARCH` | `x86_64` (default) or `i686` |
| `--luks-passphrase PASS` | Case LUKS passphrase (or `LUKS_PASSPHRASE` env var) |
| `--base-luks-passphrase PASS` | Passphrase used for the base build (default: the run's `LUKS_PASSPHRASE`); required for a negative run with a LUKS base |
| `--luks-keyfile FILE` | Local keyfile copied to the live system (combined credentials): the case still prompts for the passphrase at boot (the keyfile is not in the initramfs); the keyfile is exercised by the post-boot crypttab mount |
| `--reinstall` | Pass `--reinstall` to the case install (ticket 08 Reinstall+Reuse composition) |
| `--assert-swap-active` | Assert an active swap device after the case boot (ticket 08 swap matrix) |

**Safety**

The ISO is a separate cdrom device and is never touched. Teardown uses
the shared `destroy_vm()` (power off + undefine; never
`--remove-*`). On a failed case the VM is **left running** for
inspection; the next run's startup teardown cleans it up. A broken base
(image without a valid sidecar) is recovered automatically on the next
run.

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
