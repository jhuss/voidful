#!/usr/bin/env bash
set -euo pipefail

# post_install/suspend_hibernate.sh - enables suspend (S3) and
# hibernate-to-swap (S4) on the target system.
#
# Self-contained task: sources only post_install/common.sh (no
# installer code). Context comes from the orchestrator (post_install/
# index.sh - installer mode, target mounted at ROOT_DIR, chroot
# entered - or post_install.sh - standalone mode, booted system,
# ROOT_DIR=/). This script does NOT mount/unmount anything.
#
# On-demand task: NOT launched by post_install/index.sh, and no task
# runs by default in post_install.sh (standalone). Run it explicitly:
#   sudo ./post_install.sh suspend_hibernate
#
# Required packages, checked first: runit-void (zzz - hard dependency),
# grub (grub-mkconfig - soft: warn + skip the resume= step when absent,
# e.g. BOOTLOADER=none installs where the grub package is removed).
# findmnt / blockdev / getconf are util-linux / coreutils, always
# present in the cloned rootfs. filefrag (e2fsprogs) is present too;
# btrfs inspect-internal map-swapfile (btrfs-progs, since 6.1) is only
# needed for swap files on btrfs - when the btrfs package is absent the
# offset comes out uncomputable and a warning is emitted instead.
#
# Effects (idempotent - safe to re-run):
#   1. Verifies the required packages (zzz hard, grub-mkconfig soft).
#   2. Reports S3/S4 kernel support from /sys/power/state
#      (informational warnings only - S4 works in QEMU too: verified on
#      a q35 + OVMF VM).
#   3. Computes the hibernate-resume kernel parameter from the target
#      /etc/fstab (swap partition -> resume=UUID=<uuid>; swap file ->
#      resume=<device> resume-offset=<pages>; LUKS-encrypted swap
#      partitions skipped with a warning) and idempotently appends it
#      to GRUB_CMDLINE_LINUX_DEFAULT in /etc/default/grub, then
#      regenerates grub.cfg.
#   4. Creates one-shot runit services /etc/sv/suspend and
#      /etc/sv/hibernate (run + down file) and enables them in
#      /etc/runit/runsvdir/default/ so `sv once suspend` /
#      `sv once hibernate` work. The `down` file keeps the services
#      stopped at boot (no auto-suspend) and prevents restart after
#      exit.
#
# Invocation on the booted system:
#   zzz -z  /  ZZZ -Z                        (direct)
#   sv once suspend  /  sv once hibernate   (runit)
#
# Exit codes: 0 = success (environmental gaps are warnings); 1 = zzz
# missing (real environment error).

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=post_install/common.sh
source "${SELF_DIR}/common.sh"

ROOT_DIR="${ROOT_DIR:-/}"
GRUB_DEFAULT="${ROOT_DIR}/etc/default/grub"
GRUB_DIR="${ROOT_DIR}/boot/grub"
GRUB_CFG="${GRUB_DIR}/grub.cfg"

log_info "Suspend/hibernate: enabling S3 + hibernate-to-swap on ${ROOT_DIR}"

# 1. Package pre-flight (done first). zzz (runit-void) is a hard
# dependency: without it, nothing works.
if ! pi_run test -x /usr/sbin/zzz; then
    log_error "Suspend/hibernate: /usr/sbin/zzz not found (runit-void missing) - cannot continue"
    exit 1
fi
log_info "Suspend/hibernate: /usr/sbin/zzz present"
# grub (grub-mkconfig) is a soft dependency: a BOOTLOADER=none install
# removes the grub package, so a missing tool only skips the resume=
# step (the GRUB_DIR check in step 4 covers the same case from the
# other side - keep both).
if pi_run command -v grub-mkconfig >/dev/null 2>&1; then
    GRUB_OK=1
else
    GRUB_OK=0
    log_warn "Suspend/hibernate: grub-mkconfig not found (grub package absent, e.g. BOOTLOADER=none) - the resume= step will be skipped"
fi

