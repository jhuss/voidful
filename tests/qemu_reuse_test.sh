#!/usr/bin/env bash
set -euo pipefail

# qemu_reuse_test.sh — E2E test harness for partition reuse
# (.scratch/reuse-partitions/spec.md): reuses a cached clean-install base
# disk (a full bootable Void install with a marker on /data) and runs one
# case on a throwaway overlay of that base. Only the overlay is discarded;
# the base is kept for reuse.
#
# Design: this harness sources tests/qemu_boot_test.sh (whose main() is
# guarded to run only when that file is executed directly) and reuses the
# shared flow functions verbatim (destroy_vm/create_vm, boot_live_vm,
# guest_sudo, install, verify_boot, console protocol, ssh/scp helpers); it
# overrides only the globals that differ (VM_NAME, DISK_SIZE, ...) and
# adds the base/overlay/marker flow (ensure_base, create_base,
# boot_vm_and_install, assert_marker, run_case).
#
# Prerequisites: the same as tests/qemu_boot_test.sh (libvirt, QEMU/KVM,
# sshpass, ip on the host — IP detection uses a bash /dev/tcp probe plus
# `ip` ARP inspection, so no CAP_NET_RAW/ping is required; run as a user
# with the libvirt system connection). The ISO is a separate cdrom device
# and is never touched by teardown (docs/e2e_boot_test.md safety rules).
#
# What it does:
#   BASE:  build (or reuse the cached) clean-install base — boot the ISO,
#          run the installer with the base config, verify boot, drop a
#          marker on /data, persist the data partition UUID, power off.
#   CASE:  throwaway overlay on the base (backing = the base), boot the
#          ISO, run the installer with the case config (a REUSE case
#          config's --uuid sentinel is replaced with the base's real data
#          UUID), verify boot, assert the marker oracle (absent/present),
#          power off, discard the overlay (the base is kept).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# lib/logging.sh + vmconsole.sh + vm.sh are sourced by the harness below; source
# them explicitly for clarity. The shared harness (tests/qemu_boot_test.sh) is
# guarded: its main() runs only when that file is executed directly, so sourcing
# it contributes its shared flow functions and constants without running its
# main. This harness reuses those functions verbatim (boot verification stays
# identical to the shared harness) and overrides only the globals that differ.
# shellcheck source=../lib/logging.sh
source "${PROJECT_DIR}/lib/logging.sh"
# shellcheck source=vmconsole.sh
source "${SCRIPT_DIR}/vmconsole.sh"
# shellcheck source=vm.sh
source "${SCRIPT_DIR}/vm.sh"
# shellcheck source=qemu_boot_test.sh
source "${SCRIPT_DIR}/qemu_boot_test.sh"

# ---------------------------------------------------------------------------
# Override the sourced harness constants that differ for this harness.
# ---------------------------------------------------------------------------
VM_NAME="voidful-reuse-test"
# shellcheck disable=SC2034
CONSOLE_TRANSCRIPT="/tmp/voidful-console-${VM_NAME}.log"
# shellcheck disable=SC2034
DISK_SIZE="30G"
# The live-ISO user-space boot (runit/eudev/dhcpcd) on this host (other
# domains running, generic osinfo) takes ~5.5 min (measured 310-330s),
# past the 150s default; 90 polls = 450s. The LUKS paths pass larger
# budgets the same way (120 retries).
# shellcheck disable=SC2034
LIVE_BOOT_IP_RETRIES=90
# ISO: set by --iso.
# FIRMWARE, CPU_ARCH, LUKS_PASSPHRASE: retain the shared-harness defaults
#   (uefi / x86_64 / $LUKS_PASSPHRASE) unless the matching flag
#   (--firmware / --cpu-arch / --luks-passphrase) overrides. VERIFY_BOOT
#   stays the shared default (true): --skip-verify-boot is rejected (the
#   marker oracle requires verify_boot's reboot into the installed system).

# ---------------------------------------------------------------------------
# Reuse-harness constants (not part of the shared harness).
# ---------------------------------------------------------------------------
DATA_MOUNT="/data"
MARKER_NAME=".voidful_marker"
MARKER_PATH="${DATA_MOUNT}/${MARKER_NAME}"
REUSE_UUID_SENTINEL="__VOIDFUL_DATA_UUID__"
# Sentinel in the ESP VSN position for REUSE vfat ESPs (ticket 06): replaced at
# run time with the base's ESP volume serial (4-4-hex, stable across overlays;
# a fresh (non-REUSE) ESP gets a new random VSN from mkfs.vfat).
REUSE_ESP_VSN_SENTINEL="__VOIDFUL_ESP_VSN__"
# Cross-disk case (ticket 10): the case config declares the extra disk's
# rows with sentinels (--disk __VOIDFUL_EXTRA_DISK__ and the /home row's
# --uuid __VOIDFUL_EXTRA_UUID__); ensure_base resolves them from the cached
# base's sidecar (prepare_extra_disk captures the extra disk's device name +
# crypto_LUKS container UUID during the base build). CROSS_DISK_CASE is
# derived from the case config in validate_reuse.
EXTRA_DISK_SENTINEL="__VOIDFUL_EXTRA_DISK__"
EXTRA_UUID_SENTINEL="__VOIDFUL_EXTRA_UUID__"
CROSS_DISK_CASE="false"
EXTRA_DISK_FILE=""        # the extra disk image attached as the 2nd disk
EXTRA_IMAGE=""            # cached extra-disk image (keyed by BASE_KEY)
EXTRA_UUID=""             # resolved from the base sidecar (crypto_LUKS UUID)
EXTRA_DISK_DEV=""         # resolved from the base sidecar (e.g. /dev/vdb)
EXTRA_DISK_SIZE="10G"
EXTRA_MARKER_PATH="/home/${MARKER_NAME}"  # the extra row mounts /home
BASE_CONFIG_FILE=""
CASE_CONFIG_FILE=""
BASE_KEY=""
BASE_IMAGE=""
BASE_STATE=""
CASE_OVERLAY=""
CASE_GEN_CONFIG=""
CASE_GEN_CONFIG_SRC=""
DATA_UUID=""
EXPECT_MARKER="absent"
REBUILD_BASE="false"
# Negative-case mode (--expect-fail): the installer is expected to FAIL at the
# mapping validation before any write. NEGATIVE_EXPECT is the error string the
# test-mode output and the guest installer log must contain (grep -F).
EXPECT_FAIL="false"
NEGATIVE_EXPECT="map_partitions_for_reuse"
# LUKS passphrase for the BASE build (ticket 05): independent of the run's
# LUKS_PASSPHRASE so a negative run can reuse a cached base built with the
# real passphrase while the case run supplies a wrong one.
BASE_LUKS_PASSPHRASE="${BASE_LUKS_PASSPHRASE:-}"
# Local keyfile for --luks-keyfile (ticket 05 combined credentials): copied to
# /home/<ssh-user>/luks.key on the live system; LUKS_KEYFILE (remote path) is
# set by the flag, so the install + test-mode run write the keyfile to a second
# slot and to /etc/cryptsetup-keys/ (used by the runtime post-boot mount); the
# keyfile is not in the initramfs, so the first boot still prompts.
LUKS_KEYFILE_LOCAL=""
# --assert-swap-active: assert an active swap device after the case boot
# (ticket 08 swap matrix).
ASSERT_SWAP_ACTIVE="false"
# check_test_mode() results (test mode performs no disk writes; exception: in
# reuse mode REUSE+LUKS containers are opened for inner-fs verification — a
# reversible device-mapper state change, closed before the real run).
CHECK_TEST_MODE_OUTPUT=""
CHECK_TEST_MODE_RC=0

