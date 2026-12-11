# Configuration Pattern

Configuration files are shell-sourceable and use a function-based approach for partition definitions. This document covers the complete configuration syntax, validation rules, and examples.

## Global Settings

```bash
TARGET_DISK="/dev/sda"           # Target disk for installation
TARGET_DIR="/mnt"                # Mount point for root partition
END_ACTION="none"                # none, shutdown, reboot
BOOTLOADER="grub"                # "grub" or "none"
SWAP_TYPE="partition"            # "partition", "file", or "none"
SWAP_SIZE="4G"                   # Swap size (partition or file)
ENABLED_SERVICES=""              # Comma-separated list of runit services
HOSTNAME="voidful"               # System hostname
LOCALE="en_US.UTF-8"            # System locale
KEYMAP="us"                      # Keyboard layout
TIMEZONE=""                     # Timezone (e.g., America/Argentina/Buenos_Aires; empty = keep system default)
ROOT_PASS=""                     # Root password (or via ROOT_PASS env var)
CREATE_USER="yes"                # Create regular user
USER_LOGIN="user"               # Login username
USERNAME="Void User"            # Full display name
USER_GROUPS="wheel"             # Supplementary groups
USER_PASS=""                    # User password (or via USER_PASS env var)
TEXTCONSOLE="0"                 # GRUB text console (0=graphical, 1=text)
```
ISSUE_MESSAGE='                   # Custom ASCII art and information for /etc/issue

      __p888888q__           Void Linux
    _q888P"  "Y888p_         Kernel: $(uname -r)
   d888"  _pp_  "888b        Arch:   $(uname -m)
  (888|  d8888b  |888)       Uptime: $(uptime -p)
   Y888_ "Y88P" _888P
    "q888p_  _q888p"
       ""Y8888P""
'
```

### `TARGET_DIR` Initialization

`TARGET_DIR` is set in the global settings (default: `/mnt`). It is created with `mkdir -p` by the installer before mounting any partitions. It can be configured in the config file or overridden via command-line argument.

### Network Configuration (Optional)

For DHCP or static IP setups, the following variables may be set:

```bash
NETWORK_DEVICE="eth0"            # Network interface name
NETWORK_MODE="dhcp"              # "dhcp" or "static"
# For static mode:
NETWORK_IP="192.168.1.100"
NETWORK_GATEWAY="192.168.1.1"
DNS_SERVERS="8.8.8.8,1.1.1.1"    # Comma-separated (static mode; empty → DNS via DHCP)
```

`DNS_SERVERS` is only used in `static` mode. When set, the values (comma-separated, e.g. `8.8.8.8,1.1.1.1`) are written to `/etc/dhcpcd.conf` as `static domain_name_servers=…`. When unset/empty in static mode, the line is omitted and DNS is obtained via DHCP. In `dhcp` mode DNS always comes from the DHCP server (no `DNS_SERVERS` needed).

## Partition Definitions

The `define_partition()` function is defined in `lib/config.sh`. Configuration files source this function before calling it. It is not a standalone function — it relies on `log_error()` from `lib/logging.sh`.

Each partition is defined using `define_partition` with named parameters:

```bash
define_partition \
  --mount "/boot/efi" \
  --size "+100M" \
  --fs "vfat" \
  --luks "no"
