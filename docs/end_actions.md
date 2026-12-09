# End-Action Hooks

After installation completes, support configurable post-install behavior via the `END_ACTION` variable:

- `none` (default): do nothing — the system is left running with no action (the installer simply exits `0`)
- `shutdown`: run `poweroff` (unmount + sync already done by Teardown step)
- `reboot`: run `reboot` (unmount + sync already done by Teardown step)

`END_ACTION` is power actions only. Post-install work that needs the installed
system (e.g. copying a GRUB theme into `/boot/grub/themes/`) belongs in the
optional `POST_INSTALLATION_SCRIPT` (below), not in `END_ACTION`.

## POST_INSTALLATION_SCRIPT

An **optional** variable: path to a bash script executed by `stage_post_install()`
in a **subprocess** (`bash <path>` — it cannot touch installer state and cannot
call installer functions). The stage runs **before** `stage_teardown()`:
`${TARGET_DIR}` is still mounted, LUKS mappers are still open, and the chroot
bind mounts are already unmounted (last step of `configure_chroot()`). A script
that needs the installed system writes directly to `${TARGET_DIR}` or re-enters
the chroot itself.

- Unset: the stage is skipped.
- Missing file: hard error (`exit 1`).
- A non-zero exit from the script propagates under `set -e`.
- Relative paths resolve against the installer's CWD (the repo dir, where the
  harness cd's before running).

```bash
POST_INSTALLATION_SCRIPT="/path/to/post-install.sh"
END_ACTION="shutdown"   # power action still applies afterwards
```

The repo includes `post_install/index.sh` (an index that runs
`post_install/grub_theme.sh` + `post_install/update_os.sh` — the
`update_os` step is non-fatal: the offline clone normally has no
updated repository index) and `assets/grub_theme/`; the example
configs point `POST_INSTALLATION_SCRIPT` at the index, so the `void`
GRUB theme is installed by default. See `docs/post_install.md` for the
task suite.
The standalone runner for the same task suite on the installed system is
`./post_install.sh` (docs/post_install.md).

### Migration from the removed `script`/`func` modes

| Old | New |
|-----|-----|
| `END_ACTION="script"` + `END_ACTION_SCRIPT=/path/to/post-install.sh` | `POST_INSTALLATION_SCRIPT=/path/to/post-install.sh` (plus a power `END_ACTION`: `shutdown`, `reboot`, or `none`) |
| `END_ACTION="func"` + `END_ACTION_FUNC=my_post_install` | Move the function body into a script file; `POST_INSTALLATION_SCRIPT=/path/to/script.sh` (`func` mode no longer exists) |

Old `script`/`func` values of `END_ACTION` now fail with `log_error` and exit
code `9` (unknown value). The `END_ACTION_SCRIPT` and `END_ACTION_FUNC`
environment variables are no longer read.

## Implementation Pattern

The `stage_end_action()` function executes the configured post-install action based on `END_ACTION`. Unmounting and syncing are handled by the Teardown step (step 8 in the pipeline) before `stage_end_action()` is called. The `stage_post_install()` stage runs between `stage_chroot()` and `stage_teardown()` and is skipped when `POST_INSTALLATION_SCRIPT` is unset.

### Safety Notes

- `stage_end_action()` is called after the Teardown step completes (unmount + sync already done)
- `stage_post_install()` runs **before** the Teardown step, while the target is still mounted and LUKS mappers are open
- All modes only execute the configured action (shutdown, reboot, or none)
- `POST_INSTALLATION_SCRIPT` is validated (file exists) before execution; a missing file is a hard error
- Invalid `END_ACTION` values result in a `log_error` and exit code `9`

### Double Unmount Handling

The signal handler (`trap_cleanup`) delegates to `_teardown()` on interruption; the Teardown step (step 8, `stage_teardown()`) runs the same `_teardown()` on normal completion (`MOUNTS_UNMOUNTED` guard). The `|| true` guards ensure that if cleanup has already run, the second pass fails silently. `stage_end_action()` does **NOT** unmount — it only executes the configured action. See `docs/signal_handling.md` for more details.
