#!/usr/bin/env bash
set -euo pipefail

# Installs the GRUB theme from assets/grub_theme/ into the target system
# and regenerates /boot/grub/grub.cfg so the theme takes effect.
#
# Self-contained task: sources only post_install/common.sh (no
# installer code). Context comes from the orchestrator (post_install/
# index.sh - installer mode, target mounted at ROOT_DIR, chroot
# entered - or post_install.sh - standalone mode, booted system,
# ROOT_DIR=/). This script does NOT mount/unmount anything.

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=post_install/common.sh
source "${SELF_DIR}/common.sh"

ROOT_DIR="${ROOT_DIR:-/}"
THEME_NAME="void"
THEME_SRC="${THEME_SRC:-${SELF_DIR}/../assets/grub_theme}"
DEST="${ROOT_DIR}/boot/grub/themes/${THEME_NAME}"
GRUB_DEFAULT="${ROOT_DIR}/etc/default/grub"
GRUB_CFG="${ROOT_DIR}/boot/grub/grub.cfg"

# Missing assets are a real error (repo bug), missing GRUB is expected
# when BOOTLOADER=none — skip cleanly.
if [[ ! -d "${THEME_SRC}" ]]; then
    log_error "GRUB theme assets not found: ${THEME_SRC}"
    exit 1
fi
if [[ ! -d "${ROOT_DIR}/boot/grub" ]]; then
    log_warn "GRUB theme: no GRUB at ${ROOT_DIR}/boot/grub — skipping"
    exit 0
fi

log_info "GRUB theme: installing '${THEME_NAME}' from ${THEME_SRC}"

# 1. Copy theme files (mkdir -p + cp: idempotent, overwrites on reinstall)
mkdir -p "${DEST}"
cp -rf "${THEME_SRC}/." "${DEST}/"
log_info "GRUB theme: files copied to ${DEST}"

# 2. Enable the theme in /etc/default/grub: replace an existing
#    commented/uncommented GRUB_THEME line, otherwise append one.
if grep -qE '^[#]?GRUB_THEME=' "${GRUB_DEFAULT}"; then
    sed -i "s|^#*GRUB_THEME=.*|GRUB_THEME=\"/boot/grub/themes/${THEME_NAME}/theme.txt\"|" "${GRUB_DEFAULT}"
else
    echo "GRUB_THEME=\"/boot/grub/themes/${THEME_NAME}/theme.txt\"" >> "${GRUB_DEFAULT}"
fi
log_info "GRUB theme: GRUB_THEME set in ${GRUB_DEFAULT}"

# 3. Regenerate grub.cfg via pi_run (chroot in installer mode, direct in standalone), warning-tolerant as _install_grub().
grub_out=""
if grub_out=$(pi_run grub-mkconfig -o /boot/grub/grub.cfg 2>&1); then
    log_info "GRUB theme: grub.cfg regenerated"
else
    log_warn "grub-mkconfig reported warnings (tolerated): ${grub_out: -1}"
fi
if [[ ! -s "${GRUB_CFG}" ]]; then
    log_warn "GRUB theme: grub.cfg missing after grub-mkconfig"
fi

# 4. Verify the theme is active in the generated grub.cfg (non-fatal warn,
#    matching the module's non-fatal bootloader convention).
# grub-mkconfig emits "set theme=($root)/boot/grub/themes/<name>/theme.txt",
# so match on the theme path (present regardless of the $root prefix).
if grep -q "themes/${THEME_NAME}/theme\.txt" "${GRUB_CFG}" 2>/dev/null; then
    log_success "GRUB theme: active in ${GRUB_CFG}"
else
    log_warn "GRUB theme: no theme line in ${GRUB_CFG} — theme may not apply at boot"
fi