# ---------------------------------------------------------------------------
# Help (emitted via log_info so it goes through the logging module: colored
# on a TTY, appended to the log file)
# ---------------------------------------------------------------------------
print_reuse_help() {
    log_info "$(cat <<EOF
Usage: tests/qemu_reuse_test.sh [OPTIONS]

Reuses a cached clean-install base disk (a full bootable Void install with a
marker on ${DATA_MOUNT}) and runs one case on a throwaway overlay of that base.
Only the overlay is discarded; the base is kept for reuse.

Required:
  --iso FILE               Path to the Void Linux live ISO (boots both base and case)
  --base-config CONF       Clean-install config used to build the base (no --reuse)
  --case-config CONF       Per-case config. REUSE: --reuse "yes" --uuid <uuid> on /data
                          (use the sentinel --uuid "${REUSE_UUID_SENTINEL}" to have the
                          harness inject the base's real data UUID). non-REUSE: no --reuse.
Options:
  --base-key KEY           Name of the cached base (default: <base-config stem>-<firmware>-<cpu-arch>)
  --expect-marker M        Marker oracle expectation: "absent" (default) or "present"
  --expect-fail            Negative case: the installer is expected to FAIL at the
                          mapping validation before any write (REUSE+LUKS
                          containers are opened for inner-fs verification — a
                          reversible device-mapper state, no disk writes).
                          Asserts rc != 0, the disk state (lsblk FSTYPE/UUID)
                          is byte-identical before/after, and the error string
                          is in the guest installer log. Skips verify_boot and
                          the marker oracle.
  --expect-error STR       Error string to assert (with --expect-fail), fixed-string
                          grep (default: "${NEGATIVE_EXPECT}")
  --rebuild-base           Force a clean rebuild of the cached base
  --firmware FW            uefi (default) or bios
  --cpu-arch ARCH          x86_64 (default) or i686
  --luks-passphrase PASS   LUKS passphrase (or set LUKS_PASSPHRASE env var)
  --base-luks-passphrase PASS
                          LUKS passphrase used for the BASE build (default: the
                          run's LUKS_PASSPHRASE). Required for a negative run
                          with a LUKS base (the run's --luks-passphrase is
                          the intentionally-wrong one).
  --luks-keyfile FILE      Local keyfile copied to the live system (ticket 05
                          combined credentials): the case still prompts for the
                          passphrase at boot (the keyfile is not in the
                          initramfs); the keyfile is exercised by the
                          post-boot crypttab mount.
  --reinstall              Pass --reinstall to the case install (ticket 08
                          Reinstall+Reuse composition).
  --assert-swap-active     Assert an active swap device after the case boot
                          (ticket 08 swap matrix).
  -h, --help               Show this help

Self-demo (fresh install, marker must be ABSENT):
  ./tests/qemu_reuse_test.sh --iso /path/to/void-live-x86_64-base.iso \\
    --base-config configs/reuse-base.conf --case-config configs/reuse-fresh.conf \\
    --expect-marker absent
EOF
)"
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
parse_reuse_args() {
    local arg
    while [[ $# -gt 0 ]]; do
        arg="$1"
        # Shared-harness globals (ISO, FIRMWARE, CPU_ARCH, LUKS_PASSPHRASE) are
        # consumed by the sourced harness (qemu_boot_test.sh) and not referenced
        # in this file.
        # shellcheck disable=SC2034
        case "${arg}" in
            --iso)                 ISO="$2"; shift 2 ;;
            --base-config)         BASE_CONFIG_FILE="$2"; shift 2 ;;
            --case-config)         CASE_CONFIG_FILE="$2"; shift 2 ;;
            --base-key)            BASE_KEY="$2"; shift 2 ;;
            --expect-marker)       EXPECT_MARKER="$2"; shift 2 ;;
            --expect-fail)         EXPECT_FAIL="true"; shift ;;
            --expect-error)        NEGATIVE_EXPECT="${2:?--expect-error requires a string}"; shift 2 ;;
            --rebuild-base)        REBUILD_BASE="true"; shift ;;
            --firmware)
                FIRMWARE="${2:?--firmware requires bios or uefi}"
                if [[ "${FIRMWARE}" != "bios" && "${FIRMWARE}" != "uefi" ]]; then
                    log_error "Invalid firmware: ${FIRMWARE} (must be bios or uefi)"
                    exit 1
                fi
                shift 2 ;;
            --cpu-arch)
                CPU_ARCH="${2:?--cpu-arch requires x86_64 or i686}"
                if [[ "${CPU_ARCH}" != "x86_64" && "${CPU_ARCH}" != "i686" ]]; then
                    log_error "Invalid CPU arch: ${CPU_ARCH} (must be x86_64 or i686)"
                    exit 1
                fi
                shift 2 ;;
            --luks-passphrase)     LUKS_PASSPHRASE="$2"; shift 2 ;;
            --base-luks-passphrase)
                BASE_LUKS_PASSPHRASE="${2:?--base-luks-passphrase requires a passphrase}"
                shift 2 ;;
            --luks-keyfile)
                LUKS_KEYFILE_LOCAL="${2:?--luks-keyfile requires a local file}"
                LUKS_KEYFILE="/home/${SSH_USER}/luks.key"
                shift 2 ;;
            --reinstall)
                REINSTALL="true"
                shift ;;
            --assert-swap-active)
                ASSERT_SWAP_ACTIVE="true"
                shift ;;
            --skip-verify-boot)
                log_error "--skip-verify-boot is not supported by this harness: the marker"
                log_error "oracle (the core assertion of a reuse case) requires verify_boot's"
                log_error "reboot into the installed system. Remove the flag and re-run."
                exit 1
                ;;
            --help|-h)
                log_info "Showing help"
                print_reuse_help
                exit 0
                ;;
            *)
                log_error "Unknown argument: ${arg}"
                print_reuse_help
                exit 1 ;;
        esac
    done

    if [[ -z "${ISO}" ]]; then
        log_error "--iso is required"
        exit 1
    fi
    if [[ -z "${BASE_CONFIG_FILE}" ]]; then
        log_error "--base-config is required"
        exit 1
    fi
    if [[ -z "${CASE_CONFIG_FILE}" ]]; then
        log_error "--case-config is required"
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# Validation (reuses the shared harness's validate_prerequisites on the CASE config)
# ---------------------------------------------------------------------------
# config_has_luks <config-file>
# True when the config declares a LUKS partition (a `--luks "yes"` row).
config_has_luks() {
    grep -q -- '--luks "yes"' "$1"
}

