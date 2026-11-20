#!/usr/bin/env bash
set -euo pipefail

# post_install.sh - standalone post-install runner.
#
# Runs the post_install/ task suite on the INSTALLED system after it has
# booted (no chroot, no bind mounts, target root is /). The installer's
# stage 8 runs the same self-contained task scripts via
# post_install/index.sh with the target mounted at TARGET_DIR.
#
# Usage: sudo ./post_install.sh [--help]
# Requires: root; the repo on this machine (post_install/ +
# assets/grub_theme/; see docs/post_install.md).

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=post_install/common.sh
source "${SELF_DIR}/post_install/common.sh"

print_help() {
    cat <<EOF
post_install.sh - run the voidful post-install tasks on the installed system

Usage: post_install.sh [OPTIONS]

Options:
  --help   Show this help message

Runs each post_install/ task directly on the booted system (ROOT_DIR=/,
no chroot, no bind mounts). Must be run as root.
EOF
}

if [[ "${1:-}" == "--help" ]]; then
    print_help
    exit 0
fi

if [[ "$(id -u)" -ne 0 ]]; then
    log_error "post_install.sh must be run as root"
    exit 1
fi

log_info "Post-install (standalone): running on the installed system, ROOT_DIR=/, no chroot, no bind mounts"
export ROOT_DIR="/"
export POST_INSTALL_MODE="standalone"

log_info "Post-install (standalone): running task scripts"

bash "${SELF_DIR}/post_install/install_grub_theme.sh"

# bash "${SELF_DIR}/post_install/<next-task>.sh"

log_success "Post-install (standalone): all task scripts complete"