```

### Parameters

| Parameter | Required | Default | Description |
|---|---|---|---|
| `--mount` | Yes | — | Mount point (e.g., `/`, `/home`, `/boot/efi`) |
| `--size` | No | `""` (remaining) | Size in MB/GB/TB (e.g., `+100M`, `4G`, `2T`, empty for remaining) |
| `--fs` | Yes | — | Filesystem type (`ext4`, `vfat`, `btrfs`, `xfs`) |
| `--luks` | No | `"no"` | `yes` or `no` |
| `--subvol` | No | `""` (none) | Btrfs subvolume name (e.g., `@`, `@home`) — only meaningful with `--fs "btrfs"` |
| `--reuse` | No | `"no"` | `yes` or `no` — reuse the existing partition at this mount point (forbidden on `/`) |
| `--uuid` | Conditional | `""` (none) | Identity token of the partition to reuse (required when `--reuse "yes"`): a 32-hex serial, a 36-char dashed UUID, or a 4-4-hex volume serial |
| `--disk` | No | `""` (= `TARGET_DISK`) | Disk the partition lives on (REUSE rows only, checks 17–18): an absolute device path. A foreign-disk row is resolved by its `--uuid` within that disk's partitions, not positionally (cross-disk reuse) |

### Sourcing Order

The installer must source `lib/config.sh` (which defines `define_partition()`) **before** sourcing the configuration file:

```bash
source "lib/config.sh"
source "${CONFIG_FILE}"
```

This ensures `define_partition()` is available when the config file is parsed.

### REUSE_MODE

`REUSE_MODE` is a **derived** global — set by `validate_config`, never by the config file: `true` when any partition declares `--reuse "yes"`, `false` otherwise. It is the single branch flag consumed by the pre-install unmount gate and the partitioning stage.

### Reuse Mode

When `REUSE_MODE` is `true`, the partitioning stage switches from re-layout to **1:1 positional mapping**: the configured partition list (including any code-appended swap partition) maps onto the on-disk partitions one-to-one, in order. No partition table is regenerated (`sfdisk` is never run), and REUSE partitions are never reformatted. Non-REUSE partitions on the disk are cleared in place (`wipefs -a`) and reformatted without re-partitioning. Before any of this, the existing state on the target disk is unmounted (partitions, LUKS sub-device mounts, LUKS mappers).

**Identity verification before any write.** For every REUSE partition, `map_partitions_for_reuse` (lib/partitioning.sh) verifies the on-disk filesystem type against `--fs` and the `--uuid` token against the on-disk identity — the 32-hex partition serial (`lsblk`) for plain filesystems, the LUKS container UUID for `crypto_LUKS` partitions (opening the container with the provided credentials to check it), and the 4-4-hex volume serial for vfat. A mismatch, a wrong LUKS passphrase, or a partition-count mismatch is a hard error that aborts the install before any disk write. This token check is the disambiguator: a same-fs-type positional swap (e.g. two ext4 data partitions) would otherwise be preserved silently, and an unattended installer must abort loudly on a mismatched layout instead of continuing. The cost is one `lsblk` run and pasting the token into the config; in exchange the dry run stays disk-free (check 16 — the token is format-checked at validation, its value only at mapping time).

**Cross-disk REUSE.** A REUSE row may declare `--disk <path>` pointing at a disk other than `TARGET_DISK` (checks 17–18: REUSE-only, absolute device path). Such a row is resolved by its `--uuid` token within that disk's partitions — exactly one match, or a hard error listing that disk's partitions — and then verified exactly like a same-disk REUSE partition (fs / LUKS open / inner fs / serial). The count check applies to `TARGET_DISK` rows only; foreign rows are listed in the mismatch output with their disk. See `configs/machine-reuse.conf` (the real machine: `/home` on a second disk) and `configs/reuse-crossdisk.conf` (E2E case).

**Boot-mode reconciliation is skipped in reuse mode.** The configured list must match the on-disk layout exactly, including firmware-incompatible partitions: a base built for UEFI and reused on BIOS hardware must still list the ESP (it is mapped but unused at boot).

`validate_config` checks 12–18 govern `--reuse` / `--uuid` / `--disk` / `REUSE_MODE`:

- **Check 12**: `--reuse "yes"` is forbidden on `/` — the clone is a `tar` merge, so a reused `/` would silently preserve stale files.
- **Check 13**: `REUSE_MODE` is derived when any partition declares `--reuse "yes"` (it then skips size checks 3–4 — sizes are accepted but ignored, since the on-disk layout is authoritative).
- **Check 14**: every REUSE partition must carry `--uuid` (the identity token; without it a same-fs-type positional swap would be preserved silently).
- **Check 15**: `--uuid` is only valid together with `--reuse "yes"`.
- **Check 16**: the `--uuid` token format — 32-hex partition serial, 36-char dashed UUID, or 4-4-hex volume serial. Format-only; the value is verified against the on-disk identity at mapping time (after the pre-install unmount).
- **Check 17**: `--disk` is only valid together with `--reuse "yes"` — a foreign-disk partition is always a REUSE partition (its data lives on that disk).
- **Check 18**: `--disk` must be an absolute device path (e.g. `/dev/nvme0n1`); existence is verified at mapping time, keeping the dry run disk-free.

The LUKS rules also apply to REUSE+LUKS partitions: check 5 (at least one of `LUKS_PASSPHRASE` / `LUKS_KEYFILE` must be set — the pre-existing container is opened with the provided credentials at mapping time) and check 8 (LUKS requires an unencrypted `/boot`, plus `/boot/efi` on UEFI).

`--reinstall` and reuse are orthogonal and composable (glossary §14): `--reinstall` on its own re-runs the full pipeline with a fresh `sfdisk` re-layout (no data preserved); with a reuse config the pre-install unmount still runs, but the partitioning stage takes the reuse branch — no re-layout, REUSE partitions keep their data.

Example — a LUKS-encrypted `/data` reused by its container UUID (see `configs/reuse-luks.conf`):

```bash
define_partition --mount "/data" --size "+8G" --fs "ext4" \
    --luks "yes" --reuse "yes" --uuid "9f4a2b1e-8c3d-4e5f-a6b7-2d3e4f5a6b7c"