validate_reuse() {
    # The shared harness's prerequisite validation (binaries, ISO, config file,
    # OVMF path for UEFI, firmware/cpu clash, display) is reused verbatim by
    # pointing CONFIG_TEMPLATE at the CASE config.
    # shellcheck disable=SC2034
    CONFIG_TEMPLATE="${CASE_CONFIG_FILE}"
    validate_prerequisites

    if [[ ! -f "${BASE_CONFIG_FILE}" ]]; then
        log_error "Base config not found: ${BASE_CONFIG_FILE}"
        exit 1
    fi
    # Cross-disk case (ticket 10): the case config declares the extra disk
    # by sentinel -> resolved from the cached base sidecar.
    if grep -qF -- "${EXTRA_DISK_SENTINEL}" "${CASE_CONFIG_FILE}"; then
        CROSS_DISK_CASE="true"
    fi
    if [[ "${EXPECT_MARKER}" != "absent" && "${EXPECT_MARKER}" != "present" ]]; then
        log_error "Invalid --expect-marker: ${EXPECT_MARKER} (must be 'absent' or 'present')"
        exit 1
    fi
    # LUKS: any config (base or case) using --luks needs credentials — a
    # passphrase and/or a keyfile (the installer's rule). Check both — a LUKS
    # base config without credentials must fail here, not mid base-build.
    local luks_needed="false"
    if config_has_luks "${BASE_CONFIG_FILE}"; then luks_needed="true"; fi
    if config_has_luks "${CASE_CONFIG_FILE}"; then luks_needed="true"; fi
    if [[ "${luks_needed}" == "true" && -z "${LUKS_PASSPHRASE}" && -z "${LUKS_KEYFILE:-}" ]]; then
        log_error "A config declares a LUKS partition but no LUKS credentials were provided (set LUKS_PASSPHRASE and/or LUKS_KEYFILE)"
        exit 1
    fi
    if [[ -n "${LUKS_KEYFILE_LOCAL}" && ! -f "${LUKS_KEYFILE_LOCAL}" ]]; then
        log_error "--luks-keyfile file not found: ${LUKS_KEYFILE_LOCAL}"
        exit 1
    fi
    # A negative run reuses a cached LUKS base: the base was built with the
    # real passphrase, which must be known via --base-luks-passphrase (the
    # run's --luks-passphrase is intentionally the wrong one).
    if [[ "${EXPECT_FAIL}" == "true" ]] \
        && config_has_luks "${BASE_CONFIG_FILE}" \
        && [[ -z "${BASE_LUKS_PASSPHRASE}" ]]; then
        log_error "--expect-fail with a LUKS base requires --base-luks-passphrase <real pass> (the run's --luks-passphrase is the intentionally-wrong one)"
        exit 1
    fi
    log_success "Prerequisites validated (case: ${CASE_CONFIG_FILE}, base: ${BASE_CONFIG_FILE})"
}

