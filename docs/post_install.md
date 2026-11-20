# Post-Install Task Suite

Post-install work is a suite of **self-contained task scripts** in
`post_install/`. A task script sources only `post_install/common.sh`
(no installer code), never mounts or unmounts, and reads its context
only from environment variables set by the orchestrator that launches
it:

| Variable | Installer mode | Standalone mode |
|---|---|---|
| `ROOT_DIR` | mounted `TARGET_DIR` | `/` (the booted system) |
| `POST_INSTALL_MODE` | `installer` | `standalone` |

`common.sh` also provides `pi_run()`: the only chroot-vs-direct
indirection a task uses. In installer mode `pi_run` runs the command
through the chroot the index entered (the index has bind-mounted
`/dev`, `/dev/pts`, `/sys`, `/proc`); in standalone mode it runs the
command directly on the booted system.

## Two orchestrators

| Mode | Entrypoint | When | ROOT_DIR | grub-mkconfig via | Mounts |
|---|---|---|---|---|---|
| Installer | `post_install/index.sh` (stage 8, via `POST_INSTALLATION_SCRIPT`) | During the install, before teardown | mounted `TARGET_DIR` | `chroot "$ROOT_DIR"` | index enters the chroot (bind mounts) and releases them at the end |
| Standalone | `./post_install.sh` | After the installed system has booted | `/` | directly | none |

Both orchestrators launch the same task scripts — one `bash …` line per
task, duplicated by design (the headers of both state this).

Current task: `post_install/install_grub_theme.sh` — installs the `void`
GRUB theme from `assets/grub_theme/` into `/boot/grub/themes/void/`,
sets `GRUB_THEME` in `/etc/default/grub`, and regenerates
`/boot/grub/grub.cfg`.

## Adding a task

1. Create `post_install/<name>.sh`: `set -euo pipefail`, sources **only**
   `post_install/common.sh`. Read context from `ROOT_DIR` /
   `POST_INSTALL_MODE`; run target commands via `pi_run`. **Never**
   mount or unmount.
2. Add one launch line to **both** orchestrators, in the order you want
   it to run:
   - `post_install/index.sh` (after the existing `bash …` lines)
   - `post_install.sh` (after the existing `bash …` lines)

## Installer mode (stage 8)

The example configs set `POST_INSTALLATION_SCRIPT="post_install/index.sh"`.
The stage runs **before** `stage_teardown()`: `${TARGET_DIR}` is still
mounted and LUKS mappers are still open. The index:

1. Enters the chroot once — bind mounts `/dev`, `/dev/pts`, `/sys`,
   `/proc` (plus `efivarfs` on UEFI), the same recipe as
   `_mount_bind_filesystems` in `lib/chroot_tasks.sh`.
2. Exports `ROOT_DIR="${TARGET_DIR}"` and `POST_INSTALL_MODE="installer"`,
   then runs each task script.
3. Releases the bind mounts (all non-fatal). If a task fails before the
   release, the installer's trap (`trap_cleanup` → `_teardown`) unmounts
   the leftover nested mounts.

`index.sh` is the only post-install file that uses installer code
(`lib/logging.sh`) — it is the installer-side orchestrator. It also
refuses `TARGET_DIR=/` (or `./`): a manual run with `/` would unmount
the live system's own mounts at the end.

## Standalone mode (on the installed, booted system)

**When** — the installed system has booted and you want to apply the
post-install tasks to it: install the `void` GRUB theme + regenerate
`grub.cfg` after the fact, or re-run any post-install task.

**Prerequisites**

- root (or `sudo`) on the installed system
- the repo on this machine — `post_install/` + `assets/grub_theme/` at
  minimum (copy it via USB, a mounted ISO, or `scp`). `THEME_SRC` can be
  overridden to point at theme assets elsewhere.

**Commands**

```bash
cd /path/to/voidful   # repo on the installed machine
sudo ./post_install.sh
```

**Expected success output**

```text
[INFO] Post-install (standalone): running on the installed system, ROOT_DIR=/, no chroot, no bind mounts
[INFO] Post-install (standalone): running task scripts
[INFO] GRUB theme: installing 'void' from /path/to/voidful/assets/grub_theme
[INFO] GRUB theme: files copied to /boot/grub/themes/void
[INFO] GRUB theme: GRUB_THEME set in /etc/default/grub
[INFO] GRUB theme: grub.cfg regenerated
[OK]   GRUB theme: active in /boot/grub/grub.cfg
[OK]   Post-install (standalone): all task scripts complete
```

**Effects per task** (current suite)

- `install_grub_theme.sh`: copies the theme into
  `/boot/grub/themes/void/`, sets
  `GRUB_THEME="/boot/grub/themes/void/theme.txt"` in
  `/etc/default/grub`, and regenerates `/boot/grub/grub.cfg` via
  `grub-mkconfig`.

**Idempotency** — the task is safe to re-run (e.g. after a theme asset
update): `cp -rf` overwrites the theme files, the `GRUB_THEME` line is
replaced (not appended), and `grub-mkconfig` regenerates `grub.cfg`
from scratch.

**Exit codes**

- `1` — not root
- `1` — theme assets missing (repo bug)
- a task's non-zero exit code propagates (the runner runs under
  `set -e`, so the first failing task aborts the run with that code)

**Logging** — colored on a TTY, plain append to `/var/log/voidful.log`
(best-effort: a non-writable log file is not an error).

**Safety** — standalone mode performs no mounts/unmounts and no LUKS
interaction: it writes to the already-mounted `/` and runs
`grub-mkconfig` directly. The installer path can never unmount live
mounts: `index.sh` refuses `TARGET_DIR=/` (and `./`).

## See also

- `docs/end_actions.md` — `POST_INSTALLATION_SCRIPT` and `END_ACTION`
- `docs/configuration.md` — configuration reference
- `lib/` — installer modules (only `post_install/index.sh` uses
  installer logging)
