#!/usr/bin/env bash
set -euo pipefail

# Updates the OS via xbps (xbps-install): refreshes the repository index
# (the ISO's repodata is stale), updates the xbps tool itself, then updates
# all installed packages, reconfiguring them as xbps does by default.
#
# Three ordered steps (a single `xbps-install -Suy` does not work on the
# first pass - the xbps tool must be updated before the rest of the system):
#   1. xbps-install -Sy       refresh the repository index
#   2. xbps-install -u xbps   update the xbps tool itself
#   3. xbps-install -u        update all installed packages (the OS)
#
# Each step's output is streamed live to the caller (nothing is
# hidden): the combined stdout+stderr of every xbps-install command
# passes through `tee` straight to the terminal, so the run shows
# exactly what it is doing as it happens.
#
# Self-contained task: sources only post_install/common.sh (no
# installer code). Context comes from the orchestrator (post_install/
# index.sh - installer mode, target mounted at ROOT_DIR, chroot
# entered - or post_install.sh - standalone mode, booted system,
# ROOT_DIR=/). This script does NOT mount/unmount anything.
#
# The installer is offline-first: the live ISO has no network by
# default, so in installer mode the update normally cannot run. The
# task is non-fatal in both modes: a failed step (no network, repo
# unreachable) logs a warning with the last output line and exits 0 so
# the run completes. The later steps are skipped because they would
# fail without a good index / an updated xbps tool.

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=post_install/common.sh
source "${SELF_DIR}/common.sh"

# _pi_update_run() - run one update step through pi_run (chroot in
# installer mode, direct in standalone), streaming the combined output
# live so the run is visible (nothing is hidden) and keeping a copy in
# the global _UPDATE_TMP so the failure handler can quote the last
# line. Returns the command's status (pipefail is active).
_UPDATE_TMP=""
_pi_update_run() {
    _UPDATE_TMP="$(mktemp)"
    pi_run "$@" 2>&1 | tee "${_UPDATE_TMP}"
}

# _pi_update_fail() - warn (non-fatal) with the last output line of the
# failing step, then stop the run: the later steps depend on this one,
# so they would only fail again. $1 = the step label.
_pi_update_fail() {
    local update_reason
    update_reason="$(tail -n 1 "${_UPDATE_TMP}" 2>/dev/null)"
    rm -f "${_UPDATE_TMP}"
    log_warn "OS update: $1 failed (non-fatal, system left as-is)${update_reason:+ — ${update_reason}}"
    exit 0
}

log_info "OS update: step 1/3 - refresh repository index (xbps-install -Sy)"
if ! _pi_update_run xbps-install -Sy; then
    _pi_update_fail "xbps-install -Sy"
fi
rm -f "${_UPDATE_TMP}"

log_info "OS update: step 2/3 - update the xbps tool (xbps-install -uy xbps)"
if ! _pi_update_run xbps-install -uy xbps; then
    _pi_update_fail "xbps-install -uy xbps"
fi
rm -f "${_UPDATE_TMP}"

log_info "OS update: step 3/3 - update all installed packages (xbps-install -uy)"
if ! _pi_update_run xbps-install -uy; then
    _pi_update_fail "xbps-install -uy"
fi
rm -f "${_UPDATE_TMP}"

log_success "OS update: complete"
exit 0