# ---------------------------------------------------------------------------
# Discover the data partition's ext4 UUID on the installed system and persist it
# to the base sidecar (stable across overlays: the backing file is unchanged).
# ---------------------------------------------------------------------------
capture_data_uuid() {
    local dev backing
    dev=$(ssh_run "${BOOT_PASS}" "${BOOT_USER}@${VM_GUEST_IP}" \
        "findmnt -no SOURCE ${DATA_MOUNT}")
    if [[ -z "${dev}" ]]; then
        log_error "Could not find the device backing ${DATA_MOUNT}"
        return 1
    fi
    # btrfs subvolume mount (ticket 07): findmnt reports the source as
    # /dev/xyz[/subvol] (e.g. /dev/vda2[/@]) — all subvolumes share the
    # filesystem UUID (what the case mapping compares); strip the subvolume
    # suffix so blkid receives a plain block device.
    dev="${dev%%"["*}"
    # LUKS base (ticket 05): findmnt returns the mapper (e.g. /dev/mapper/luks-data)
    # — the mapping compares the CONTAINER's UUID (not the inner fs's), so
    # resolve the backing partition.
    if [[ "${dev}" == /dev/mapper/* ]]; then
        # cryptsetup status's 'device:' line is the backing block device.
        # (lsblk -o PKNAME cannot resolve this: a dm device's own row has an
        # empty PKNAME — it only lists partitions *inside* the mapper.)
        backing=$(guest_sudo "cryptsetup status ${dev} 2>/dev/null | awk '/device:/{print \$2; exit}'")
        if [[ -z "${backing}" ]]; then
            log_error "Could not resolve the backing partition of ${dev}"
            return 1
        fi
        dev="${backing}"
    fi
    DATA_UUID=$(guest_sudo "blkid -o value -s UUID ${dev}")
    if [[ -z "${DATA_UUID}" ]]; then
        log_error "Could not read the UUID of ${dev}"
        return 1
    fi
    printf 'data_uuid=%s\n' "${DATA_UUID}" > "${BASE_STATE}"
    log_success "Captured data UUID: ${DATA_UUID} (device: ${dev})"
}

# ---------------------------------------------------------------------------
# Boot the live ISO with DISK_FILE as the target and prepare the generated
# config + repo files on the VM. The caller runs the install:
# boot_vm_and_install() adds the usual post-install steps; case runs run
# their own flow (test-mode check first; negative runs tolerate installer
# failure). Leaves the VM up in the live-ISO session.
# ---------------------------------------------------------------------------
boot_vm_prepared() {
    local label="${1}"
    local install_config="${2}"
    local gen_config="${3}"

    # Clean any leftover test VM domain (never --remove-*; the ISO is a separate
    # cdrom device and is never touched by destroy_vm). Do NOT call setup_disk
    # itself: it would rm -f DISK_FILE and delete the cached base on a reuse
    # run.
    destroy_vm
    cleanup_nvram

    # Boot the live ISO with DISK_FILE as the target disk.
    boot_live_vm "${label}" || return 1

    generate_config "${install_config}" "${VM_DISK_PATH}" "${VM_BOOT_MODE}" "${gen_config}"
    copy_files
    copy_config "${gen_config}" || { log_error "${label}: config copy failed"; return 1; }

    # Combined LUKS credentials (ticket 05): copy the keyfile to the live
    # system so LUKS_KEYFILE points at a real file for the install + the
    # test-mode run (test-mode LUKS opens use the same credentials).
    if [[ -n "${LUKS_KEYFILE_LOCAL}" ]]; then
        scp_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" \
            "${LUKS_KEYFILE_LOCAL}" "/home/${SSH_USER}/luks.key" \
            || { log_error "${label}: keyfile copy failed"; return 1; }
        ssh_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" \
            "chmod 0600 /home/${SSH_USER}/luks.key" \
            || { log_error "${label}: keyfile chmod failed"; return 1; }
    fi
}

# ---------------------------------------------------------------------------
# Boot + install + credential extraction (used by the base build). Leaves the
# VM up (still in the post-install state). The caller then runs verify_boot
# (which reboots into the installed system and leaves it running + reachable)
# plus its own post-verify work.
# ---------------------------------------------------------------------------
boot_vm_and_install() {
    local label="${1}"
    local install_config="${2}"
    local gen_config="${3}"
    local remote_config="${REMOTE_INSTALLER_DIR}/${REMOTE_CONFIG_NAME}"

    boot_vm_prepared "${label}" "${install_config}" "${gen_config}" || return 1

    run_installation "${remote_config}" || { log_error "${label}: installation failed"; return 1; }
    check_install_logs
    extract_install_credentials "${gen_config}" || { log_error "${label}: credential extraction failed"; return 1; }
}

# guest_sudo_prefix — echo the sudo prefix for composing privileged commands
# inside a larger ssh command string (unlike guest_sudo, which runs a command
# directly with installed-system credentials). Mirrors the live-session
# SUDO_MODE handling at the call sites: plain "sudo" under key auth;
# password-fed "sudo -S" under password auth. Requires SUDO_MODE/SSH_PASS.
guest_sudo_prefix() {
    if [[ "${SUDO_MODE}" == "pw" ]]; then
        printf "printf '%%s\\n' '%s' | sudo -S" "${SSH_PASS}"
    else
        printf "sudo"
    fi
}

# Run the installer's --test-mode on the prepared live VM. Test mode performs
# no disk writes (exception: in reuse mode REUSE+LUKS containers are opened
# for inner-fs verification — a reversible device-mapper state change;
# _pre_install_unmount closes them before the real run) — safe to run before a
# negative case's before/after disk-state comparison. Sets
# CHECK_TEST_MODE_OUTPUT / CHECK_TEST_MODE_RC. Uses the live-ISO session
# credentials (SUDO_MODE), since the installed-system credentials are only
# known after a successful install (not available for negative runs).
check_test_mode() {
    local remote_config="${1}"
    local sudo_prefix
    sudo_prefix="$(guest_sudo_prefix)"
    # LUKS credentials: in reuse mode REUSE+LUKS containers are opened during
    # the mapping, so the test-mode run needs the same credentials as the
    # production run.
    local env_prefix=""
    if [[ -n "${LUKS_PASSPHRASE}" ]]; then
        env_prefix="${env_prefix} LUKS_PASSPHRASE='${LUKS_PASSPHRASE}'"
    fi
    if [[ -n "${LUKS_KEYFILE:-}" ]]; then
        env_prefix="${env_prefix} LUKS_KEYFILE='${LUKS_KEYFILE}'"
    fi
    local cmd="${sudo_prefix}${env_prefix} bash '${REMOTE_INSTALLER_DIR}/install.sh' --config '${remote_config}' --test-mode 2>&1"
    local rc=0
    CHECK_TEST_MODE_OUTPUT=$(ssh_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" "${cmd}") || rc=$?
    CHECK_TEST_MODE_RC=${rc}
    echo "--- TEST MODE OUTPUT ---"
    echo "${CHECK_TEST_MODE_OUTPUT}"
    echo "--- END TEST MODE OUTPUT ---"
}

# Grep the guest installer log for a fixed string. The pattern travels in
# base64 so it may contain quotes or spaces (e.g. "fs: expected 'xfs'").
# Uses the live-ISO session credentials (SUDO_MODE) — negative runs have no
# installed-system credentials.
log_contains_fixed() {
    local expect="${1}"
    local expect_b64
    expect_b64=$(printf '%s' "${expect}" | base64 -w0)
    local sudo_prefix
    sudo_prefix="$(guest_sudo_prefix)"
    ssh_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" \
        "echo ${expect_b64} | base64 -d | grep -qF -f - /var/log/voidful.log"
}

# ---------------------------------------------------------------------------
# One-time clean-install base build (boots the live ISO; target disk = the base).
# ---------------------------------------------------------------------------
create_base() {
    local gen_config="${PROJECT_DIR}/.voidful-base-gen.conf"

    log_info "========================================="
    log_info " BASE BUILD (clean install on the base disk)"
    log_info "========================================="

    # Fresh base disk (qcow2). DISK_FILE is the disk the VM uses (and what
    # verify_boot's BIOS recreate path references).
    log_info "Creating base disk: ${BASE_IMAGE} (${DISK_SIZE})"
    rm -f "${BASE_IMAGE}"
    qemu-img create -f qcow2 "${BASE_IMAGE}" "${DISK_SIZE}"
    # shellcheck disable=SC2034
    DISK_FILE="${BASE_IMAGE}"

    # Cross-disk case (ticket 10): the cached base also carries the extra
    # disk (a second qcow2 keyed by BASE_KEY, attached by create_vm after
    # the primary). prepare_extra_disk partitions + LUKS-formats it in the
    # guest after verify_boot and captures its UUID in the sidecar.
    if [[ "${CROSS_DISK_CASE}" == "true" ]]; then
        EXTRA_IMAGE="${PROJECT_DIR}/.voidful-extra-${BASE_KEY}.qcow2"
        rm -f "${EXTRA_IMAGE}"
        log_info "Creating extra disk: ${EXTRA_IMAGE} (${EXTRA_DISK_SIZE})"
        qemu-img create -f qcow2 "${EXTRA_IMAGE}" "${EXTRA_DISK_SIZE}" >/dev/null
        # shellcheck disable=SC2034  # read by create_vm in the shared harness
        EXTRA_DISK_FILE="${EXTRA_IMAGE}"
    fi

    # LUKS base (ticket 05): build with the base's own passphrase when
    # --base-luks-passphrase was given (a negative run's LUKS_PASSPHRASE is
    # intentionally the wrong one; it must not leak into the base build).
    local base_luks_pass=""
    if config_has_luks "${BASE_CONFIG_FILE}"; then
        base_luks_pass="${BASE_LUKS_PASSPHRASE:-${LUKS_PASSPHRASE}}"
        if [[ -z "${base_luks_pass}" ]]; then
            log_error "Base config declares a LUKS partition but no base LUKS passphrase is available (set --base-luks-passphrase or LUKS_PASSPHRASE)"
            return 1
        fi
    fi
    local saved_luks_pass=""
    if [[ -n "${base_luks_pass}" && "${base_luks_pass}" != "${LUKS_PASSPHRASE}" ]]; then
        saved_luks_pass="${LUKS_PASSPHRASE}"
        LUKS_PASSPHRASE="${base_luks_pass}"
    fi

    boot_vm_and_install "base" "${BASE_CONFIG_FILE}" "${gen_config}" || {
        log_error "Base build: installation failed"
        [[ -n "${saved_luks_pass}" ]] && LUKS_PASSPHRASE="${saved_luks_pass}"
        return 1
    }

    # Reboot into the installed system (verify_boot leaves the VM running + reachable).
    verify_boot || {
        log_error "Base build: boot verification failed"
        [[ -n "${saved_luks_pass}" ]] && LUKS_PASSPHRASE="${saved_luks_pass}"
        return 1
    }
    [[ -n "${saved_luks_pass}" ]] && LUKS_PASSPHRASE="${saved_luks_pass}"

    # Marker on the data partition's filesystem root + persist the data UUID.
    guest_sudo "touch ${MARKER_PATH}" || { log_error "Base build: marker creation failed"; return 1; }
    capture_data_uuid || { log_error "Base build: data UUID capture failed"; return 1; }

    # LUKS sidecar (ticket 05): hash of the effective base passphrase — source
    # of truth for the cached-base passphrase check. Appended with >> AFTER
    # capture_data_uuid, which truncates the sidecar (>).
    if [[ -n "${base_luks_pass}" ]]; then
        printf 'luks_hash=%s\n' \
            "$(printf '%s' "${base_luks_pass}" | sha256sum | awk '{print $1}')" \
            >> "${BASE_STATE}"
    fi
    # ESP VSN sidecar (ticket 06, best-effort, UEFI only): stable across
    # overlay generations. Skipped on BIOS (no ESP) or when not mounted.
    if [[ "${FIRMWARE}" == "uefi" ]]; then
        local esp_dev esp_vsn
        esp_dev=$(ssh_run "${BOOT_PASS}" "${BOOT_USER}@${VM_GUEST_IP}" \
            "findmnt -no SOURCE /boot/efi 2>/dev/null || true")
        if [[ -n "${esp_dev}" ]]; then
            esp_vsn=$(ssh_run "${BOOT_PASS}" "${BOOT_USER}@${VM_GUEST_IP}" \
                "blkid -o value -s UUID ${esp_dev} 2>/dev/null || true")
            if [[ -n "${esp_vsn}" ]]; then
                printf 'esp_vsn=%s\n' "${esp_vsn}" >> "${BASE_STATE}"
            else
                log_warn "Base build: could not read the ESP VSN (ticket 06 ESP reuse unusable from this base)"
            fi
        else
            log_warn "Base build: /boot/efi not mounted — no esp_vsn captured (ticket 06 ESP reuse unusable from this base)"
        fi
    fi

    # Cross-disk case (ticket 10): prepare the extra disk in the guest
    # (partition + LUKS + btrfs @home + marker) and capture its container
    # UUID + device name in the sidecar. Runs while the installed system is
    # up (verify_boot left it running; guest_sudo uses its credentials).
    if [[ "${CROSS_DISK_CASE}" == "true" ]]; then
        prepare_extra_disk || { log_error "Base build: extra-disk preparation failed"; return 1; }
    fi

    # Power off; the base disk + sidecar are the cached base (kept for reuse).
    _poweroff_vm || log_warn "Base build: power off failed (VM left running)"
    log_success "Base build complete: ${BASE_IMAGE} (state: ${BASE_STATE})"
}

# ---------------------------------------------------------------------------
# prepare_extra_disk()
#
# Cross-disk reuse case (ticket 10): prepares the second VM disk inside the
# guest AFTER the base build's verify_boot (installed system up; guest_sudo
# uses its credentials): one GPT partition, LUKS container (the run's
# effective passphrase — for the non-LUKS reuse base that is the run's
# LUKS_PASSPHRASE), btrfs with the @home subvolume + the marker file. Then
# captures the container's UUID + the device name + the passphrase hash in
# the base sidecar (extra_uuid / extra_disk / extra_pass_hash) — the case
# config resolves its extra-disk rows by those values (--disk
# __VOIDFUL_EXTRA_DISK__, --uuid __VOIDFUL_EXTRA_UUID__).
#
# The extra disk is the second disk in the guest: create_vm attaches the
# primary first, then the extra (virtio -> vda, vdb).
# ---------------------------------------------------------------------------
prepare_extra_disk() {
    local dev part rel sectors
    dev=$(guest_sudo "lsblk -dn -o NAME,TYPE" \
        | awk -v p="$(basename "${VM_DISK_PATH}")" '$2 == "disk" && $1 != p { print "/dev/" $1; exit }')
    if [[ -z "${dev}" ]]; then
        log_error "prepare_extra_disk: no second disk found in the guest"
        return 1
    fi
    log_info "Extra disk (ticket 10): ${dev}"

    # One GPT partition filling the disk: start at 2048 (1MiB), leave the
    # last 33 sectors for the backup GPT header + partition entries.
    sectors=$(guest_sudo "blockdev --getsz ${dev}")
    guest_sudo "printf 'label: gpt\nstart=2048, size=$((sectors - 2048 - 33)), name=extra\n' | sfdisk --quiet ${dev} && partx -u ${dev}" \
        || { log_error "prepare_extra_disk: sfdisk/partx failed on ${dev}"; return 1; }

    # The partition device: the disk's first (only) child.
    rel=$(guest_sudo "lsblk -ln -o NAME ${dev}" | sed -n 2p)
    if [[ -z "${rel}" ]]; then
        log_error "prepare_extra_disk: no partition created on ${dev}"
        return 1
    fi
    part="/dev/${rel}"

    # LUKS container (the run's effective passphrase) + btrfs @home + marker.
    guest_sudo "printf '%s' '${LUKS_PASSPHRASE}' | cryptsetup luksFormat --batch-mode ${part}" \
        || { log_error "prepare_extra_disk: luksFormat failed on ${part}"; return 1; }
    guest_sudo "printf '%s' '${LUKS_PASSPHRASE}' | cryptsetup open --batch-mode ${part} luks-extra" \
        || { log_error "prepare_extra_disk: cryptsetup open failed on ${part}"; return 1; }
    guest_sudo "mkfs.btrfs -f /dev/mapper/luks-extra" \
        || { log_error "prepare_extra_disk: mkfs.btrfs failed"; return 1; }
    guest_sudo "mount /dev/mapper/luks-extra /mnt && btrfs subvolume create /mnt/@home && touch /mnt/@home/${MARKER_NAME} && umount /mnt" \
        || { log_error "prepare_extra_disk: btrfs/marker setup failed"; return 1; }
    guest_sudo "cryptsetup close luks-extra" \
        || { log_error "prepare_extra_disk: cryptsetup close failed"; return 1; }

    # Capture the container UUID + device name + passphrase hash (sidecar).
    EXTRA_UUID=$(guest_sudo "blkid -o value -s UUID ${part}")
    EXTRA_DISK_DEV="${dev}"
    local extra_pass_hash
    extra_pass_hash=$(printf '%s' "${LUKS_PASSPHRASE}" | sha256sum | awk '{print $1}')
    {
        printf 'extra_uuid=%s\n' "${EXTRA_UUID}"
        printf 'extra_disk=%s\n' "${EXTRA_DISK_DEV}"
        printf 'extra_pass_hash=%s\n' "${extra_pass_hash}"
    } >> "${BASE_STATE}"
    log_success "Extra disk prepared: ${EXTRA_DISK_DEV} (LUKS UUID ${EXTRA_UUID})"
}

# ---------------------------------------------------------------------------
# Reuse the cached base when valid; otherwise build (or rebuild) it.
# ---------------------------------------------------------------------------
ensure_base() {
    if [[ -z "${BASE_KEY}" ]]; then
        local stem
        stem="$(basename "${BASE_CONFIG_FILE}" .conf)"
        # Encode firmware + arch: a base built for UEFI must not be silently
        # reused under a BIOS VM (different boot path) or a different arch.
        # Cost: one base rebuild when firmware/arch change.
        BASE_KEY="${stem}-${FIRMWARE}-${CPU_ARCH}"
    fi
    BASE_IMAGE="${PROJECT_DIR}/.voidful-base-${BASE_KEY}.qcow2"
    BASE_STATE="${PROJECT_DIR}/.voidful-base-${BASE_KEY}.state"

    if [[ "${CROSS_DISK_CASE}" == "true" ]]; then
        EXTRA_IMAGE="${PROJECT_DIR}/.voidful-extra-${BASE_KEY}.qcow2"
    fi

    # A valid cached base = image present + sidecar present with a well-formed
    # data UUID. A missing image OR missing/malformed sidecar triggers a
    # rebuild. Cross-disk cases (ticket 10) additionally require the cached
    # extra image + the sidecar's extra-disk entries (extra_uuid/extra_disk).
    local xdisk_ok="true"
    if [[ "${CROSS_DISK_CASE}" == "true" ]]; then
        xdisk_ok="false"
        if [[ -f "${EXTRA_IMAGE}" ]] \
            && [[ -n "$(grep -E '^extra_uuid=[0-9a-fA-F-]{36}$' "${BASE_STATE}" 2>/dev/null || true)" ]] \
            && [[ -n "$(grep -E '^extra_disk=/dev/[a-z0-9]+$' "${BASE_STATE}" 2>/dev/null || true)" ]]; then
            xdisk_ok="true"
        fi
    fi
    if [[ "${REBUILD_BASE}" != "true" && -f "${BASE_IMAGE}" && -f "${BASE_STATE}" ]] \
        && [[ -n "$(grep -E '^data_uuid=[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' "${BASE_STATE}" 2>/dev/null || true)" ]] \
        && [[ "${xdisk_ok}" == "true" ]]; then
        DATA_UUID="$(awk -F= '/^data_uuid=/{print $2}' "${BASE_STATE}")"
        # LUKS base (ticket 05): sidecar luks_hash must match the hash of the
        # effective base passphrase for a POSITIVE run. Negative runs
        # (--expect-fail) skip the check (their LUKS_PASSPHRASE is the
        # intentionally-wrong one).
        if config_has_luks "${BASE_CONFIG_FILE}"; then
            if [[ "${EXPECT_FAIL}" == "true" ]]; then
                log_info "Cached LUKS base: skipping passphrase hash check (--expect-fail run)"
            else
                local base_hash effective_base_pass run_hash
                base_hash="$(awk -F= '/^luks_hash=/{print $2}' "${BASE_STATE}")"
                effective_base_pass="${BASE_LUKS_PASSPHRASE:-${LUKS_PASSPHRASE}}"
                if [[ -z "${base_hash}" ]]; then
                    log_error "Cached base sidecar has no luks_hash but the base config declares LUKS (rebuild: --rebuild-base)"
                    return 1
                fi
                run_hash="$(printf '%s' "${effective_base_pass}" | sha256sum | awk '{print $1}')"
                if [[ "${run_hash}" != "${base_hash}" ]]; then
                    log_error "Cached base passphrase mismatch (luks_hash ${base_hash} != hash of the effective base passphrase). Rebuild: --rebuild-base --base-luks-passphrase <pass>"
                    return 1
                fi
                log_info "Cached LUKS base: passphrase hash matches"
            fi
        fi
        if [[ "${CROSS_DISK_CASE}" == "true" ]]; then
            EXTRA_UUID="$(awk -F= '/^extra_uuid=/{print $2}' "${BASE_STATE}" | tail -1)"
            EXTRA_DISK_DEV="$(awk -F= '/^extra_disk=/{print $2}' "${BASE_STATE}" | tail -1)"
            local extra_pass_hash
            extra_pass_hash="$(awk -F= '/^extra_pass_hash=/{print $2}' "${BASE_STATE}" | tail -1)"
            if [[ "${EXPECT_FAIL}" != "true" && -n "${extra_pass_hash}" ]] \
                && [[ "${extra_pass_hash}" != "$(printf '%s' "${LUKS_PASSPHRASE}" | sha256sum | awk '{print $1}')" ]]; then
                log_warn "Cached base ${BASE_KEY} was built with a different extra-disk passphrase; the case run may fail to open it"
            fi
        fi
        log_info "Reusing cached base: ${BASE_IMAGE} (data_uuid=${DATA_UUID})"
        return 0
    fi

    if [[ "${REBUILD_BASE}" == "true" ]]; then
        log_info "Rebuilding base (forced with --rebuild-base)"
    else
        log_info "Building base (no valid cached base found)"
    fi
    create_base || return 1
    return 0
}

# ---------------------------------------------------------------------------
# Replace the --uuid (data UUID), --uuid (ESP VSN), --disk (extra disk) and
# --uuid (extra disk) sentinels in a REUSE case config with the base sidecar
# values (tickets 05/06/10); a case config without any sentinel is used
# as-is.
# ---------------------------------------------------------------------------
inject_sentinels() {
    local case_config="${1}"
    local output="${2}"
    local has_uuid="false" has_vsn="false" esp_vsn=""
    local has_xuuid="false" has_xdisk="false" extra_uuid="" extra_disk=""

    if grep -q -- "${REUSE_UUID_SENTINEL}" "${case_config}"; then has_uuid="true"; fi
    if grep -q -- "${REUSE_ESP_VSN_SENTINEL}" "${case_config}"; then has_vsn="true"; fi
    if grep -q -- "${EXTRA_UUID_SENTINEL}" "${case_config}"; then has_xuuid="true"; fi
    if grep -q -- "${EXTRA_DISK_SENTINEL}" "${case_config}"; then has_xdisk="true"; fi
    if [[ "${has_uuid}" == "true" && -z "${DATA_UUID}" ]]; then
        log_error "Case config uses the --uuid sentinel but no data UUID is available (build the base first)"
        return 1
    fi
    if [[ "${has_vsn}" == "true" ]]; then
        esp_vsn="$(awk -F= '/^esp_vsn=/{print $2}' "${BASE_STATE}" 2>/dev/null || true)"
        if [[ -z "${esp_vsn}" ]]; then
            log_error "Case config uses the ESP VSN sentinel but the base sidecar has no esp_vsn (rebuild the base on UEFI: --rebuild-base)"
            return 1
        fi
    fi
    # Cross-disk sentinels (ticket 10): resolved from the base sidecar
    # (prepare_extra_disk captured them during the base build).
    if [[ "${has_xuuid}" == "true" ]]; then
        extra_uuid="$(awk -F= '/^extra_uuid=/{print $2}' "${BASE_STATE}" 2>/dev/null | tail -1)"
        if [[ -z "${extra_uuid}" ]]; then
            log_error "Case config uses the extra-disk UUID sentinel but the base sidecar has no extra_uuid (rebuild the base: --rebuild-base)"
            return 1
        fi
    fi
    if [[ "${has_xdisk}" == "true" ]]; then
        extra_disk="$(awk -F= '/^extra_disk=/{print $2}' "${BASE_STATE}" 2>/dev/null | tail -1)"
        if [[ -z "${extra_disk}" ]]; then
            log_error "Case config uses the extra-disk sentinel but the base sidecar has no extra_disk (rebuild the base: --rebuild-base)"
            return 1
        fi
    fi
    if [[ "${has_uuid}" == "true" || "${has_vsn}" == "true" || "${has_xuuid}" == "true" || "${has_xdisk}" == "true" ]]; then
        # The sentinels are plain strings with no sed special characters, so
        # a literal substitution is safe. Sentinel-absent substitutions are
        # no-ops.
        sed -e "s|${REUSE_UUID_SENTINEL}|${DATA_UUID}|g" \
            -e "s|${REUSE_ESP_VSN_SENTINEL}|${esp_vsn}|g" \
            -e "s|${EXTRA_UUID_SENTINEL}|${extra_uuid}|g" \
            -e "s|${EXTRA_DISK_SENTINEL}|${extra_disk}|g" \
            "${case_config}" > "${output}"
        log_info "Injected sentinels into case config -> ${output} (data_uuid=${DATA_UUID}, esp_vsn=${esp_vsn}, extra_disk=${extra_disk})"
    else
        cp "${case_config}" "${output}"
        log_info "No sentinel in case config; using it as-is -> ${output}"
    fi
}

# ---------------------------------------------------------------------------
# Two-way marker oracle (requires verify_boot: installed system up + reachable).
# ---------------------------------------------------------------------------
assert_marker() {
    local status
    status=$(ssh_run "${BOOT_PASS}" "${BOOT_USER}@${VM_GUEST_IP}" \
        "test -f ${MARKER_PATH} && echo PRESENT || echo ABSENT")
    status="$(tr '[:upper:]' '[:lower:]' <<<"${status}")"
    if [[ "${status}" == "${EXPECT_MARKER}" ]]; then
        log_success "Marker ${MARKER_PATH} is ${status} (as expected)"
    else
        log_error "Marker ${MARKER_PATH} is ${status} (expected ${EXPECT_MARKER})"
        return 1
    fi
}

# ---------------------------------------------------------------------------
# Extra-disk marker oracle (cross-disk case, ticket 10): the /home row lives
# on the extra disk; the installed system must mount it and see the marker
# prepared during the base build. The cross-disk case shape is harness-owned
# (the extra row mounts /home), hence the fixed path.
# ---------------------------------------------------------------------------
assert_extra_marker() {
    local status
    status=$(ssh_run "${BOOT_PASS}" "${BOOT_USER}@${VM_GUEST_IP}" \
        "test -f ${EXTRA_MARKER_PATH} && echo PRESENT || echo ABSENT")
    if [[ "${status}" == "PRESENT" ]]; then
        log_success "Extra-disk marker ${EXTRA_MARKER_PATH} is PRESENT (as expected)"
    else
        log_error "Extra-disk marker ${EXTRA_MARKER_PATH} is ${status} (expected PRESENT)"
        return 1
    fi
}

# ---------------------------------------------------------------------------
# _case_prepare() / _case_discard()
# ---------------------------------------------------------------------------
# Shared case plumbing for run_case/run_case_negative: throwaway overlay on
# the cached base + sentinel injection + VM boot (prepare); power off +
# overlay discard (discard). Sets CASE_OVERLAY/CASE_GEN_CONFIG/
# CASE_GEN_CONFIG_SRC for the caller's install and credential steps.
#
# _case_prepare args:
#   $1 - banner title ("CASE RUN ..." / "NEGATIVE CASE RUN ...")
#   $2 - boot label for boot_vm_prepared ("case" / "case-negative")
#   $3 - banner expectation line ("expect-marker=..." / "expect-error=...")
# _case_discard args: none (reads CASE_OVERLAY)
_case_prepare() {
    local title="${1}" boot_label="${2}" expectation="${3}"
    local case_name
    case_name="$(basename "${CASE_CONFIG_FILE}" .conf)"
    CASE_OVERLAY="${PROJECT_DIR}/.voidful-overlay-${case_name}.qcow2"
    CASE_GEN_CONFIG="${PROJECT_DIR}/.voidful-case-gen.conf"
    CASE_GEN_CONFIG_SRC="${PROJECT_DIR}/.voidful-case-src.conf"

    log_info "========================================="
    log_info " ${title}"
    log_info "  case=${case_name}  ${expectation}"
    log_info "========================================="

    # Throwaway overlay on the cached base (only the overlay is discarded).
    log_info "Creating overlay: ${CASE_OVERLAY} (backing: ${BASE_IMAGE})"
    rm -f "${CASE_OVERLAY}"
    qemu-img create -f qcow2 -F qcow2 -b "${BASE_IMAGE}" "${CASE_OVERLAY}"
    # Cross-disk case (ticket 10): attach the cached extra disk after the
    # primary (virtio order: vda = overlay, vdb = extra). Reset first so a
    # previous cross-disk case cannot leak into a non-cross-disk case.
    # shellcheck disable=SC2034  # read by create_vm in the shared harness
    EXTRA_DISK_FILE=""
    if [[ "${CROSS_DISK_CASE}" == "true" ]]; then
        EXTRA_DISK_FILE="${EXTRA_IMAGE}"
    fi
    # shellcheck disable=SC2034
    DISK_FILE="${CASE_OVERLAY}"

    # Sentinel injection is a no-op when the config has no sentinel.
    inject_sentinels "${CASE_CONFIG_FILE}" "${CASE_GEN_CONFIG_SRC}" \
        || { log_error "Case: sentinel injection failed"; return 1; }

    boot_vm_prepared "${boot_label}" "${CASE_GEN_CONFIG_SRC}" "${CASE_GEN_CONFIG}" || return 1
}

_case_discard() {
    # Power off and discard the overlay only (the base is kept for reuse).
    _poweroff_vm || log_warn "Case: power off failed (VM left running)"
    rm -f "${CASE_OVERLAY}"
    log_success "Case complete: overlay discarded, base preserved"
}

# ---------------------------------------------------------------------------
# Per-case flow: throwaway overlay on the base, boot the ISO, run the case,
# verify boot, assert the marker, then discard the overlay (the base is kept).
# ---------------------------------------------------------------------------
run_case() {
    _case_prepare "CASE RUN (throwaway overlay on the base)" "case" "expect-marker=${EXPECT_MARKER}" || return 1

    # Test mode (read-only): the mapping table must pass before the real
    # install — a failing mapping in test mode means the real run would
    # abort before any write.
    check_test_mode "${REMOTE_INSTALLER_DIR}/${REMOTE_CONFIG_NAME}"
    if [[ "${CHECK_TEST_MODE_RC}" -ne 0 ]]; then
        log_error "Case: test mode failed unexpectedly (rc=${CHECK_TEST_MODE_RC})"
        return 1
    fi
    # The mapping table is only printed by the reuse test-mode branch; a
    # non-REUSE case (e.g. the reuse-fresh.conf control) takes the unchanged
    # non-reuse branch and must not be held to it.
    if grep -qF -- '--reuse "yes"' "${CASE_GEN_CONFIG_SRC}"; then
        if ! grep -qF "configured partition(s)" <<<"${CHECK_TEST_MODE_OUTPUT}" \
            || ! grep -qF " PASS" <<<"${CHECK_TEST_MODE_OUTPUT}"; then
            log_error "Case: mapping table not found in test-mode output"
            return 1
        fi
        log_success "Case: test-mode mapping table passed (rc=0)"
    fi

    # The real install.
    run_installation "${REMOTE_INSTALLER_DIR}/${REMOTE_CONFIG_NAME}" || { log_error "Case: installation failed"; return 1; }
    check_install_logs
    extract_install_credentials "${CASE_GEN_CONFIG}" || { log_error "Case: credential extraction failed"; return 1; }

    # Reboot into the installed system (verify_boot leaves the VM running +
    # reachable) and assert the marker oracle — unconditional:
    # --skip-verify-boot is rejected at parse time because the marker oracle
    # is the core assertion of a reuse case.
    verify_boot || { log_error "Case: boot verification failed"; return 1; }
    assert_marker || { log_error "Case: marker oracle failed"; return 1; }
    if [[ "${CROSS_DISK_CASE}" == "true" ]]; then
        assert_extra_marker || { log_error "Case: extra-disk marker oracle failed"; return 1; }
    fi

    # Optional swap-active assertion (--assert-swap-active, ticket 08): the
    # installed system must have an active swap device (the swap partition or
    # the swap file the installer created).
    if [[ "${ASSERT_SWAP_ACTIVE}" == "true" ]]; then
        local swap_lines
        swap_lines=$(guest_sudo "swapon --show --noheadings 2>/dev/null | wc -l")
        if [[ "${swap_lines}" -lt 1 ]]; then
            log_error "Case: expected an active swap device, found none (swapon --show)"
            return 1
        fi
        log_success "Case: swap active (${swap_lines} device(s))"
    fi

    _case_discard
}

# ---------------------------------------------------------------------------
# Negative-case flow: throwaway overlay on the base, boot the ISO, run the
# expected-to-fail install, assert that nothing was written (the mapping
# validation aborts before any write), then discard the overlay.
# ---------------------------------------------------------------------------
run_case_negative() {
    local pre_state post_state
    _case_prepare "NEGATIVE CASE RUN (expected installer failure, overlay on the base)" "case-negative" "expect-error=${NEGATIVE_EXPECT}" || return 1

    # Test mode (read-only): the mapping table must show the failing row and
    # exit 1 (report mode checks all rows, unlike the production abort).
    check_test_mode "${REMOTE_INSTALLER_DIR}/${REMOTE_CONFIG_NAME}"
    if [[ "${CHECK_TEST_MODE_RC}" -eq 0 ]]; then
        log_error "Case: test mode succeeded but the mapping validation was expected to fail"
        return 1
    fi
    if ! grep -qF -- "${NEGATIVE_EXPECT}" <<<"${CHECK_TEST_MODE_OUTPUT}"; then
        log_error "Case: expected error string not found in test-mode output"
        return 1
    fi
    log_success "Case: test mode failed as expected (rc=${CHECK_TEST_MODE_RC})"

    # Disk state before the (expected-to-fail) install: nothing must change.
    local sudo_prefix
    sudo_prefix="$(guest_sudo_prefix)"
    pre_state=$(ssh_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" \
        "${sudo_prefix} lsblk -lno NAME,TYPE,PARTTYPE,FSTYPE,UUID ${VM_DISK_PATH}" || true)

    # The installer must fail — the mapping validation aborts before any write.
    if run_installation "${REMOTE_INSTALLER_DIR}/${REMOTE_CONFIG_NAME}"; then
        log_error "Case: expected the installer to fail, but it succeeded"
        return 1
    fi
    log_success "Case: installer failed as expected"

    # Disk state after: byte-identical to before (no write reached the disk;
    # the failure happens in the read-only mapping validation, before
    # wipe_and_partition / any mkfs).
    post_state=$(ssh_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" \
        "${sudo_prefix} lsblk -lno NAME,TYPE,PARTTYPE,FSTYPE,UUID ${VM_DISK_PATH}" || true)
    if [[ "${pre_state}" != "${post_state}" ]]; then
        log_error "Case: disk state changed despite the failed install"
        log_error "  pre : ${pre_state}"
        log_error "  post: ${post_state}"
        return 1
    fi
    log_success "Case: disk state unchanged (no writes before the failure)"

    # The expected error string must be in the guest installer log.
    if ! log_contains_fixed "${NEGATIVE_EXPECT}"; then
        log_error "Case: expected error string not found in the guest installer log"
        return 1
    fi
    log_success "Case: expected error string found in the guest installer log"

    _case_discard
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main_reuse() {
    parse_reuse_args "$@"
    validate_reuse
    _check_console_port_free || { log_error "Console port check failed"; exit 1; }
    if ! ensure_base; then
        log_error "Base setup failed"
        exit 1
    fi
    if [[ "${EXPECT_FAIL}" == "true" ]]; then
        if ! run_case_negative; then
            log_error "Negative case run failed"
            exit 1
        fi
    else
        if ! run_case; then
            log_error "Case run failed"
            exit 1
        fi
    fi
    if [[ "${EXPECT_FAIL}" == "true" ]]; then
        log_success "============================================="
        log_success " NEGATIVE CASE COMPLETE — VM POWERED OFF, OVERLAY DISCARDED"
        log_success " Base preserved: ${BASE_IMAGE}"
        log_success "============================================="
    else
        log_success "============================================="
        log_success " REUSE CASE COMPLETE — VM POWERED OFF, OVERLAY DISCARDED"
        log_success " Base preserved: ${BASE_IMAGE}"
        log_success "============================================="
    fi
}

# Run as a script (not when sourced by other test harnesses).
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main_reuse "$@"
fi
