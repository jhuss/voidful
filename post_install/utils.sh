#!/usr/bin/env bash
set -euo pipefail

# Installs a curated set of utility packages (zsh + plugins, fzf, htop,
# archive tools, fd, curl, git, neovim, base-devel) on the target
# system in a single xbps transaction: `xbps-install -Sy <packages>`.
#
# To add a package in the future: append its xbps name to
# UTILS_PACKAGES below.
#
# Self-contained task: sources only post_install/common.sh (no
# installer code). Context comes from the orchestrator (post_install/
# index.sh - installer mode, target mounted at ROOT_DIR, chroot
# entered - or post_install.sh - standalone mode, booted system,
# ROOT_DIR=/). This script does NOT mount/unmount anything.
#
# On-demand task: NOT launched by post_install/index.sh (installer
# mode runs only grub_theme + update_os), and no task runs by default
# in post_install.sh (standalone). Run it explicitly:
#   sudo ./post_install.sh utils
#
# Uses only the standard Void repository, which is already configured
# and keyed in the cloned system (no new repository, no key import -
# the -y flag suppresses the transaction prompt). Needs network: the
# installer is offline-first, so in installer mode the install normally
# cannot run. The task is non-fatal in both modes: a failed step (no
# network, package not in the index) logs a warning with the last
# output line and exits 0 so the run completes.

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=post_install/common.sh
source "${SELF_DIR}/common.sh"

# UTILS_PACKAGES - the xbps package names to install, in one
# transaction (xbps resolves shared dependencies at once). To add a
# package: append its name.
UTILS_PACKAGES=(
    zsh
    zsh-autosuggestions
    zsh-completions
    zsh-syntax-highlighting
    fzf
    htop
    unzip
    zip
    xz
    7zip
    fd
    curl
    git
    base-devel
    neovim
)

# _pi_utils_run() - run the install through pi_run (chroot in installer
# mode, direct in standalone), streaming the combined output live so the
# run is visible (nothing is hidden) and keeping a copy in the global
# _UTILS_TMP so the failure handler can quote the last line. Returns the
# command's status (pipefail is active).
_UTILS_TMP=""
_pi_utils_run() {
    _UTILS_TMP="$(mktemp)"
    pi_run "$@" 2>&1 | tee "${_UTILS_TMP}"
}

# _pi_utils_fail() - warn (non-fatal) with the last output line of the
# failing command, then exit 0 so the run completes. $1 = the label.
_pi_utils_fail() {
    local utils_reason
    utils_reason="$(tail -n 1 "${_UTILS_TMP}" 2>/dev/null)"
    rm -f "${_UTILS_TMP}"
    log_warn "Utils: $1 failed (non-fatal, system left as-is)${utils_reason:+ — ${utils_reason}}"
    exit 0
}

log_info "Utils: installing ${#UTILS_PACKAGES[@]} packages (xbps-install -Sy ${UTILS_PACKAGES[*]})"
if ! _pi_utils_run xbps-install -Sy "${UTILS_PACKAGES[@]}"; then
    _pi_utils_fail "xbps-install -Sy"
fi
rm -f "${_UTILS_TMP}"

log_success "Utils: complete"
exit 0
