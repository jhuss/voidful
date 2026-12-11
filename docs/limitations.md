# Known Limitations

This document lists features that the voidful installer does **not** currently support. These limitations are intentional and may be addressed in future versions.

## Unsupported Features

### Reuse Mode

| Feature | Status | Notes |
|---------|--------|-------|
| **REUSE on `/`** | ❌ Not supported | `--reuse "yes"` is forbidden on the root partition (validate_config check 12): the clone is a `tar` merge and would leave stale files on a reused `/`. |
| **Swapping in REUSE** | ❌ Not supported | Swap is never `REUSE` — it is always cleared in place (`wipefs -a`) and re-created (`mkswap`). The hibernation blob is intentionally not preserved; re-create it on the installed system with `sudo ./post_install.sh suspend_hibernate`. |
| **Changing the LUKS passphrase on a REUSE container** | ❌ Not supported | The container must already be openable with the provided credentials (`LUKS_PASSPHRASE` and/or `LUKS_KEYFILE`); a wrong key is a hard error before any disk write. The installer never runs `luksChangeKey` (a keyfile can be added to a second slot via `LUKS_KEYFILE`). |
| **1:1 positional mapping** | ⚠️ Constraint | The configured `TARGET_DISK` rows (including any code-appended swap) must match the on-disk partition count of `TARGET_DISK`; boot-mode reconciliation is skipped in reuse mode, so a UEFI base's ESP must be listed even on BIOS (it is mapped but unused at boot). REUSE rows on a foreign disk (`--disk`, checks 17–18) are exempt from the count check — they resolve by `--uuid` within their own disk (cross-disk reuse). |
| **Swap position** | ⚠️ Constraint | With `SWAP_TYPE="partition"`, the swap partition is appended to the end of the configured list, so it maps onto the **last** on-disk partition — base and case `SWAP_TYPE` must agree (`partition` base needs a `partition` case, and vice versa). A base with no swap partition requires `SWAP_TYPE="file"` or `none` in the case config. |

### Disk Layout

| Feature | Status | Notes |
|---------|--------|-------|
| **LVM** | ❌ Not supported | No Logical Volume Manager support. Use LUKS + LVM after installation if needed. |
| **RAID** | ❌ Not supported | No software RAID (mdadm) or hardware RAID configuration. |
| **Non-contiguous partitions** | ❌ Not supported | All partitions must be sequential on the target disk. |

### Installation Source

| Feature | Status | Notes |
|---------|--------|-------|
| **Network installation** | ❌ Not supported | The installer is offline-only. Uses the live ISO rootfs as the base system. |
| **Custom package repository** | ❌ Not supported | No packages are ever downloaded or installed — the installer only *removes* packages from the cloned live rootfs. No network access or custom repository sync is allowed. See `AGENTS.md` for Zero Internet Dependency constraint. |
| **Partial clone** | ❌ Not supported | The entire live system rootfs is cloned. Cannot selectively clone packages. |

### Encryption

| Feature | Status | Notes |
|---------|--------|-------|
| **LUKS passphrase** | ✅ Supported | All LUKS partitions share one passphrase. Per-partition passphrases are not supported. |
| **LUKS keyfile** | ✅ Supported | Keyfile mode is supported via `LUKS_KEYFILE`. |
| **Passphrase + keyfile** | ✅ Supported | Both can be set simultaneously: the keyfile automates post-install mounts of LUKS partitions; at boot the keyfile is on the decrypted root (not in the initramfs), so the passphrase prompt is the interactive fallback (see Boot Edge Cases). |
| **LUKS + Btrfs** | ✅ Supported | See `docs/luks.md` for LUKS + Btrfs subvolume mount order. |
| **Multiple LUKS partitions** | ✅ Supported | Multiple encrypted partitions are supported with the same passphrase. With 2+ LUKS partitions, a LUKS root, `LUKS_PASSPHRASE` set and `LUKS_KEYFILE` unset, the boot prompt appears **once** (single-prompt mode — see `docs/luks.md`), not once per partition. |

### Boot Edge Cases (LUKS)

| Case | Behavior | Why |
|------|----------|-----|
| **Non-LUKS root + LUKS non-root partitions** | Per-device prompt (one per encrypted partition) | Single-prompt mode requires the root to be LUKS: the shared keyfile lives on the decrypted root, which cannot be read before the root itself is unlocked. dracut therefore unlocks the non-root devices with individual prompts. |
| **`LUKS_KEYFILE` set (keyfile mode)** | Per-device prompt (one per encrypted partition) | The user keyfile is intentionally **not** copied into the initramfs (it stays on the decrypted root only). At boot, dracut cannot read it yet, so it falls back to the interactive passphrase prompt for every `rd.luks.uuid` device. The passphrase (LUKS slot 0) always works; the keyfile automates post-install mounts, not the initial boot. |
| **Hibernation resume on a LUKS-encrypted swap partition** | ⚠️ Not configured | `post_install/suspend_hibernate.sh` skips the `resume=` kernel parameter when the fstab swap entry is a `/dev/mapper/` device: resuming from hibernation would need the swap device's own keyfile in the initramfs (a swap *file* on the encrypted root does work — the root's LUKS is unlocked by the initramfs at boot). Remedy: add the swap LUKS device to `/etc/crypttab` and rebuild the initramfs manually. |

### Bootloader