# 2. Capability report (informational only; the configuration is written
# either way). /sys/power/state is read directly (not via pi_run): in
# installer mode the script itself runs on the live system, whose /sys
# reflects the actual hardware.
if grep -q mem /sys/power/state 2>/dev/null; then
    log_info "Suspend/hibernate: S3 (mem) supported by the kernel"
else
    log_warn "Suspend/hibernate: S3 (mem) not in /sys/power/state - suspend may not work on this hardware"
fi
if grep -q disk /sys/power/state 2>/dev/null; then
    log_info "Suspend/hibernate: S4 (disk) supported by the kernel"
else
    log_warn "Suspend/hibernate: S4 (disk) not in /sys/power/state - hibernation will not work on this platform (S4 has been verified to work in QEMU: q35 + OVMF)"
fi

# 3. Compute the resume= parameter from the target fstab.
RESUME_PARAMS=""
if [[ ! -f "${ROOT_DIR}/etc/fstab" ]]; then
    log_warn "Suspend/hibernate: no ${ROOT_DIR}/etc/fstab - no resume= parameter"
else
    # Swap line in fstab: <name> none swap [sw] 0 0 (installer emits
    # UUID=<uuid> for partitions, /swapfile for files - _generate_fstab()).
    swap_field1=$(awk '$2 == "none" && $3 == "swap" { print $1; exit }' "${ROOT_DIR}/etc/fstab" 2>/dev/null || true)
    if [[ -z "${swap_field1}" ]]; then
        log_warn "Suspend/hibernate: no swap entry in ${ROOT_DIR}/etc/fstab - no resume= parameter, hibernation will not work"
    else
        case "${swap_field1}" in
            UUID=*)
                # Installer's swap partition (plain, unencrypted - LUKS
                # example configs use a swap file instead).
                RESUME_PARAMS="resume=${swap_field1}"
                log_info "Suspend/hibernate: swap partition ${swap_field1} -> ${RESUME_PARAMS}"
                ;;
            /dev/mapper/*)
                log_warn "Suspend/hibernate: LUKS-encrypted swap partition (${swap_field1}) - resume= skipped (it would need the swap device's keyfile in the initramfs; see docs/limitations.md)"
                ;;
            /dev/*)
                RESUME_PARAMS="resume=${swap_field1}"
                log_info "Suspend/hibernate: swap device ${swap_field1} -> ${RESUME_PARAMS}"
                ;;
            /*)
                # Swap file (installer's SWAP_TYPE="file", path /swapfile).
                # On a LUKS root it lives on the encrypted root, whose
                # LUKS mapper is unlocked by the initramfs at boot, so
                # the kernel's deferred-resume mechanism finds the
                # device and resume works.
                if [[ "${POST_INSTALL_MODE:-standalone}" == "installer" ]]; then
                    swap_file_abs="${ROOT_DIR}${swap_field1}"
                else
                    swap_file_abs="${swap_field1}"
                fi
                if [[ ! -f "${swap_file_abs}" ]]; then
                    log_warn "Suspend/hibernate: swap file ${swap_file_abs} does not exist - no resume= parameter"
                else
                    # Filesystem backing the file: df resolves the path
                    # to its mount (string prefix match - robust where
                    # findmnt's stat-based path lookup fails, e.g.
                    # layered mount namespaces), findmnt then reads the
                    # mount's SOURCE (which carries a [subvolume]
                    # suffix on btrfs that the kernel's resume= does
                    # not accept - strip it) and FSTYPE. /proc/mounts
                    # is the fallback when findmnt's view of the
                    # mountpoint disagrees with df's.
                    fs_mountpoint=$(df --output=target "${swap_file_abs}" 2>/dev/null | awk 'NF && $0 != "Mounted on" { print; exit }' || true)
                    fs_device=$(findmnt -n -o SOURCE "${fs_mountpoint}" 2>/dev/null | sed 's/\[.*$//' | awk 'NF { print; exit }' || true)
                    fs_type=$(findmnt -n -o FSTYPE "${fs_mountpoint}" 2>/dev/null | awk 'NF { print; exit }' || true)
                    if [[ -z "${fs_device}" || -z "${fs_type}" ]]; then
                        mount_line=$(awk -v t="${fs_mountpoint}" '$2 == t { print $1 " " $3; exit }' /proc/mounts 2>/dev/null || true)
                        fs_device="${fs_device:-${mount_line%% *}}"
                        fs_type="${fs_type:-${mount_line#* }}"
                    fi
                    if [[ -z "${fs_device}" ]]; then
                        log_warn "Suspend/hibernate: cannot determine the filesystem backing ${swap_file_abs} - no resume= parameter"
                    else
                        RESUME_PARAMS="resume=${fs_device}"
                        # resume-offset = where the swap file's header
                        # starts, in PAGE_SIZE units, counted from the
                        # start of the device (kernel docs,
                        # swsusp-and-swap-files: the kernel skips the
                        # header itself - no offset adjustment). Run
                        # directly (not via pi_run): in installer mode
                        # the target fs is mounted at ROOT_DIR with its
                        # LUKS mappers open; in standalone mode the
                        # booted system IS the target.
                        # btrfs: filefrag/FIEMAP report a logical
                        # (chunk-tree) address there, not a device
                        # offset - only btrfs-progs' map-swapfile
                        # translates it (and validates NOCOW /
                        # non-compression); its 'Resume offset:' line
                        # has been the default output since 6.1.
                        # Other filesystems: filefrag's fiemap value is
                        # a real device offset; -b scales it from the
                        # default 1024-byte unit to the kernel page.
                        page_size=$(getconf PAGESIZE)
                        swap_offset=""
                        case "${fs_type}" in
                            btrfs)
                                swap_offset=$(btrfs inspect-internal map-swapfile "${swap_file_abs}" 2>/dev/null | awk '$1 == "Resume" && $2 == "offset:" { print $3 }' || true)
                                ;;
                            *)
                                swap_offset=$(filefrag -b"${page_size}" -v "${swap_file_abs}" 2>/dev/null \
                                    | awk '$1 == "0:" || $1 == "0" { for (i = 4; i <= NF; i++) { v = $i; sub(/\..*$/, "", v); if (v ~ /^[0-9]+$/) { print v; exit } } }' || true)
                                ;;
                        esac
                        # Sanity: the offset must sit inside the device.
                        if [[ "${swap_offset}" =~ ^[0-9]+$ ]]; then
                            dev_size=$(blockdev --getsize64 "${fs_device}" 2>/dev/null || true)
                            if [[ "${dev_size}" =~ ^[0-9]+$ ]] && (( swap_offset >= dev_size / page_size )); then
                                log_warn "Suspend/hibernate: resume-offset ${swap_offset} is beyond the end of ${fs_device} - treated as uncomputable"
                                swap_offset=""
                            fi
                        fi
                        if [[ "${swap_offset}" =~ ^[0-9]+$ ]]; then
                            RESUME_PARAMS="${RESUME_PARAMS} resume-offset=${swap_offset}"
                        else
                            log_warn "Suspend/hibernate: cannot compute the resume-offset for ${swap_file_abs} (${fs_type}) - resume= written without resume-offset (hibernation resume will fail)"
                        fi
                        log_info "Suspend/hibernate: swap file ${swap_file_abs} on ${fs_device} (${fs_type}) -> ${RESUME_PARAMS}"
                    fi
                fi
                ;;
            *)
                log_warn "Suspend/hibernate: unrecognized swap entry (${swap_field1}) - no resume= parameter"
                ;;
        esac
    fi
fi

# 4. Apply the resume= parameter to GRUB_CMDLINE_LINUX_DEFAULT
# (idempotent: strip any previous resume= / resume-offset tokens, append
# the new set) and regenerate grub.cfg.
if [[ -z "${RESUME_PARAMS}" ]]; then
    log_warn "Suspend/hibernate: no resume= parameter available - skipping the GRUB edit (suspend is still configured)"
elif [[ "${GRUB_OK}" -ne 1 || ! -d "${GRUB_DIR}" ]]; then
    log_warn "Suspend/hibernate: GRUB unavailable (grub-mkconfig missing or no ${GRUB_DIR}) - resume= not applied; suspend is still configured"
else
    if grep -q "^GRUB_CMDLINE_LINUX_DEFAULT=" "${GRUB_DEFAULT}"; then
        existing=$(grep "^GRUB_CMDLINE_LINUX_DEFAULT=" "${GRUB_DEFAULT}" | head -n1 | sed -e 's/^GRUB_CMDLINE_LINUX_DEFAULT="//' -e 's/"$//')
        tokens=()
        read -ra tokens <<< "${existing}"
        new_value=""
        for token in "${tokens[@]}"; do
            case "${token}" in
                resume=*|resume-offset*) ;;
                *) new_value+="${new_value:+ }${token}" ;;
            esac
        done
        new_value="${new_value:+${new_value} }${RESUME_PARAMS}"
        sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"${new_value}\"|" "${GRUB_DEFAULT}"
        log_info "Suspend/hibernate: GRUB_CMDLINE_LINUX_DEFAULT=\"${new_value}\""
    else
        echo "GRUB_CMDLINE_LINUX_DEFAULT=\"${RESUME_PARAMS}\"" >> "${GRUB_DEFAULT}"
        log_info "Suspend/hibernate: appended GRUB_CMDLINE_LINUX_DEFAULT=\"${RESUME_PARAMS}\""
    fi
    # Regenerate grub.cfg via pi_run (chroot in installer mode, direct in
    # standalone), warning-tolerant as _install_grub().
    if grub_out=$(pi_run grub-mkconfig -o /boot/grub/grub.cfg 2>&1); then
        log_info "Suspend/hibernate: grub.cfg regenerated"
    else
        log_warn "Suspend/hibernate: grub-mkconfig reported warnings (tolerated): ${grub_out: -1}"
    fi
    if grep -q "resume=" "${GRUB_CFG}" 2>/dev/null; then
        log_success "Suspend/hibernate: resume= present in ${GRUB_CFG}"
    else
        log_warn "Suspend/hibernate: resume= not found in ${GRUB_CFG} after grub-mkconfig"
    fi
fi

# 5. One-shot runit services. /etc/sv/<name>/run + a `down` file: runsv
# starts a service at boot only when no `down` file exists, so with the
# file the service stays stopped until explicitly invoked and is never
# restarted after exit; `sv once <name>` runs the run script exactly
# once. Enabled by symlinking into /etc/runit/runsvdir/default (the
# directory the boot-time runsvdir watches via the current -> default
# symlink). Absolute link targets, matching the void-runit package's own
# /var/service symlinks.
for spec in "suspend:-z" "hibernate:-Z"; do
    svc="${spec%%:*}"
    flag="${spec#*:}"
    svc_dir="${ROOT_DIR}/etc/sv/${svc}"
    mkdir -p "${svc_dir}"
    printf '#!/bin/sh\nexec /usr/sbin/zzz %s\n' "${flag}" > "${svc_dir}/run"
    chmod +x "${svc_dir}/run"
    touch "${svc_dir}/down"
    if [[ -d "${ROOT_DIR}/etc/runit/runsvdir/default" ]]; then
        ln -sfn "/etc/sv/${svc}" "${ROOT_DIR}/etc/runit/runsvdir/default/${svc}"
        if [[ -L "${ROOT_DIR}/etc/runit/runsvdir/default/${svc}" ]]; then
            log_info "Suspend/hibernate: ${svc} enabled in runsvdir"
        else
            log_warn "Suspend/hibernate: enablement symlink for ${svc} missing after creation - 'sv once ${svc}' will not work"
        fi
    else
        log_warn "Suspend/hibernate: ${ROOT_DIR}/etc/runit/runsvdir/default missing - /etc/sv/${svc} created but not enabled in the runsvdir"
    fi
done
log_success "Suspend/hibernate: runit services /etc/sv/suspend (zzz -z) and /etc/sv/hibernate (zzz -Z) installed"
log_success "Suspend/hibernate: done - invoke with 'zzz -z' / 'zzz -Z' (or 'sv once suspend' / 'sv once hibernate'); the services stay stopped at boot (down files)"