```

Example — a `/home` on a **second disk**, reused by its LUKS container UUID (see `configs/machine-reuse.conf`):

```bash
define_partition --mount "/home" --size "" --fs "btrfs" \
    --luks "yes" --subvol "@home" --reuse "yes" \
    --uuid "123e4567-e89b-12d3-a456-426614174000" --disk "/dev/nvme0n1"
```

The `__VOIDFUL_DATA_UUID__` / `__VOIDFUL_ESP_VSN__` / `__VOIDFUL_EXTRA_DISK__` / `__VOIDFUL_EXTRA_UUID__` tokens in `configs/reuse-*.conf` are test-harness placeholders (`tests/qemu_reuse_test.sh` replaces them with the base disk's real values — the extra-disk pair resolves the cached extra VM disk) — they are not an installer feature.

> **Documented example.** `configs/example-reuse.conf` is the canonical plain (non-LUKS) reuse configuration: paste the data partition's real `lsblk` token into its `--uuid` and run. The `configs/reuse-*.conf` files are the end-to-end harness cases (`tests/qemu_reuse_test.sh`) — the same layouts with the sentinel placeholders above.

### SWAP_TYPE and SWAP_SIZE

These variables control swap configuration for the target system.

```bash
SWAP_TYPE="partition"
SWAP_SIZE="4G"
```

Or:

```bash
SWAP_TYPE="file"
SWAP_SIZE="4G"
```

Or no swap:

```bash
SWAP_TYPE="none"
```

When `SWAP_TYPE="none"`, no swap partition or file is created. This is suitable for minimal installs, containers, or systems with sufficient RAM.

### SWAP_SIZE Validation

`SWAP_SIZE` does NOT accept the `+` prefix (unlike partition sizes). Swap is an absolute size, not a "remaining space" value. The format must match `^[0-9]+[MG]$`.


**Key rules:**
- No `+` prefix allowed (unlike partition sizes)
- No `T` (terabyte) suffix — use `G` for large swap sizes
- Minimum recommended: `4G` (or `2G` for systems with ≥ 8GB RAM)
- Exit code `1` for validation failure

### User Configuration

Beyond partitions, the installer configures the target system's hostname, locale, keymap, root password, and optional regular user:

```bash
HOSTNAME="mydesktop"
LOCALE="en_US.UTF-8"
KEYMAP="us"
ROOT_PASS="rootpass123"
CREATE_USER="yes"
USER_LOGIN="juan"
USERNAME="Juan Perez"
USER_PASS="juandpass"
USER_SHELL="/bin/bash"
USER_GROUPS="wheel"
TEXTCONSOLE="0"
```

### Parameters

| Parameter | Required | Default | Description |
|---|---|---|---|
| `HOSTNAME` | No | `voidful` | System hostname |
| `LOCALE` | No | `en_US.UTF-8` | System locale |
| `KEYMAP` | No | `us` | Console keymap (persisted in `/etc/rc.conf`; applied at boot by `core-services/03-console-setup.sh` via `loadkeys`) |
| `TIMEZONE` | No | `""` (system default) | Timezone name under /usr/share/zoneinfo |
| `ROOT_PASS` | No | skipped (not set) | Root password (env var or config; no interactive prompt) |
| `CREATE_USER` | No | `no` | `yes` or `no` — whether to create a regular user |
| `CREATE_USER_GROUP` | No | `no` | `yes` or `no` — create a group named after `USER_LOGIN` and make it the user's primary group; `users` moves to supplementary groups. Only consulted when `CREATE_USER="yes"` |
| `USER_LOGIN` | Conditional | — | Login username (required if `CREATE_USER="yes"`) |
| `USERNAME` | No | `${USER_LOGIN}` | Display name / GECOS comment (defaults to `USER_LOGIN` if unset) |
| `USER_PASS` | Conditional | skipped (not set) | Regular user password (env var or config; no interactive prompt) |
| `USER_SHELL` | No | `/bin/bash` | User login shell |
| `USER_GROUPS` | No | `wheel` | Comma-separated groups for the user |
| `TEXTCONSOLE` | No | `0` | Enable text-mode GRUB boot menu (`0` or `1`) |

### Installation Mode

Voidful uses a **system clone approach** (offline-first): the entire live system rootfs is copied to the target disk, then unnecessary packages are removed. See `docs/clone_mode.md` for implementation details.

### `TEXTCONSOLE` Behavior

When `TEXTCONSOLE` is set to a truthy value (`1`, `yes`, `true`, or `on`, case-insensitive), the installer sets `GRUB_TERMINAL_OUTPUT=console` in `/etc/default/grub` inside the chroot, forcing GRUB to use the text-mode console. When it is `0`, `no`, or unset, `GRUB_TERMINAL_OUTPUT` is left at its default (text + console combined, no forced console). An unrecognized value also falls back to the default (no forced console). Applied in `docs/user_config.md` during chroot configuration.

### Sudo Access

When `CREATE_USER="yes"`, the user is created with the shared `users` group as primary group and `-G "${USER_GROUPS}"` (default `wheel`). With `CREATE_USER_GROUP="yes"`, the primary group is `<USER_LOGIN>` (created when absent) and `users` is appended to the supplementary groups. Sudo configuration is unconditional and does not depend on the user's groups:

- `/etc/sudoers.d/wheel` is always written with `%wheel ALL=(ALL) SETENV: ALL` (and `chmod 0440` applied), so any user in the `wheel` group can run sudo.
- No per-user sudoers file is created and no `visudo -c` check is run.

See `docs/user_config.md` for complete sudo configuration details.

## Validation Rules

1. `TARGET_DISK` must be set and point to a valid block device — checked in the pre-flight stage (`stage_preflight`, exit code `2`), not during config validation
2. `END_ACTION` must be one of: `none` (default), `shutdown`, `reboot`. **Not validated during config load** — an unknown value is only caught in the end-action stage (exit code `9`)
3. `SWAP_TYPE` must be one of: `partition`, `file`, or `none`
4. `SWAP_SIZE` is used when `SWAP_TYPE` is `"partition"` or `"file"`; it is ignored when `SWAP_TYPE` is `"none"`
5. At least one of `LUKS_PASSPHRASE` or `LUKS_KEYFILE` must be exported when any partition has `--luks "yes"` (both can be set for passphrase + keyfile fallback). With 2+ LUKS partitions, a LUKS root, `LUKS_PASSPHRASE` set and `LUKS_KEYFILE` unset, the installer runs in **single-prompt mode**: the boot prompt appears once instead of once per partition (see `docs/luks.md`)
6. At least one partition must be mounted at `/`
7. UEFI systems require a vfat partition mounted at `/boot/efi`
8. Partition sizes must be valid (positive integers with optional `+` prefix and M/G/T suffix, or empty for remaining)
9. Only the LAST partition may have an empty size (remaining space). All other partitions must have explicit sizes.
10. `CREATE_USER="yes"` requires `USER_LOGIN` — enforced in the chroot stage (user creation is silently skipped with a log message when `USER_LOGIN` is unset); `USER_PASS` is optional (skipped when unset, no interactive prompt)
11. `USER_LOGIN` must match `^[a-z][a-z0-9_-]{0,31}$` (validated in the chroot stage)
12. `USER_PASS` is used as-is when set (no length validation); when unset, no password is set for the user
13. `USER_GROUPS` is **not** validated — groups that do not exist are tolerated (`useradd -G` failures are logged but non-fatal); on the target system the standard groups exist
14. `TEXTCONSOLE`: truthy values (`1`/`yes`/`true`/`on`) enable the text-mode console; `0`/`no`/unset leave the default. No hard validation — unrecognized values fall back to the default (no forced console)
15. `BOOTLOADER`: not validated during config load (only the `--bootloader` CLI argument is validated, exit code `1`); accepted values are `grub` or `none`
16. LUKS partitions require BOTH `/boot` (kernel/initramfs) AND `/boot/efi` (UEFI only) — GRUB must read kernel/initramfs from unencrypted partitions
17. When LUKS is used, at least one partition must have `--mount "/boot"` with `--luks "no"` (unencrypted boot partition)
18. When TIMEZONE is set, /usr/share/zoneinfo/${TIMEZONE} must exist as a regular file (validated in stage 2, before any disk operation)
19. `--reuse "yes"` is forbidden on the root partition — the clone is a tar merge and would leave stale files on a reused `/`
20. `--uuid` is required on every `--reuse "yes"` partition
21. `CREATE_USER_GROUP` is not value-validated (anything but `yes` behaves as `no`); with `yes`, the per-user group is created only when absent (idempotent on reinstall) and `users` is added to the supplementary groups unless already listed or equal to the login name
22. `--uuid` on a non-`--reuse` partition is an error (fail-fast)
23. The `--uuid` token is format-checked against three shapes (32-hex serial, 36-char dashed UUID, 4-4-hex volume serial); its **value** is verified only at mapping time, keeping the dry run disk-free
24. `REUSE_MODE` (any partition `--reuse "yes"`) skips the size checks (rules 8–9): `--size` is accepted but ignored, and mid-list empty sizes are not rejected
25. Array length consistency: `PART_SIZES`, `PART_FS`, `PART_LUKS`, `PART_REUSE`, and `PART_UUIDS` are each checked against `PART_MOUNTS`
26. `REUSE` and `LUKS` may coexist on a partition — subject to the credentials check (rule 5)

### Disk Size Validation

When `SWAP_TYPE="partition"`, the partitioning stage checks (via `_adjust_partition_sizes_for_swap`) that the requested partition sizes fit within the target disk; on "Disk too small" the stage fails with exit code `1`. No disk-size check is performed during config validation (`validate_config`).

### ENABLED_SERVICES Parsing

The `ENABLED_SERVICES` variable is a comma-separated string of runit service names. During service enabling, the string is split on commas into a bash array. It is parsed in `lib/chroot_tasks.sh` during the chroot configuration phase (AGENTS.md Pipeline Step 5b), not during config validation. Service names are not validated at config load.

**Execution (inside chroot):**
- The stock runit layout is restored: the live image's real (unwatched) `/var/service` directory is replaced with the stock symlink `/var/service -> ../run/runit/runsvdir/current`, and `/etc/runit/runsvdir/default` is ensured to exist
- Services are enabled by symlinking into the watched runsvdir: `ln -sfn /etc/sv/<service> /etc/runit/runsvdir/default/<service>`
- A service with no matching directory in `/etc/sv/` is warned about and skipped (non-fatal)

**Note (live-ISO clone):** User services are added to the watched `default` runsvdir alongside the 12-service live base set; the stock `/var/service` symlink is restored so post-boot manual enable/disable via `/var/service` works.

## Parsing & Validation Flow

The installer processes configuration files through a defined sequence:

1. **Source Config**: `source "${CONFIG_FILE}"` — loads global variables and executes all `define_partition` calls, populating partition arrays.
2. **Validate Globals** (`validate_config` in `lib/config.sh`): Check `SWAP_TYPE` is valid, `SWAP_SIZE` format, LUKS credentials are properly set (if any partition has `--luks "yes"`), and `TIMEZONE` (when set) points to an existing zoneinfo file. `TARGET_DISK` and `END_ACTION` are intentionally NOT checked here (pre-flight stage and end-action stage respectively).
3. **Assemble Partition Table**: Iterate over `PART_MOUNTS`, `PART_SIZES`, `PART_FS`, `PART_LUKS` in parallel to build the sfdisk layout.
4. **Cross-Validate**:
   - At least one partition must mount at `/`
   - UEFI systems require a vfat partition at `/boot/efi`
   - LUKS partitions require BOTH `/boot` (unencrypted, for kernel/initramfs) AND `/boot/efi` (UEFI only, for GRUB EFI binary)
   - LUKS partitions must have at least one credential source (`LUKS_PASSPHRASE` and/or `LUKS_KEYFILE`); both can be set for passphrase + keyfile fallback
   - Partition sizes must be positive integers with M/G/T suffix, or empty for remaining space
5. **Pass to Partitioning Module**: The validated partition table is passed to `partitioning.sh` for sfdisk generation and formatting.

### validate_config() Function

The `validate_config()` function in `lib/config.sh` orchestrates the parsing and validation flow described above. It calls individual validation checks for each configuration category.

### Example Config Files

The `configs/` directory contains reference configurations demonstrating common installation scenarios:

- `example-uefi.conf` — UEFI + ext4, no LUKS
- `example-btrfs.conf` — Btrfs with subvolumes
- `example-minimal.conf` — Minimal single partition
- `example-encrypted.conf` — UEFI + LUKS + ext4 (with `/boot/efi` + `/boot`)
- `example-encrypted-btrfs.conf` — UEFI + dual LUKS + Btrfs subvolumes (with `/boot/efi` + `/boot`)
- `example-bios-ext4.conf` — BIOS + ext4, no LUKS

Each example is fully functional and can be used as a starting point for custom configurations.