| Feature | Status | Notes |
|---------|--------|-------|
| **GRUB** | ✅ Supported | Both UEFI and BIOS modes. `grub-install --bootloader-id=void_grub --recheck`. UEFI additionally guarantees the `/EFI/BOOT/BOOTxx.EFI` fallback, verifies the NVRAM entry, and detects Secure Boot (see `docs/user_config.md`, "UEFI Boot Hardening"). |
| **systemd-boot** | ❌ Not supported | Only GRUB is supported as a bootloader. |
| **Secure Boot** | ❌ Not supported | voidful installs **unsigned** GRUB. With Secure Boot enabled, the firmware rejects the unsigned image and reports "no bootable OS". The installer detects Secure Boot (via the `SecureBoot` EFI variable) and warns explicitly; the user must disable Secure Boot in the firmware settings. No offline remedy exists (signing GRUB or shipping shim requires a key or network access). |
| **No bootloader** | ✅ Supported | Set `BOOTLOADER="none"` to skip bootloader installation (the grub packages are also removed during cleanup). |

### System Configuration

| Feature | Status | Notes |
|---------|--------|-------|
| **Wireless networks** | ⚠️ Partial | Static and DHCP wired networks are supported. Wireless requires manual configuration via `wpa_supplicant`. |
| **Multiple users** | ❌ Not supported | Only one regular user can be created (`CREATE_USER="yes"`). |
| **Custom runit services** | ✅ Supported | The stock layout is restored in the chroot (real live-ISO `/var/service` directory replaced by the stock symlink to `/run/runit/runsvdir/current`); `ENABLED_SERVICES` are linked into the watched `default` runsvdir alongside the 12-service live base set. |
| **Locale generation** | ✅ Supported | Single locale via `LOCALE` variable. |
| **Install-time package list** | ❌ Not supported | No `INSTALL_PACKAGES` support (removed — it required network `xbps-install -Sy`). The offline clone installs only the live ISO's rootfs; add packages post-installation. |
| **Suspend / hibernate (S3/S4)** | ⚠️ Partial | Not enabled by default: the on-demand task `sudo ./post_install.sh suspend_hibernate` writes `resume=`/`resume-offset=` into the GRUB command line and installs one-shot runit services (`sv once suspend` / `sv once hibernate`; stopped at boot via `down` files). S4 hibernate + resume-from-image is validated on QEMU (q35 + ICH9 + OVMF — S4 fully supported there, see `docs/post_install.md`). Gaps: LUKS-encrypted swap partitions (see Boot Edge Cases); test-VM anomalies: a post-resume self-reboot (RESOLVED 2026-11-22 — QEMU iTCO watchdog; test VM patched), one failed resume (cycle 7; open); S3 hangs mid-transition on an unconfigured test VM (`<pm>` `enabled='no'`) — the automated test applies the working-VM config first (VM CONFIG stage) and S3 passes 5/5 (verified 2026-11-22; see `docs/post_install.md` S3/S4 section and `docs/e2e_boot_test.md` known issue 3). |

## Hardware Limitations

| Limitation | Details |
|------------|---------|
| **Architecture** | x86_64 (tested). Other architectures (aarch64, riscv64) may work but are untested. |
| **Disk size** | Minimum 8GB recommended. No maximum limit (GPT supports > 2TB). |
| **CPU** | No minimum CPU requirements. Requires 64-bit x86_64. |
| **RAM** | Minimum 1GB (2GB recommended for desktop installs). Swap may be needed for less. |

## Workarounds

For unsupported features, consider post-installation configuration using standard Void Linux tools.

### GRUB device probing inside the live session (testing note)

When the installer runs **inside the minimal Void live ISO** (e.g. via `qemu_boot_test.sh` or a bare live boot),
`grub-install` / `grub-probe` may emit errors such as:

```
grub-probe: error: failed to get canonical path of `devtmpfs'.
```

This is **not** a bootloader failure and does not occur on real hardware. The minimal live initramfs does not fully
initialize the kernel block device (`/dev/vda`) before the post-clone GRUB step runs, so `grub-probe` cannot resolve the
drive geometry in `devtmpfs`. On real hardware — which has a complete `eudev` (or `mdev`) device-manager stack — `/dev/vda` is
fully initialized by the time GRUB installs (installed to its MBR; see `_install_grub()`), so this warning never appears.

If you observe these messages during automated testing, they are an environment artifact of the minimal live session,
not a regression in bootloader installation.

### `btrfs subvolume list -s` is unreliable (btrfs-progs v6.11, testing note)

On the installed system's btrfs-progs (v6.11), `btrfs subvolume list -s /` returns **empty even when a default
subvolume is set** — it is not a valid verification of `btrfs subvolume set-default`. Verified on a QEMU install:
after `set-default 5` (top level) and `set-default 256` (subvolume `@`), a bare `mount /dev/mapper/<dev>` (no
`subvol=` option) correctly landed on the newly-defaulted subvolume in both cases, while `list -s` stayed empty.

To verify the default subvolume, use a behavioral check instead:

```bash
# Bare mount (no subvol= option) — shows the DEFAULT subvolume's contents
mkdir -p /tmp/btrfs_default_check
mount /dev/mapper/luks-root /tmp/btrfs_default_check
ls /tmp/btrfs_default_check   # rootfs contents (bin, etc, ...) = default is @; empty = top level
umount /tmp/btrfs_default_check
```

The installer itself does not depend on `list -s` — it checks `set-default`'s exit code (see
`docs/user_config.md`, step 18).


