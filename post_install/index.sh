#!/usr/bin/env bash
set -euo pipefail

# Post-install task index — the installer-context orchestrator.
# Executed by the installer's stage 7 (POST_INSTALLATION_SCRIPT) while
# the target is still mounted and the LUKS mappers are open.
#
# The task scripts are self-contained (they source only
# post_install/common.sh, no installer code). The index passes context
# via exported variables: ROOT_DIR (the mounted TARGET_DIR) and
# POST_INSTALL_MODE="installer". The standalone counterpart is
# ./post_install.sh (POST_INSTALL_MODE="standalone", ROOT_DIR=/).
#
# The index owns the chroot lifecycle: it enters the chroot once (same
# recipe as _mount_bind_filesystems / _unmount_bind_filesystems in
# lib/chroot_tasks.sh), runs the task scripts, and releases the bind
# mounts at the end. Task scripts must NOT mount/unmount themselves —
# the chroot is already entered. If a task fails before the release,
# the installer's trap (trap_cleanup -> _teardown) unmounts the leftover
# nested mounts, so nothing is left attached.
#
# To add a new post-install script: create post_install/<name>.sh and
# add one line below, in the order you want it to run. post_install.sh
# (standalone) needs no change — it discovers post_install/*.sh
# automatically.

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALLER_DIR="$(dirname "${SELF_DIR}")"

# shellcheck source=lib/logging.sh
source "${INSTALLER_DIR}/lib/logging.sh"

TARGET_DIR="${TARGET_DIR:-/mnt}"

# Safety: the index unmounts ${TARGET_DIR}/* at the end. Refusing
# TARGET_DIR=/ prevents a manual run from unmounting the live system's
# own mounts. On the installed system, use ./post_install.sh instead.
if [[ "${TARGET_DIR}" == "/" || "${TARGET_DIR}" == "./" ]]; then
    log_error "Refusing post-install with TARGET_DIR=${TARGET_DIR}: would unmount live-system mounts. On the installed system, use ./post_install.sh"
    exit 1
fi

# Enter the chroot — same recipe as _mount_bind_filesystems
# (lib/chroot_tasks.sh). No mkdir -p: the target is a full system clone,
# so /proc, /sys, /dev and /dev/pts already exist.
log_info "Post-install: entering chroot at ${TARGET_DIR}"
_mount_failed=0
for _pair in "/dev:dev" "/dev/pts:dev/pts" "/sys:sys" "/proc:proc"; do
    _src="${_pair%%:*}"; _dst="${_pair##*:}"
    if ! mount --bind "${_src}" "${TARGET_DIR}/${_dst}"; then
        log_error "Failed to bind-mount ${_src} -> ${TARGET_DIR}/${_dst}"
        _mount_failed=1
    fi
done
mount -t efivarfs efivarfs "${TARGET_DIR}/sys/firmware/efi/efivars" 2>/dev/null || true
if [[ ${_mount_failed} -ne 0 ]]; then
    log_error "One or more post-install bind mounts failed; aborting"
    exit 1
fi

# Context for the self-contained task scripts (post_install/common.sh)
export ROOT_DIR="${TARGET_DIR}"
export POST_INSTALL_MODE="installer"

log_info "Post-install: running task scripts"

bash "${SELF_DIR}/grub_theme.sh"
bash "${SELF_DIR}/update_os.sh"

# bash "${SELF_DIR}/<next-task>.sh"

# Release the chroot — same order as _unmount_bind_filesystems, all
# non-fatal.
log_info "Post-install: releasing chroot"
umount "${TARGET_DIR}/sys/firmware/efi/efivars" 2>/dev/null || true
umount "${TARGET_DIR}/sys" 2>/dev/null || true
umount "${TARGET_DIR}/dev/pts" 2>/dev/null || true
umount "${TARGET_DIR}/dev" 2>/dev/null || true
umount "${TARGET_DIR}/proc" 2>/dev/null || true

log_success "Post-install: all task scripts complete"
