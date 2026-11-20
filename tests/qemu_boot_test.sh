#!/usr/bin/env bash
set -euo pipefail

# qemu_boot_test.sh — Automated end-to-end boot test using QEMU/libvirt.
#
# Usage: ./qemu_boot_test.sh --iso /path/to/void-live-*.iso [--config TEMPLATE]
#
# What it does:
#   1. Creates a VM from the live ISO + virtual disk
#   2. Waits for the VM to boot and get an IP
#   3. Waits for SSH to be available
#   4. Detects VM hardware (disk device, UEFI/BIOS)
#   5. Generates an adapted config file from a template
#   6. Copies install.sh, lib/, post_install/, assets/, and the config into the VM
#   7. Runs the installer and monitors output
#   8. Boot verification: reboots the VM into the installed system (disk-first
#      boot) and confirms it is reachable over SSH (optionally runs
#      verify_installed_system.sh). Use --skip-verify-boot to skip this.
#   9. Leaves the VM running for log inspection (no auto-destroy)
#
# Prerequisites:
#   - libvirt (virsh, virt-install)
#   - sshpass
#   - A Void Linux live ISO

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

source "${PROJECT_DIR}/lib/logging.sh"
source "${SCRIPT_DIR}/vmconsole.sh"

# ---------------------------------------------------------------------------
# Hardcoded defaults
# ---------------------------------------------------------------------------
ISO=""
VM_NAME="voidful-test"
CONSOLE_HOST="127.0.0.1"
CONSOLE_PORT=12750
# shellcheck disable=SC2034  # consumed by sourced vmconsole.sh
CONSOLE_TRANSCRIPT="/tmp/voidful-console-${VM_NAME}.log"
BOOT_VERIFY_FAILED=0
DISK_FILE="${PROJECT_DIR}/.voidful-test-disk.qcow2"
DISK_SIZE="15G"
MEMORY="4096"
VCPUS="4"
CPU_ARCH="x86_64"       # x86_64 or i686
FIRMWARE="uefi"         # bios or uefi
OVMF_PATH=""            # resolved OVMF firmware path (set during validation)
DISPLAY_TYPE="none"     # none, vnc, spice, or sdl
VM_GUEST_IP=""
SSH_USER="anon"
SSH_PASS="voidlinux"
# SUDO_MODE: how `sudo` on the VM authenticates. "plain" (passwordless; the
# live-ISO user) or "pw" (password fed via `sudo -S`; the installed-system
# user has password-based sudo, per lib/chroot_tasks.sh _configure_sudo).
# Set by check_sudo() after SSH authentication.
SUDO_MODE=""
REINSTALL=false
VERIFY_ONLY=false
NET_DOMAIN="default"
VIRSH_URI="qemu:///system"
CONFIG_TEMPLATE="${PROJECT_DIR}/configs/example-uefi.conf"
REMOTE_CONFIG_NAME="voidful.conf"
REMOTE_INSTALLER_DIR="/home/${SSH_USER}/voidful"
INSTALL_RUN_COUNT=0
DESTROY_ON_SUCCESS=false
VERIFY_BOOT=true
LUKS_PASSPHRASE="${LUKS_PASSPHRASE:-}"
BOOT_USER=""
BOOT_PASS=""

# ---------------------------------------------------------------------------
# SSH/scp helpers (password via sshpass; throwaway host-key state)
# ---------------------------------------------------------------------------
# Usage:
#   ssh_run <password> <user@host> <command...>
#   scp_run <password> <user@host> <src...> <dest>
#
# StrictHostKeyChecking=no + UserKnownHostsFile=/dev/null makes every call
# stateless: the installed system regenerates its SSH host keys (the installer
# removes the live ISO's), so no ssh-keygen pre-cleanup is needed.
SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5)

# timeout_run: run "$1" (a shell function or command) with a timeout in
# seconds. The external `timeout` binary cannot exec shell functions, so this
# polls a background subshell instead. Returns 124 on timeout, otherwise the
# command's exit status.
timeout_run() {
    local secs=$1; shift
    (
        trap 'kill "${child}" 2>/dev/null' TERM
        "$@" &
        child=$!
        wait "${child}"
    ) &
    local sub=$! i=0
    while kill -0 "${sub}" 2>/dev/null; do
        sleep 1
        i=$(( i + 1 ))
        if (( i >= secs )); then
            kill -TERM "${sub}" 2>/dev/null
            wait "${sub}" 2>/dev/null
            return 124
        fi
    done
    wait "${sub}"
    return $?
}

ssh_run() {
    local pass="$1" target="$2"
    shift 2
    sshpass -p "${pass}" ssh "${SSH_OPTS[@]}" "${target}" "$@" 2>/dev/null
}

# scp_run: the final argument is the destination (a local path; it becomes
# <user@host>:<dest>). Directory sources get -r automatically (scp requires
# -r for directories and multiple sources).
scp_run() {
    local pass="$1" target="$2"
    shift 2
    if (( $# < 2 )); then
        log_error "scp_run: usage: scp_run <pass> <user@host> <src...> <dest>"
        return 1
    fi
    local srcs=()
    while (( $# > 1 )); do
        srcs+=("$1")
        shift
    done
    local dest="$1"
    if [[ -d "${srcs[0]}" ]]; then
        sshpass -p "${pass}" scp -r "${SSH_OPTS[@]}" "${srcs[@]}" "${target}:${dest}" 2>/dev/null
    else
        sshpass -p "${pass}" scp "${SSH_OPTS[@]}" "${srcs[@]}" "${target}:${dest}" 2>/dev/null
    fi
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "${1}" in
            --iso)
                ISO="${2:?--iso requires a path}"
                shift 2
                ;;
            --config)
                CONFIG_TEMPLATE="${2:?--config requires a path to template}"
                shift 2
                ;;
            --reinstall)
                REINSTALL=true
                shift
                ;;
            --verify-only)
                VERIFY_ONLY=true
                shift
                ;;
            --destroy-vm)
                DESTROY_ON_SUCCESS=true
                shift
                ;;

            --skip-verify-boot)
                VERIFY_BOOT=false
                shift
                ;;
            --cpu-arch)
                CPU_ARCH="${2:?--cpu-arch requires x86_64 or i686}"
                if [[ "${CPU_ARCH}" != "x86_64" && "${CPU_ARCH}" != "i686" ]]; then
                    log_error "Invalid CPU arch: ${CPU_ARCH} (must be x86_64 or i686)"
                    exit 1
                fi
                shift 2
                ;;
            --firmware)
                FIRMWARE="${2:?--firmware requires bios or uefi}"
                if [[ "${FIRMWARE}" != "bios" && "${FIRMWARE}" != "uefi" ]]; then
                    log_error "Invalid firmware: ${FIRMWARE} (must be bios or uefi)"
                    exit 1
                fi
                shift 2
                ;;
            --display)
                DISPLAY_TYPE="${2:?--display requires a value (none, vnc, spice, sdl)}"
                if [[ "${DISPLAY_TYPE}" != "none" && "${DISPLAY_TYPE}" != "vnc" && "${DISPLAY_TYPE}" != "spice" && "${DISPLAY_TYPE}" != "sdl" ]]; then
                    log_error "Invalid display: ${DISPLAY_TYPE} (must be none, vnc, spice, or sdl)"
                    exit 1
                fi
                shift 2
                ;;

            --luks-passphrase)
                LUKS_PASSPHRASE="${2:?--luks-passphrase requires a value}"
                shift 2
                ;;

            --help)
                print_help
                exit 0
                ;;
            *)
                log_error "Unknown option: ${1}"
                print_help
                exit 1
                ;;
        esac
    done
}

print_help() {
    cat <<EOF
voidful QEMU Boot Test (libvirt)

Usage: $(basename "$0") [OPTIONS]

Required:
  --iso FILE               Path to Void Linux live ISO (skip if --reinstall)

Options:
  --config FILE            Config template (default: configs/example-uefi.conf)
  --reinstall              Skip VM setup, re-run install on existing VM (passes --reinstall to installer)
  --verify-only            Fast re-test: reboot the existing installed VM (hard virsh reset) and
                         verify it boots through the serial console gate (GRUB menu, LUKS
                         prompt) and is reachable via SSH. No ISO boot, no install. For
                         LUKS, asserts exactly one passphrase prompt.
  --cpu-arch ARCH          CPU architecture: x86_64 (default) or i686
  --firmware FW            Firmware: uefi (default) or bios
  --destroy-vm            Destroy VM and disk only if installation succeeds
  --display TYPE         VM display: none (default), vnc, spice, or sdl
  --luks-passphrase PASS LUKS passphrase (or set LUKS_PASSPHRASE env var). Injected
                       into the installer environment (no keyfile); boot
                       verification answers the single serial console prompt
                       and asserts that exactly one prompt appears
                       (docs/luks.md)
  --skip-verify-boot     Do not reboot the VM into the installed system after a
                        successful install (boot verification is on by default)

Example:
  ./qemu_boot_test.sh --iso /home/jhuss/Software/ISOs/void-live-x86_64-20250202-base.iso
  ./qemu_boot_test.sh --iso /path/to/iso --config configs/example-uefi.conf
  ./qemu_boot_test.sh --reinstall
  ./qemu_boot_test.sh --verify-only
  ./qemu_boot_test.sh --verify-only --config configs/example-encrypted-btrfs.conf --luks-passphrase voidful
  ./qemu_boot_test.sh --iso /path/to/iso --firmware uefi --cpu-arch x86_64
  ./qemu_boot_test.sh --iso /path/to/iso --destroy-vm
  ./qemu_boot_test.sh --iso /path/to/iso --display vnc

  ./qemu_boot_test.sh --iso /path/to/iso --cpu-arch i686 --firmware bios
EOF
}

# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------
validate_prerequisites() {
    if ! command -v virsh &>/dev/null; then
        log_error "virsh not found. Install libvirt."
        exit 1
    fi

    if ! command -v virt-install &>/dev/null; then
        log_error "virt-install not found. Install libvirt-install."
        exit 1
    fi

    if ! command -v sshpass &>/dev/null; then
        log_error "sshpass not found. Install with: xbps-install sshpass"
        exit 1
    fi

    if [[ "${REINSTALL}" != "true" && "${VERIFY_ONLY}" != "true" ]]; then
        if [[ -z "${ISO}" ]]; then
            log_error "--iso is required (or use --reinstall/--verify-only to skip VM setup)"
            exit 1
        fi
        if [[ ! -f "${ISO}" ]]; then
            log_error "ISO not found: ${ISO}"
            exit 1
        fi
    fi

    if [[ ! -f "${CONFIG_TEMPLATE}" ]]; then
        log_error "Config template not found: ${CONFIG_TEMPLATE}"
        exit 1
    fi

    # UEFI requires OVMF firmware files
    if [[ "${FIRMWARE}" == "uefi" ]]; then
        local ovmf_path=""
        # Try common paths for OVMF firmware
        for candidate in /usr/share/edk2/ovmf/OVMF_CODE.fd /usr/share/qemu/edk2-x86_64-code.fd; do
            if [[ -f "${candidate}" ]]; then
                ovmf_path="${candidate}"
                break
            fi
        done
        if [[ -z "${ovmf_path}" ]]; then
            log_error "UEFI firmware not found"
            log_error "Install with: xbps-install edk2-ovmf (or edk2-x86_64-code.fd package)"
            exit 1
        fi
        # Store for create_vm to use
        OVMF_PATH="${ovmf_path}"
    fi

    # i686 CPU + UEFI is not a valid combination
    if [[ "${CPU_ARCH}" == "i686" && "${FIRMWARE}" == "uefi" ]]; then
        log_error "Cannot combine i686 CPU with UEFI firmware (UEFI requires x86_64)"
        exit 1
    fi
    # SDL display requires an X11 display on the host
    if [[ "${DISPLAY_TYPE}" == "sdl" && -z "${DISPLAY:-}" ]]; then
        log_error "SDL display requires an X11 display on the host (DISPLAY is not set)"
        exit 1
    fi

    log_success "Prerequisites validated"
}

# ---------------------------------------------------------------------------
# Disk setup
# ---------------------------------------------------------------------------
setup_disk() {
    if [[ -f "${DISK_FILE}" ]]; then
        log_warn "Existing disk found: ${DISK_FILE}"
        rm -f "${DISK_FILE}"
    fi

    log_info "Creating virtual disk: ${DISK_FILE} (${DISK_SIZE})"
    qemu-img create -f qcow2 "${DISK_FILE}" "${DISK_SIZE}"
    log_success "Virtual disk ready"

    # Remove the domain's OVMF NVRAM (stale from a previous run). destroy_vm()
    # already undefines with --nvram, but if that fails (the fallback
    # undefine without --nvram then succeeds) the NVRAM file survives and the
    # next virt-install run reuses it: OVMF with --boot menu=on halts at the
    # boot menu waiting for F2/F8 input because the old boot entries exist.
    # A fresh NVRAM has no entries, so no menu is shown and OVMF falls back
    # to the default boot order (empty disk, then ISO cdrom).
    local stale_nvram
    for stale_nvram in /var/lib/libvirt/qemu/nvram/"${VM_NAME}"*; do
        if [[ -e "${stale_nvram}" ]]; then
            log_info "Removing stale OVMF NVRAM: ${stale_nvram}"
            rm -f "${stale_nvram}"
        fi
    done
}

# ---------------------------------------------------------------------------
# VM management
# ---------------------------------------------------------------------------

# _wire_serial_tcp
#
# Rewires the VM's serial console to a TCP socket (127.0.0.1:12750) that the
# console-first boot verification connects to (tests/vmconsole.sh). Replaces
# any pty/file/serial chardev, drops the <console> alias block (the harness
# talks to the TCP port directly), and is a no-op when the domain already has
# the tcp serial on CONSOLE_PORT. If the domain has no serial element at all,
# the tcp block is inserted before </devices>.
#
# Safe: `virsh define` on a running domain only updates the persistent config;
# the rewire takes effect on the next `virsh start`/`virsh reset`. The ISO
# phase is SSH-driven, so the effective-at-reboot timing is exactly what the
# boot verification wants.
_wire_serial_tcp() {
    local xml
    xml=$(virsh --connect "${VIRSH_URI}" dumpxml "${VM_NAME}" 2>/dev/null) || {
        log_error "Could not read domain XML"
        return 1
    }
    # NOTE: libvirt parses the tcp chardev port as the 'service' attribute;
    # a 'port' attribute is silently ignored and fails domain validation.
    if printf '%s' "${xml}" | grep -q "<serial type='tcp'" \
        && printf '%s' "${xml}" | grep -q "service='${CONSOLE_PORT}'"; then
        log_info "Serial already tcp on port ${CONSOLE_PORT}; nothing to do"
        return 0
    fi
    local xml_file
    xml_file=$(mktemp)
    awk -v host="${CONSOLE_HOST}" -v port="${CONSOLE_PORT}" -v q="'" '
        function emit_tcp() {
            print "    <serial type=" q "tcp" q ">"
            print "      <source mode=" q "bind" q " host=" q host q " service=" q port q " autoport=" q "no" q "/>"
            print "      <target port=" q "0" q "/>"
            print "    </serial>"
        }
        $0 ~ ("<serial type=" q "(pty|file|tcp)" q ">") {
            # Single-line form (self-contained) or multi-line block: emit the
            # tcp replacement in place and drop the original (plus its child
            # lines until </serial> when present).
            emit_tcp()
            seen = 1
            skip = 1
            if (/<\/serial>/) skip = 0
            next
        }
        skip == 1 { if (/<\/serial>/) skip = 0; next }
        /<console/ {
            cskip = 1
            if (/<\/console>/) cskip = 0
            next
        }
        cskip == 1 { if (/<\/console>/) cskip = 0; next }
        /<\/devices>/ && !seen {
            emit_tcp()
            seen = 1
        }
        { print }
    ' <<<"${xml}" >"${xml_file}"
    if ! virsh --connect "${VIRSH_URI}" define "${xml_file}" >/dev/null; then
        log_error "Failed to define domain with tcp serial"
        rm -f "${xml_file}"
        return 1
    fi
    rm -f "${xml_file}"
    log_success "Serial console wired to tcp ${CONSOLE_HOST}:${CONSOLE_PORT}"
}

# ---------------------------------------------------------------------------
# _run_console_protocol / _collect_console_protocol
#
# Runs the console protocol (tests/vmconsole.sh) in a background subshell:
# attach to the tcp serial, then — when the passphrase was injected WITHOUT
# a keyfile (see run_installation: single-prompt mode, docs/luks.md) — race
# the dracut LUKS passphrase prompt against the GRUB menu (console_boot_luks)
# and answer whichever appears first, so the passphrase is sent on the FIRST
# prompt; without LUKS it wakes the GRUB menu (console_grub). It runs in the
# background so the foreground IP/SSH waits proceed in parallel: the prompt
# is answered the moment it appears, which is what lets a LUKS cold boot
# reach the network without manual intervention.
#
# Call it BEFORE the reboot/start of the installed system: console_open's
# ≤60s retry covers the power gap, and attaching first means the transcript
# captures firmware output from the very start of boot. For a `virsh reset`
# the tcp connection survives (same QEMU process); for destroy+start the
# retry re-attaches.
#
# The prompt-count assertion happens in the foreground after the subshell
# exits (subshell variables do not propagate): the transcript is grepped.
# Sets CONSOLE_JOB_PID (0 if not started).
# ---------------------------------------------------------------------------
_run_console_protocol() {
    CONSOLE_JOB_PID=0
    local luks=0
    [[ -n "${LUKS_PASSPHRASE}" ]] && luks=1
    (
        set +e
        console_open || exit 1
        if [[ "${luks}" == "1" ]]; then
            console_boot_luks || exit 1
        else
            console_grub || true
        fi
        console_close
        exit 0
    ) &
    CONSOLE_JOB_PID=$!
    log_info "Console protocol running in background (pid ${CONSOLE_JOB_PID}; transcript ${CONSOLE_TRANSCRIPT})"
}

# Reap the background console protocol and assert the LUKS boot invariants:
# exactly one "Enter passphrase" line must have been observed (single-prompt
# mode invariant, docs/luks.md), and the transcript must NOT contain
# "Illegal number" — the dash error cryptroot-ask prints when the rd.luks.*
# cmdline is duplicated (an initramfs-baked cmdline on top of the GRUB one;
# docs/luks.md). Without LUKS this only reaps and warns.
# Returns 1 when a LUKS prompt was expected but the count is not 1, or when
# "Illegal number" appears in the transcript.
_collect_console_protocol() {
    local prompt_count=0
    local pid="${CONSOLE_JOB_PID:-0}"
    if (( pid > 0 )); then
        wait "${pid}" || log_warn "Console protocol exited non-zero (see transcript ${CONSOLE_TRANSCRIPT})"
    fi
    prompt_count=$(grep -c "Enter passphrase" "${CONSOLE_TRANSCRIPT}" 2>/dev/null || true)
    prompt_count="${prompt_count:-0}"
    if [[ -n "${LUKS_PASSPHRASE}" ]]; then
        if grep -q "Illegal number" "${CONSOLE_TRANSCRIPT}" 2>/dev/null; then
            log_error "Console: 'Illegal number' error in the boot transcript (duplicated rd.luks.* cmdline)"
            console_dump_tail 40 || true
            return 1
        fi
        if [[ "${prompt_count}" -eq 1 ]]; then
            log_success "Console: exactly one LUKS passphrase prompt observed (single-prompt mode confirmed)"
            log_success "Console: no 'Illegal number' errors in the boot transcript"
            return 0
        fi
        log_error "Console: expected exactly one LUKS prompt, observed ${prompt_count}"
        console_dump_tail 40 || true
        return 1
    fi
    return 0
}

destroy_vm() {
    if virsh --connect "${VIRSH_URI}" domstate "${VM_NAME}" &>/dev/null 2>&1; then
        log_info "Destroying VM: ${VM_NAME}"
        virsh --connect "${VIRSH_URI}" destroy "${VM_NAME}" 2>/dev/null || true
        sleep 2
        virsh --connect "${VIRSH_URI}" undefine "${VM_NAME}" --nvram 2>/dev/null || true
        virsh --connect "${VIRSH_URI}" undefine "${VM_NAME}" 2>/dev/null || true
    fi
}

create_vm() {
    log_info "Booting live ISO from ${ISO} (firmware=${FIRMWARE}, cpu=${CPU_ARCH}, display=${DISPLAY_TYPE})..."
    local virt_install_output
    local -a extra_args=()

    # CPU model — host-passthrough for x86_64, core2duo for i686
    if [[ "${CPU_ARCH}" == "x86_64" ]]; then
        extra_args+=(--cpu host-passthrough)
    else
        extra_args+=(--cpu core2duo)
    fi

    # Boot: uefi needs q35 machine + uefi boot flag, bios uses default
    # shellcheck disable=SC2054
    if [[ "${FIRMWARE}" == "uefi" ]]; then
        extra_args+=(--machine q35 --boot uefi,menu=on)
    else
        extra_args+=(--boot cdrom)
    fi


    virt_install_output=$(virt-install --connect "${VIRSH_URI}" \
        --name "${VM_NAME}" \
        --memory "${MEMORY}" \
        --vcpus "${VCPUS}" \
        --disk "path=${DISK_FILE},format=qcow2,bus=virtio" \
        --disk "path=${ISO},device=cdrom" \
        --network "network=${NET_DOMAIN}" \
        --graphics "${DISPLAY_TYPE}" \
        --noautoconsole \
        --os-variant generic \
        "${extra_args[@]}" \
        --wait 0 \
        2>&1) || {
            log_error "VM creation failed: ${virt_install_output}"
            return 1
        }
    log_info "VM started: ${virt_install_output}"
}

# Print the guest's live IP, or fail. A lease row's IP is the guest's only
# if the host ARP resolves it to the domain's MAC. The domifaddr MAC column
# is NOT a liveness signal: libvirt fills the domain MAC into a stale lease
# row for the domain's own tap (e.g. right after verify_boot recreates the
# domain reusing the same MAC, the pre-restart lease still sits there and
# may be served to a leftover VM), while the row for the guest's actual
# current lease can show a "-" MAC. Other live VMs on the network have
# their own MACs. The ping populates the host ARP entry we then inspect.
_detect_guest_ip() {
    local vm_mac candidates row_ip arp_mac
    vm_mac=$(virsh --connect "${VIRSH_URI}" dumpxml "${VM_NAME}" 2>/dev/null \
        | grep -oP "mac address='\K[^']+" | head -1 || true)
    vm_mac=${vm_mac,,}
    [[ -z "${vm_mac}" ]] && return 1
    candidates=$(virsh --connect "${VIRSH_URI}" domifaddr "${VM_NAME}" 2>/dev/null \
        | awk 'NF == 4 && $3 == "ipv4" { split($4, _a, "/"); print _a[1] }' | sort -u || true)
    while IFS= read -r row_ip; do
        [[ -z "${row_ip}" ]] && continue
        ping -c1 -W2 "${row_ip}" >/dev/null 2>&1 || continue
        arp_mac=$(ip -o neigh show "${row_ip}" 2>/dev/null | awk '/lladdr/ {print $5}' \
            | tr '[:upper:]' '[:lower:]' || true)
        if [[ "${arp_mac}" == "${vm_mac}" ]]; then
            printf '%s\n' "${row_ip}"
            return 0
        fi
    done <<< "${candidates}"
    return 1
}

get_vm_ip() {
    # $1: number of 5-second polls (default 30 = 150s, fine for the live-ISO boot).
    # A LUKS cold boot (firmware + GRUB + kernel + dracut udev wait + passphrase
    # prompt + unlock + userspace + dhcpcd) can exceed 150s, so the LUKS verify
    # paths pass a larger budget.
    local retries="${1:-30}"
    local attempt=0

    while [[ ${attempt} -lt ${retries} ]]; do
        # Gate on a live ARP response that matches the domain's MAC — see
        # _detect_guest_ip() for why the domifaddr MAC column alone is not
        # a sufficient liveness signal (stale lease rows).
        VM_GUEST_IP=$(_detect_guest_ip || true)
        if [[ -n "${VM_GUEST_IP}" ]]; then
            log_success "VM IP detected: ${VM_GUEST_IP}"
            return 0
        fi
        attempt=$((attempt + 1))
        if (( attempt % 5 == 0 )); then
            log_info "Waiting for VM IP... (${attempt}/${retries})"
        fi
        sleep 5
    done

    log_error "Could not detect VM IP after ${retries} attempts"
    return 1
}

_wait_for_sshd_ready() {
    local ip="${1}"
    local max_wait=30
    local waited=0

    while [[ ${waited} -lt ${max_wait} ]]; do
        if bash -c "echo > /dev/tcp/${ip}/22" 2>/dev/null; then
            return 0
        fi
        sleep 1
        waited=$((waited + 1))
    done

    return 1
}

wait_for_ssh() {
    local attempt=0
    local total_wait=0
    local i user pass tpl_user tpl_pass

    # Candidate credentials, tried in order each cycle:
    #  1. the live-ISO user (works if the VM is still in the ISO session,
    #     e.g. after a pre-boot-verify failure of a previous run);
    #  2. in --reinstall mode, the installed-system user: the installer removes
    #     the live user, so the documented reinstall case (a VM already running
    #     the installed system) needs these. Derived from the config template:
    #     generate_config() does not modify USER_LOGIN/USER_PASS, and the
    #     harness sets no USER_PASS/ROOT_PASS env overrides, so the template
    #     values are the real credentials of a VM installed with that template.
    local -a cand_user=("${SSH_USER}")
    local -a cand_pass=("${SSH_PASS}")
    if [[ "${REINSTALL}" == "true" ]]; then
        tpl_user=$(awk -F'"' '/^USER_LOGIN=/{print $2; exit}' "${CONFIG_TEMPLATE}" 2>/dev/null || true)
        if [[ -n "${tpl_user}" ]]; then
            tpl_pass=$(awk -F'"' '/^USER_PASS=/{print $2; exit}' "${CONFIG_TEMPLATE}" 2>/dev/null || true)
        else
            tpl_user="root"
            tpl_pass=$(awk -F'"' '/^ROOT_PASS=/{print $2; exit}' "${CONFIG_TEMPLATE}" 2>/dev/null || true)
        fi
        if [[ -z "${tpl_pass}" ]]; then
            tpl_pass="changeme"
        fi
        cand_user+=("${tpl_user}")
        cand_pass+=("${tpl_pass}")
    fi

    # 30 x 10s = 300s: an ISO cold boot (firmware + kernel + userspace + sshd)
    # can take a while; the throwaway known_hosts in ssh_run handles the
    # changed-host-key case without a manual ssh-keygen -R.
    log_info "Waiting for SSH on ${VM_GUEST_IP} (≤300s)..."

    while [[ ${attempt} -lt 30 ]]; do
        for i in "${!cand_user[@]}"; do
            user="${cand_user[${i}]}"
            pass="${cand_pass[${i}]}"
            if timeout_run 10 ssh_run "${pass}" "${user}@${VM_GUEST_IP}" "echo ok"; then
                if [[ "${user}" != "${SSH_USER}" || "${pass}" != "${SSH_PASS}" ]]; then
                    log_info "Authenticated as '${user}' (installed-system credentials); switching SSH credentials"
                    SSH_USER="${user}"
                    SSH_PASS="${pass}"
                    # REMOTE_INSTALLER_DIR was expanded at script load with the
                    # default SSH_USER ("anon"); rebase it on the winning user.
                    REMOTE_INSTALLER_DIR="/home/${SSH_USER}/voidful"
                fi
                log_success "SSH available on ${VM_GUEST_IP} after ${total_wait}s"
                return 0
            fi
        done
        attempt=$((attempt + 1))
        total_wait=$((total_wait + 10))
        if (( attempt % 6 == 0 )); then
            log_info "Still waiting for SSH... (${attempt}/30, ${total_wait}s elapsed)"
        fi
        sleep 10
    done

    log_error "SSH not available after 300s (30 retries)"
    return 1
}

# ---------------------------------------------------------------------------
# Copy installer files to VM
# ---------------------------------------------------------------------------
copy_files() {
    log_info "Copying installer files to VM..."

    # Create remote directory
    ssh_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" "mkdir -p '${REMOTE_INSTALLER_DIR}'" || {
        log_error "Failed to create remote directory"
        return 1
    }

    # Copy install.sh
    log_info "Copying install.sh..."
    scp_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" \
        "${PROJECT_DIR}/install.sh" "${REMOTE_INSTALLER_DIR}/" || {
        log_error "Failed to copy install.sh"
        return 1
    }

    # Copy lib/ directory
    log_info "Copying lib/ directory..."
    scp_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" \
        "${PROJECT_DIR}/lib" "${REMOTE_INSTALLER_DIR}/" || {
        log_error "Failed to copy lib/"
        return 1
    }

    # Copy post_install/ directory (stage 8 task scripts)
    log_info "Copying post_install/ directory..."
    scp_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" \
        "${PROJECT_DIR}/post_install" "${REMOTE_INSTALLER_DIR}/" || {
        log_error "Failed to copy post_install/"
        return 1
    }

    # Copy assets/ directory (GRUB theme)
    log_info "Copying assets/ directory..."
    scp_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" \
        "${PROJECT_DIR}/assets" "${REMOTE_INSTALLER_DIR}/" || {
        log_error "Failed to copy assets/"
        return 1
    }

    log_success "Core installer files copied to ${SSH_USER}@${VM_GUEST_IP}:${REMOTE_INSTALLER_DIR}/"
}

# ---------------------------------------------------------------------------
# Copy a single config file to VM
# ---------------------------------------------------------------------------
copy_config() {
    local config_src="${1}"
    local config_dest="${REMOTE_INSTALLER_DIR}/${REMOTE_CONFIG_NAME}"

    log_info "Copying config: ${config_src} -> ${config_dest}"
    scp_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" \
        "${config_src}" "${config_dest}" || {
        log_error "Failed to copy config file"
        return 1
    }

    log_success "Config copied: ${config_dest}"
}

# ---------------------------------------------------------------------------
# VM Hardware Detection
# ---------------------------------------------------------------------------
detect_vm_hardware() {
    log_info "Detecting VM hardware..."

    # Detect disk device via lsblk (filter for disk devices, get first)
    VM_DISK=$(ssh_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" "lsblk -dn -o NAME,TYPE 2>/dev/null | grep disk | awk '{print \$1}' | head -1 | tr -d '\r\n'") || {
        log_error "Failed to detect disk device"
        return 1
    }

    # Full device path (e.g., /dev/vda)
    VM_DISK_PATH="/dev/${VM_DISK}"
    log_info "Detected disk device: ${VM_DISK_PATH}"

    # Detect boot mode (UEFI = /sys/firmware/efi exists)
    VM_BOOT_MODE=$(ssh_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" "if [ -e /sys/firmware/efi/systab ]; then echo uefi; else echo bios; fi") || {
        log_error "Failed to detect boot mode"
        return 1
    }
    log_info "Detected boot mode: ${VM_BOOT_MODE}"

    # Detect architecture
    VM_ARCH=$(ssh_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" "xbps-uhelper arch 2>/dev/null || uname -m") || {
        log_warn "Could not detect architecture, defaulting to x86_64"
        VM_ARCH="x86_64"
    }
    log_info "Detected architecture: ${VM_ARCH}"
}

# ---------------------------------------------------------------------------
# Sudo Verification
# ---------------------------------------------------------------------------
check_sudo() {
    log_info "Verifying sudo access..."
    if ssh_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" "sudo echo sudo_ok" | grep -q "sudo_ok"; then
        SUDO_MODE="plain"
        log_success "Sudo access verified (passwordless)"
        return 0
    fi
    # The installed-system user has password-based sudo (wheel group, per
    # lib/chroot_tasks.sh _configure_sudo): feed the known password via -S.
    # The password is the template value the installer set it to (see the
    # candidate-credential comment in wait_for_ssh).
    if ssh_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" \
        "printf '%s\n' '${SSH_PASS}' | sudo -S echo sudo_ok" | grep -q "sudo_ok"; then
        SUDO_MODE="pw"
        log_success "Sudo access verified (password via sudo -S)"
        return 0
    fi
    log_error "Sudo access NOT available for user '${SSH_USER}'"
    log_error "The installer requires root privileges. Fix sudo config in the VM."
    return 1
}
# ---------------------------------------------------------------------------
# Display Info
# ---------------------------------------------------------------------------
print_display_info() {
    local display_info
    display_info=$(virsh --connect "${VIRSH_URI}" domdisplay "${VM_NAME}" 2>/dev/null | head -1 || true)
    if [[ -n "${display_info}" ]]; then
        log_success " Display     : ${display_info}"
    fi
}

# ---------------------------------------------------------------------------
# Config Adaptation
# ---------------------------------------------------------------------------
generate_config() {
    local template="${1}"
    local disk_path="${2}"
    local boot_mode="${3}"
    local output_path="${4}"

    log_info "Generating config from template: ${template}"
    log_info "  Disk: ${disk_path}, Boot mode: ${boot_mode}"

    # Start with a copy of the template
    cp "${template}" "${output_path}"

    log_info "Applying config adaptations: Disk=${disk_path}, Mode=${boot_mode}"

    # Replace TARGET_DISK definition ONLY if it's at the start of a line.
    # This prevents corrupting comments or other parameters containing 'TARGET_DISK'.
    if grep -q "^TARGET_DISK=" "${output_path}"; then
        sed -i "s|^TARGET_DISK=.*|TARGET_DISK=\"${disk_path}\"|g" "${output_path}"
    else
        # If not found at start of line, prepend it
        sed -i "1i TARGET_DISK=\"${disk_path}\"" "${output_path}"
    fi

    # If BIOS, remove EFI partition block (multi-line define_partition)
    if [[ "${boot_mode}" == "bios" ]]; then
        # Remove define_partition blocks containing /boot/efi (handles backslash continuations)
        local tmp_file="${output_path}.tmp"
        awk '
            BEGIN { skip = 0; buf = "" }
            /^define_partition/ {
                buf = $0
                while ($0 ~ /\\$/) {
                    getline
                    buf = buf "\n" $0
                }
                if (buf ~ /\/boot\/efi/) {
                    skip = 1
                } else {
                    if (!skip) print buf
                }
                skip = 0
                next
            }
            { if (!skip) print }
        ' "${output_path}" > "${tmp_file}" && mv "${tmp_file}" "${output_path}"

        # Also remove EFI-related comments
        sed -i '/EFI System Partition/d' "${output_path}"
        sed -i '/EFI Partition/d' "${output_path}"

        log_info "BIOS mode: EFI partition block removed from config"
    fi

    # Set END_ACTION to "none" so the VM stays running after install
    sed -i 's|^END_ACTION=.*|END_ACTION="none"|' "${output_path}"

    log_success "Config generated successfully: ${output_path}"
}

# ---------------------------------------------------------------------------
# Remote Log Management
# ---------------------------------------------------------------------------
clear_remote_logs() {
    log_info "Clearing remote log file..."
    local sudo_pre="sudo"
    if [[ "${SUDO_MODE}" == "pw" ]]; then
        sudo_pre="printf '%s\n' '${SSH_PASS}' | sudo -S"
    fi
    ssh_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" "${sudo_pre} rm -f /var/log/voidful.log 2>/dev/null; true" || true
    log_info "Remote log cleared"
}

# ---------------------------------------------------------------------------
# Installation Execution
# ---------------------------------------------------------------------------
run_installation() {
    local config_remote="${1}"
    INSTALL_RUN_COUNT=$((INSTALL_RUN_COUNT + 1))

    log_info "========================================="
    log_info " INSTALLATION RUN #${INSTALL_RUN_COUNT}"
    log_info "========================================="

    # Clear old logs before each run
    clear_remote_logs

    # Build the install command using bash -c with positional args for safe quoting.
    # Pattern: bash -c 'script' _ dir config → $0=_ $1=dir $2=config
    # This avoids the quoting trap of embedding variables inside single quotes
    # within a double-quoted string (single quotes become literal chars, not delimiters).
    local install_extra=""
    [[ "${REINSTALL}" == "true" ]] && install_extra=" --reinstall"

    # Inject the LUKS passphrase into the installer's environment, only when
    # a passphrase is provided. The passphrase-only path (no LUKS_KEYFILE)
    # makes the installer run in single-prompt mode when its predicate holds
    # (2+ LUKS partitions, LUKS root, passphrase set, keyfile unset — see
    # docs/luks.md), and boot verification answers the single console prompt.
    local install_prefix="sudo"
    if [[ "${SUDO_MODE}" == "pw" ]]; then
        # The VM user has password-based sudo: feed the known password via -S.
        # The password line is consumed by sudo; the installer inherits the
        # (empty) remainder of the pipe as its stdin, same as the plain path.
        install_prefix="printf '%s\n' '${SSH_PASS}' | sudo -S"
    fi
    if [[ -n "${LUKS_PASSPHRASE}" ]]; then
        install_prefix="${install_prefix} LUKS_PASSPHRASE='${LUKS_PASSPHRASE}'"
    fi
    # e2e only: bake console=ttyS0 into the LUKS cmdline (see docs/luks.md) so
    # the passphrase prompt reaches the serial pty the console feeder watches.
    # Unset in real installs, where the prompt must stay on the physical
    # (vga/EFI) console. Non-LUKS installs never reach _build_luks_cmdline.
    install_prefix="${install_prefix} VOIDFUL_SERIAL_CONSOLE=1"

    local install_cmd="${install_prefix} bash -c 'chmod +x \"\$1\"/install.sh && cd \"\$1\" && bash install.sh --config \"\$2\" --end-action none${install_extra}' _ '${REMOTE_INSTALLER_DIR}' '${config_remote}' 2>&1"

    # Execute the installation
    log_info "Running installer on VM..."
    local install_output
    local install_exit_code=0
    set +e
    install_output=$(ssh_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" "${install_cmd}") || install_exit_code=$?
    set -e

    if [[ ${install_exit_code} -ne 0 ]]; then
        log_error "Installer exited with code: ${install_exit_code}"
        echo "--- INSTALLER OUTPUT ---"
        echo "${install_output}"
        echo "--- END OUTPUT ---"
        return 1
    fi

    # Show the installer output
    echo "--- INSTALLER OUTPUT ---"
    echo "${install_output}"
    echo "--- END OUTPUT ---"

    # Check for success indicators in output
    if echo "${install_output}" | grep -q "Installation complete"; then
        log_success "Installation completed successfully (run #${INSTALL_RUN_COUNT})"
        return 0
    elif echo "${install_output}" | grep -q "Installation interrupted"; then
        log_error "Installation was interrupted (run #${INSTALL_RUN_COUNT})"
        return 1
    else
        log_warn "Could not determine installation status from output (run #${INSTALL_RUN_COUNT})"
        return 1
    fi
}

# ---------------------------------------------------------------------------
# Log Inspection
# ---------------------------------------------------------------------------
check_install_logs() {
    log_info "Inspecting remote logs..."

    # Check if log file exists
    local log_exists
    log_exists=$(ssh_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" "test -f /var/log/voidful.log && echo yes || echo no" || echo "no")

    if [[ "${log_exists}" == "yes" ]]; then
        echo ""
        echo "--- LOG FILE: /var/log/voidful.log ---"
        ssh_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" "cat /var/log/voidful.log" || true
        echo "--- END LOG ---"
    else
        log_warn "Log file /var/log/voidful.log not found on VM"
    fi

    # Check if target disk was partitioned
    local disk_check
    disk_check=$(ssh_run "${SSH_PASS}" "${SSH_USER}@${VM_GUEST_IP}" "lsblk ${VM_DISK_PATH} 2>/dev/null || echo 'lsblk failed'" || true)
    echo ""
    echo "--- DISK LAYOUT (${VM_DISK_PATH}) ---"
    echo "${disk_check}"
    echo "--- END DISK LAYOUT ---"
}

# ---------------------------------------------------------------------------
# Boot Verification (reboot into the installed system)
# ---------------------------------------------------------------------------
# The live-ISO user (anon) is removed by the installer, so after reboot we must
# log in with the created user (or root). The harness does not set USER_PASS /
# ROOT_PASS env vars, so the values in the generated config are the real ones.
extract_install_credentials() {
    local config="${1}"
    BOOT_USER=$(awk -F'"' '/^USER_LOGIN=/{print $2; exit}' "${config}" 2>/dev/null || true)
    if [[ -n "${BOOT_USER}" ]]; then
        BOOT_PASS=$(awk -F'"' '/^USER_PASS=/{print $2; exit}' "${config}" 2>/dev/null || true)
    else
        BOOT_USER="root"
        BOOT_PASS=$(awk -F'"' '/^ROOT_PASS=/{print $2; exit}' "${config}" 2>/dev/null || true)
    fi
    if [[ -z "${BOOT_PASS}" ]]; then
        log_warn "Empty password for ${BOOT_USER}; defaulting to 'changeme'"
        BOOT_PASS="changeme"
    fi
    log_info "Installed-system login user: ${BOOT_USER}"
}

# Power off the VM, forcing with `virsh destroy` when the guest ignores the
# ACPI shutdown. Observed on the live-ISO session: `virsh shutdown` returns
# success, the domain stays `running`, and the old `|| virsh destroy` fallback
# never fired (the command did not fail), so `virsh start` later died with
# "Domain is already active".
#
# Polls domstate (5s interval, 120s budget): a guest that honors ACPI reaches
# `shut off` well within the budget; an unresponsive one is force-killed.
# (observed domstate values: `shut off` = domain not running, both after a
# graceful ACPI shutdown and after a forced `virsh destroy`; `shut down` is
# also accepted for robustness; there is no plain `off` state.)
_poweroff_vm() {
    local state waited=0
    local budget=120
    # Undefined domain: domstate fails; the later `virsh start` then produces a
    # clear libvirt error.
    if ! state=$(virsh --connect "${VIRSH_URI}" domstate "${VM_NAME}" 2>/dev/null); then
        log_error "VM ${VM_NAME} not found; cannot power off"
        return 1
    fi
    if [[ "${state}" == "shut off" || "${state}" == "shut down" ]]; then
        log_info "VM already off"
        return 0
    fi
    virsh --connect "${VIRSH_URI}" shutdown "${VM_NAME}" 2>/dev/null || true
    while (( waited < budget )); do
        state=$(virsh --connect "${VIRSH_URI}" domstate "${VM_NAME}" 2>/dev/null || true)
        if [[ "${state}" == "shut off" || "${state}" == "shut down" ]]; then
            log_info "VM powered off (graceful, ${waited}s)"
            return 0
        fi
        sleep 5
        waited=$((waited + 5))
    done
    log_warn "VM still ${state} after ${budget}s of ACPI shutdown; forcing with virsh destroy"
    virsh --connect "${VIRSH_URI}" destroy "${VM_NAME}" 2>/dev/null || true
    state=$(virsh --connect "${VIRSH_URI}" domstate "${VM_NAME}" 2>/dev/null || true)
    if [[ "${state}" == "shut off" || "${state}" == "shut down" ]]; then
        return 0
    fi
    log_error "Failed to power off VM (state: ${state})"
    return 1
}

# Reboot the VM into the installed system and verify it comes up.
#
# SAFETY: only `virsh shutdown/destroy/start/define` are used. The ISO is a
# cdrom device and is never touched or deleted; the root qcow2 disk is the
# installed system.
verify_boot() {
    log_info "========================================="
    log_info " BOOT VERIFICATION (reboot into installed system)"
    log_info "========================================="

    # Power off the live-ISO session (graceful, forced fallback after timeout)
    if ! _poweroff_vm; then
        log_error "Boot verification: could not power off the live-ISO session"
        return 1
    fi

    local boot_xml boot_xml_file
    boot_xml=$(virsh --connect "${VIRSH_URI}" dumpxml "${VM_NAME}" 2>/dev/null) || \
        log_warn "Could not read domain XML before boot verification"

    # BIOS: RECREATE the domain (undefine + define + start) instead of a plain
    # shutdown + start. The recreated XML must declare the disk format
    # explicitly (<driver type='qcow2'/>): without it, libvirt/QEMU treats the
    # .qcow2 file as a RAW image, SeaBIOS reads the qcow2 container header
    # instead of the MBR and reports "not a bootable disk" (the installed
    # GRUB never loads). The undefine is done WITHOUT --remove-all-storage,
    # so the disk and ISO files are always preserved.
    # UEFI: keep the existing domain — OVMF NVRAM remembers the boot entry,
    # and the <boot> XML edit below is harmless (SeaBIOS-style no-op for OVMF).
    if [[ "${FIRMWARE}" != "uefi" ]]; then
        log_info "Recreating VM domain for BIOS boot verification..."
        local mac_addr fresh_xml_file
        mac_addr=$(grep -oP "mac address='\K[^']+" <<<"${boot_xml}" | head -1 || true)
        fresh_xml_file=$(mktemp)
        # The fresh domain carries the tcp serial console on CONSOLE_PORT so
        # boot verification (and `tests/vmconsole.sh`) can drive the GRUB
        # menu / LUKS passphrase prompt without a pty.
        # shellcheck disable=SC2016
        printf '%s\n' \
            "<domain type='kvm'>" \
            "  <name>${VM_NAME}</name>" \
            "  <memory unit='MiB'>${MEMORY}</memory>" \
            "  <currentMemory unit='MiB'>${MEMORY}</currentMemory>" \
            "  <vcpu placement='static'>${VCPUS}</vcpu>" \
            "  <os>" \
            "    <type arch='${CPU_ARCH}' machine='pc'>hvm</type>" \
            "    <boot dev='hd'/>" \
            "  </os>" \
            "$( [[ "${CPU_ARCH}" == "x86_64" ]] \
                && printf "%s" "  <cpu mode='host-passthrough' check='none'/>" \
                || printf "%s\n" "  <cpu mode='custom' match='exact'>" "    <model fallback='forbid' id='core2duo'/>" "  </cpu>" )" \
            "  <devices>" \
            "    <disk type='file' device='disk'>" \
            "      <driver name='qemu' type='qcow2'/>" \
            "      <source file='${DISK_FILE}'/>" \
            "      <target dev='vda' bus='virtio'/>" \
            "    </disk>" \
            "    <controller type='pci' index='0' model='pci-root'/>" \
            "    <interface type='network'>" \
            "${mac_addr:+      <mac address='${mac_addr}'/>}" \
            "      <source network='${NET_DOMAIN}'/>" \
            "      <model type='virtio'/>" \
            "    </interface>" \
            "    <serial type='tcp'>" \
            "      <source mode='bind' host='${CONSOLE_HOST}' service='${CONSOLE_PORT}' autoport='no'/>" \
            "      <target port='0'/>" \
            "    </serial>" \
            "  </devices>" \
            "</domain>" >"${fresh_xml_file}"
        if ! virsh --connect "${VIRSH_URI}" undefine "${VM_NAME}" 2>/dev/null; then
            log_error "Boot verification: failed to undefine VM domain"
            rm -f "${fresh_xml_file}"
            return 1
        fi
        if ! virsh --connect "${VIRSH_URI}" define "${fresh_xml_file}" 2>/dev/null; then
            log_error "Boot verification: failed to define fresh VM domain"
            rm -f "${fresh_xml_file}"
            return 1
        fi
        rm -f "${fresh_xml_file}"
        log_info "VM domain recreated (fresh QEMU state, disk-first, no ISO cdrom)"
    else
        # UEFI: we want to boot the installed system. If the persisted domain
        # still lists the ISO cdrom first (e.g. a domain created by create_vm
        # with --boot cdrom), `virsh start` would boot the live ISO again.
        # Remove the cdrom boot entry and the cdrom disk device, then redefine.
        # Removing the device also neutralizes OVMF NVRAM cdrom boot entries
        # (no cdrom device left for them to target).
        local first_boot
        first_boot=$(grep -oP "<boot dev='\K[^']+" <<<"${boot_xml}" | head -1 || true)
        case "${first_boot}" in
            hd)
                log_info "Boot order already disk-first"
                ;;
            cdrom)
                log_info "Boot order is cdrom-first; removing ISO cdrom for disk boot..."
                boot_xml_file=$(mktemp)
                # sed drops the cdrom <boot> entry; awk drops the whole
                # <disk ... device='cdrom'>...</disk> block. The ISO session is
                # already over (powered off above), so the cdrom is unneeded.
                # shellcheck disable=SC2001
                sed "/<boot dev='cdrom'/d" <<<"${boot_xml}" \
                    | awk "/<disk type='file' device='cdrom'>/{skip=1} skip==0 {print} skip==1 && /<\/disk>/{skip=0}" \
                    >"${boot_xml_file}"
                if virsh --connect "${VIRSH_URI}" define "${boot_xml_file}" >/dev/null; then
                    log_info "Domain redefined: disk-first, no ISO cdrom"
                else
                    log_warn "Could not remove ISO cdrom from domain XML; relying on NVRAM boot entries"
                fi
                rm -f "${boot_xml_file}"
                # Belt-and-braces: ensure the tcp serial is wired (covers
                # domains persisted by an older harness run without it).
                _wire_serial_tcp || log_warn "Could not rewire serial to tcp on port ${CONSOLE_PORT}; boot verification will fall back to IP polling"
                ;;
            *)
                log_warn "No <boot> element in domain XML; relying on NVRAM boot entries"
                ;;
        esac
    fi

    # Start the console protocol BEFORE starting the domain (console_open
    # retries ≤60s, covering the power gap; the transcript captures firmware
    # output from the very start of boot).
    _run_console_protocol

    # Boot the VM (disk-first)
    if ! virsh --connect "${VIRSH_URI}" start "${VM_NAME}" 2>/dev/null; then
        log_error "Boot verification: failed to start VM"
        return 1
    fi
    # Re-detect the IP (it may change after reboot). A LUKS cold boot can take
    # several minutes (firmware + GRUB + kernel + dracut + prompt + unlock +
    # userspace + dhcpcd), so poll far longer there than the 150s ISO-boot
    # default. The console protocol (background) answers the LUKS prompt,
    # which is what unblocks the IP here.
    local ip_retries=30
    [[ -n "${LUKS_PASSPHRASE}" ]] && ip_retries=120
    if ! get_vm_ip "${ip_retries}"; then
        log_error "Boot verification FAILED: VM did not get an IP after reboot"
        _collect_console_protocol || true
        return 1
    fi

    # Wait for SSH with the installed-system credentials (12 × 10s = 120s).
    # The installed system regenerated its SSH host key (the installer removes
    # the live ISO's host keys), so ssh_run's throwaway known_hosts file is
    # what makes the verify ssh calls work.
    log_info "Waiting for SSH on installed system (${BOOT_USER}@${VM_GUEST_IP}) (≤120s)..."
    local attempt=0
    local total_wait=0
    while [[ ${attempt} -lt 12 ]]; do
        # Re-poll the IP each iteration: the first detection right after the
        # domain restart may be a stale dnsmasq lease (same MAC, live-ISO
        # phase); if the guest's actual lease differs, follow the new IP.
        # Same live-ARP/MAC gate as get_vm_ip (see _detect_guest_ip).
        local re_ip
        re_ip=$(_detect_guest_ip || true)
        if [[ -n "${re_ip}" && "${re_ip}" != "${VM_GUEST_IP}" ]]; then
            log_info "Guest IP changed: ${VM_GUEST_IP} -> ${re_ip}"
            VM_GUEST_IP="${re_ip}"
        fi
        if timeout_run 10 ssh_run "${BOOT_PASS}" "${BOOT_USER}@${VM_GUEST_IP}" "echo ok"; then
            log_success "Installed system SSH available after ${total_wait}s"
            break
        fi
        attempt=$((attempt + 1))
        total_wait=$((total_wait + 10))
        if (( attempt % 6 == 0 )); then
            log_info "Still waiting for installed-system SSH... (${attempt}/12, ${total_wait}s elapsed)"
        fi
        sleep 10
    done

    if [[ ${attempt} -ge 12 ]]; then
        log_error "Boot verification FAILED: installed system not reachable after 120s"
        _collect_console_protocol || true
        return 1
    fi

    # Reap the console protocol and assert the single-prompt invariant
    # (LUKS only). The job is already done here: the IP/SSH gates only
    # passed after the prompt was answered, so this is a no-block reap.
    if ! _collect_console_protocol; then
        log_error "Boot verification FAILED: LUKS prompt count != 1 (see transcript ${CONSOLE_TRANSCRIPT})"
        return 1
    fi

    # Sanity check: a successful login as ${BOOT_USER} already proves the
    # installed system booted (the live-ISO 'anon' user no longer exists).
    log_info "Running post-boot sanity checks..."
    local sanity
    sanity=$(ssh_run "${BOOT_PASS}" "${BOOT_USER}@${VM_GUEST_IP}" \
        "findmnt -no TARGET / >/dev/null 2>&1 && echo 'rootfs:mounted'; echo \"hostname:\$(hostname)\"; if [ -e /sys/firmware/efi/systab ]; then echo 'firmware:uefi'; else echo 'firmware:bios'; fi" || true)
    echo "--- POST-BOOT SANITY ---"
    echo "${sanity}"
    echo "--- END SANITY ---"

    # Extract TIMEZONE from the generated config (if the template set one)
    # so the checklist can verify /etc/localtime matches the installed value.
    local verify_tz=""
    verify_tz=$(sed -n 's/^TIMEZONE=//p' /tmp/voidful-vm-config.conf 2>/dev/null | head -1 | tr -d '"' || true)

    # Run verify_installed_system.sh (static checklist, root) if present.
    if [[ -f "${PROJECT_DIR}/tests/verify_installed_system.sh" ]]; then
        log_info "Running tests/verify_installed_system.sh inside the installed system..."
        # Deploy the script under /tmp/voidful-tests/ with lib/logging.sh at
        # /tmp/lib/: the script sources "$(dirname script)/../lib/logging.sh",
        # which resolves correctly only with that layout (a flat /tmp copy
        # resolves to /lib/logging.sh, which does not exist on the guest).
        # Ensure the guest directories exist before scp.
        ssh_run "${BOOT_PASS}" "${BOOT_USER}@${VM_GUEST_IP}" "mkdir -p /tmp/voidful-tests /tmp/lib" || true
        scp_run "${BOOT_PASS}" "${BOOT_USER}@${VM_GUEST_IP}" \
            "${PROJECT_DIR}/lib/logging.sh" \
            "/tmp/lib/" || true
        scp_run "${BOOT_PASS}" "${BOOT_USER}@${VM_GUEST_IP}" \
            "${PROJECT_DIR}/tests/verify_installed_system.sh" \
            "/tmp/voidful-tests/" || \
            log_warn "Could not copy verify_installed_system.sh to the installed system"
        local verify_out
        local verify_rc=0
        verify_out=$(ssh_run "${BOOT_PASS}" "${BOOT_USER}@${VM_GUEST_IP}" \
            "echo '${BOOT_PASS}' | sudo -S TIMEZONE_EXPECTED='${verify_tz}' bash /tmp/voidful-tests/verify_installed_system.sh") || verify_rc=$?
        echo "--- VERIFY_INSTALLED_SYSTEM (rc=${verify_rc}) ---"
        echo "${verify_out}"
        echo "--- END VERIFY_INSTALLED_SYSTEM ---"
        if [[ ${verify_rc} -ne 0 ]]; then
            log_warn "verify_installed_system.sh exited ${verify_rc} (see output above)"
        fi
    fi

    log_success "Boot verification PASSED: installed system is up and reachable"
    return 0
}

# ---------------------------------------------------------------------------
# Fast re-test: reboot the existing installed VM and verify it boots
# ---------------------------------------------------------------------------
# --verify-only: no ISO boot, no install. Power-cycle the existing domain
# (hard `virsh reset` when running — a guest stuck at a LUKS prompt cannot do
# a graceful ACPI shutdown, so reset is the reliable reboot; `virsh start`
# when powered off) and verify the installed system comes up: live IP,
# installed-system SSH, post-boot sanity, verify_installed_system.sh. For LUKS
# the console feeder is attached BEFORE the reboot so the single passphrase
# prompt is answered and counted (must be exactly 1).
verify_only() {
    log_info "========================================="
    log_info " FAST RE-TEST (reboot installed VM, no install)"
    log_info "========================================="

    # Domain + disk must already exist (a prior full/reinstall run made them).
    if ! virsh --connect "${VIRSH_URI}" domstate "${VM_NAME}" &>/dev/null; then
        log_error "VM ${VM_NAME} is not defined. Run a full install first (--iso ...)."
        return 1
    fi
    if [[ ! -f "${DISK_FILE}" ]]; then
        log_error "Root disk ${DISK_FILE} not found. Run a full install first."
        return 1
    fi

    # Installed-system credentials straight from the config template (no
    # generated config in verify-only mode).
    extract_install_credentials "${CONFIG_TEMPLATE}"

    # Ensure the reset targets the installed disk, not the live ISO: replicate
    # verify_boot's UEFI cdrom-removal guard. If the persisted domain still
    # lists the ISO cdrom first, `virsh reset` would boot the live ISO again.
    # Remove the cdrom boot entry and the cdrom disk device, then redefine.
    # Removing the device also neutralizes OVMF NVRAM cdrom boot entries
    # (no cdrom device left for them to target).
    local boot_xml
    boot_xml=$(virsh --connect "${VIRSH_URI}" dumpxml "${VM_NAME}" 2>/dev/null || true)
    local first_boot
    first_boot=$(grep -oP "<boot dev='\K[^']+" <<<"${boot_xml}" | head -1 || true)
    case "${first_boot}" in
        cdrom)
            log_info "Boot order is cdrom-first; removing ISO cdrom for disk boot..."
            local boot_xml_file
            boot_xml_file=$(mktemp)
            # sed drops the cdrom <boot> entry; awk drops the whole
            # <disk ... device='cdrom'>...</disk> block.
            # shellcheck disable=SC2001
            sed "/<boot dev='cdrom'/d" <<<"${boot_xml}" \
                | awk "/<disk type='file' device='cdrom'>/{skip=1} skip==0 {print} skip==1 && /<\/disk>/{skip=0}" \
                >"${boot_xml_file}"
            if virsh --connect "${VIRSH_URI}" define "${boot_xml_file}" >/dev/null; then
                log_info "Domain redefined: disk-first, no ISO cdrom"
            else
                log_warn "Could not remove ISO cdrom from domain XML; relying on NVRAM boot entries"
            fi
            rm -f "${boot_xml_file}"
            ;;
        hd)
            log_info "Boot order already disk-first"
            ;;
        *)
            log_warn "No <boot> element in domain XML; relying on NVRAM boot entries"
            ;;
    esac

    # Rewire the serial console to tcp before the reboot: `virsh define`
    # updates the persistent config, so the tcp serial is attached the moment
    # the domain comes back up (console_open retries for 60s, covering
    # firmware + GRUB).
    _wire_serial_tcp || log_warn "Could not rewire serial to tcp on port ${CONSOLE_PORT}; console output will be unavailable"

    # Start the console protocol BEFORE the reboot: console_open attaches
    # while the domain is still up (or retries ≤60s across the power gap),
    # so the transcript captures firmware output from the very start of the
    # reboot and the LUKS prompt is answered the moment it appears.
    _run_console_protocol

    # Reboot: hard reset when running (instant, works even if the guest is
    # stuck at a prompt / not honoring ACPI); plain start when powered off.
    local state
    state=$(virsh --connect "${VIRSH_URI}" domstate "${VM_NAME}" 2>/dev/null || true)
    if [[ "${state}" == "running" ]]; then
        log_info "Rebooting VM with a hard power reset (virsh reset)..."
        if ! virsh --connect "${VIRSH_URI}" reset "${VM_NAME}" 2>/dev/null; then
            log_warn "virsh reset failed; falling back to destroy + start"
            virsh --connect "${VIRSH_URI}" destroy "${VM_NAME}" 2>/dev/null || true
            sleep 2
            if ! virsh --connect "${VIRSH_URI}" start "${VM_NAME}" 2>/dev/null; then
                log_error "failed to start VM"
                return 1
            fi
        fi
    else
        log_info "VM is ${state}; starting it (virsh start)..."
        if ! virsh --connect "${VIRSH_URI}" start "${VM_NAME}" 2>/dev/null; then
            log_error "failed to start VM"
            return 1
        fi
    fi

    # Wait for the live IP. A LUKS cold boot can take several minutes
    # (firmware + GRUB + kernel + dracut + prompt + unlock + userspace +
    # dhcpcd), so the gate is 48 × 5s = 240s regardless of mode.
    local ip_retries=48
    if ! get_vm_ip "${ip_retries}"; then
        log_error "Re-test FAILED: VM did not get an IP after reboot"
        _collect_console_protocol || true
        return 1
    fi

    # Wait for SSH with the installed-system credentials (12 × 10s = 120s).
    log_info "Waiting for SSH on installed system (${BOOT_USER}@${VM_GUEST_IP}) (≤120s)..."
    local attempt=0
    local total_wait=0
    while [[ ${attempt} -lt 12 ]]; do
        # Re-poll the IP each iteration: the first detection right after the
        # domain restart may be a stale dnsmasq lease (same MAC, live-ISO
        # phase); if the guest's actual lease differs, follow the new IP.
        # Same live-ARP/MAC gate as get_vm_ip (see _detect_guest_ip).
        local re_ip
        re_ip=$(_detect_guest_ip || true)
        if [[ -n "${re_ip}" && "${re_ip}" != "${VM_GUEST_IP}" ]]; then
            log_info "Guest IP changed: ${VM_GUEST_IP} -> ${re_ip}"
            VM_GUEST_IP="${re_ip}"
        fi
        if timeout_run 10 ssh_run "${BOOT_PASS}" "${BOOT_USER}@${VM_GUEST_IP}" "echo ok"; then
            log_success "Installed system SSH available after ${total_wait}s"
            break
        fi
        attempt=$((attempt + 1))
        total_wait=$((total_wait + 10))
        if (( attempt % 6 == 0 )); then
            log_info "Still waiting for installed-system SSH... (${attempt}/12, ${total_wait}s elapsed)"
        fi
        sleep 10
    done
    if [[ ${attempt} -ge 12 ]]; then
        log_error "Re-test FAILED: installed system not reachable after 120s"
        _collect_console_protocol || true
        return 1
    fi

    # Reap the console protocol and assert the single-prompt invariant
    # (LUKS only). The job is already done here: the IP/SSH gates only
    # passed after the prompt was answered, so this is a no-block reap.
    if ! _collect_console_protocol; then
        log_error "Re-test FAILED: LUKS prompt count != 1 (see transcript ${CONSOLE_TRANSCRIPT})"
        return 1
    fi

    # Sanity check: a successful login as ${BOOT_USER} already proves the
    # installed system booted (the live-ISO 'anon' user no longer exists).
    log_info "Running post-boot sanity checks..."
    local sanity
    sanity=$(ssh_run "${BOOT_PASS}" "${BOOT_USER}@${VM_GUEST_IP}" \
        "findmnt -no TARGET / >/dev/null 2>&1 && echo 'rootfs:mounted'; echo \"hostname:\$(hostname)\"; if [ -e /sys/firmware/efi/systab ]; then echo 'firmware:uefi'; else echo 'firmware:bios'; fi" || true)
    echo "--- POST-BOOT SANITY ---"
    echo "${sanity}"
    echo "--- END SANITY ---"

    # Extract TIMEZONE from the config template (if it set one) so the
    # checklist can verify /etc/localtime matches the installed value.
    local verify_tz=""
    verify_tz=$(sed -n 's/^TIMEZONE=//p' "${CONFIG_TEMPLATE}" 2>/dev/null | head -1 | tr -d '"' || true)

    # Run verify_installed_system.sh (static checklist, root) if present.
    if [[ -f "${PROJECT_DIR}/tests/verify_installed_system.sh" ]]; then
        log_info "Running tests/verify_installed_system.sh inside the installed system..."
        # Deploy the script under /tmp/voidful-tests/ with lib/logging.sh at
        # /tmp/lib/: the script sources "$(dirname script)/../lib/logging.sh",
        # which resolves correctly only with that layout (a flat /tmp copy
        # resolves to /lib/logging.sh, which does not exist on the guest).
        # Ensure the guest directories exist before scp.
        ssh_run "${BOOT_PASS}" "${BOOT_USER}@${VM_GUEST_IP}" "mkdir -p /tmp/voidful-tests /tmp/lib" || true
        scp_run "${BOOT_PASS}" "${BOOT_USER}@${VM_GUEST_IP}" \
            "${PROJECT_DIR}/lib/logging.sh" \
            "/tmp/lib/" || true
        scp_run "${BOOT_PASS}" "${BOOT_USER}@${VM_GUEST_IP}" \
            "${PROJECT_DIR}/tests/verify_installed_system.sh" \
            "/tmp/voidful-tests/" || \
            log_warn "Could not copy verify_installed_system.sh to the installed system"
        local verify_out
        local verify_rc=0
        verify_out=$(ssh_run "${BOOT_PASS}" "${BOOT_USER}@${VM_GUEST_IP}" \
            "echo '${BOOT_PASS}' | sudo -S TIMEZONE_EXPECTED='${verify_tz}' bash /tmp/voidful-tests/verify_installed_system.sh") || verify_rc=$?
        echo "--- VERIFY_INSTALLED_SYSTEM (rc=${verify_rc}) ---"
        echo "${verify_out}"
        echo "--- END VERIFY_INSTALLED_SYSTEM ---"
        if [[ ${verify_rc} -ne 0 ]]; then
            log_error "verify_installed_system.sh exited ${verify_rc} (see output above)"
            return 1
        fi
    else
        log_warn "verify_installed_system.sh not found; skipping post-install verification"
    fi

    log_success "Fast re-test PASSED: installed VM rebooted, unlocked, and is reachable"
    return 0
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    parse_args "$@"
    validate_prerequisites

    # ── Verify-only mode: fast re-test of the existing installed VM ──
    if [[ "${VERIFY_ONLY}" == "true" ]]; then
        log_info "=== VERIFY-ONLY MODE — fast re-test, no install ==="
        if ! verify_only; then
            log_warn "Re-test failed; VM left running for inspection"
            return 1
        fi
        if [[ "${DESTROY_ON_SUCCESS}" == "true" ]]; then
            log_info "User requested cleanup. Destroying..."
            destroy_vm
            rm -f "${DISK_FILE}"
            log_success "Resources destroyed."
        else
            log_info "VM left running for inspection"
        fi
        log_success "============================================="
        log_success " FAST RE-TEST PASSED"
        log_success "============================================="
        return 0
    fi

    # ── Reinstall mode: skip VM setup, just re-run on existing VM ──
    if [[ "${REINSTALL}" == "true" ]]; then
        log_info "=== REINSTALL MODE — skipping VM setup ==="
        if [[ "${DISPLAY_TYPE}" != "none" ]]; then
            log_warn "--display only applies when creating the VM; ignoring in --reinstall mode"
        fi

        # Detect IP (use cached or detect from libvirt, with retries)
        if [[ -z "${VM_GUEST_IP}" ]]; then
            if ! get_vm_ip; then
                log_error "VM not running or no IP detected. Start it first: virsh start ${VM_NAME}"
                exit 1
            fi
        fi

        # Verify SSH
        if ! wait_for_ssh; then
            log_error "SSH not available"
            exit 1
        fi

        # --reinstall runs the installer against a disk that must be free.
        # If the VM is booted into the installed system, the target disk is
        # its own live root: the installer's pre-install unmount would detach
        # the running root filesystem (bricking the guest) and the install
        # fails. The valid reinstall case is a VM still in the live ISO
        # session (disk dirty from a prior install, not in use).
        if [[ "${SSH_USER}" != "anon" ]]; then
            log_error "VM is running the installed system (authenticated as '${SSH_USER}')."
            log_error "--reinstall requires the VM in the live ISO session (the target disk must be free)."
            log_error "Boot the ISO first (e.g. set the domain boot order to cdrom, or re-run a full install with --iso), then re-run --reinstall."
            exit 1
        fi

        # Verify sudo
        if ! check_sudo; then
            exit 1
        fi

        # Detect hardware (needed for config generation)
        if ! detect_vm_hardware; then
            log_error "Hardware detection failed"
            exit 1
        fi

        # Generate config
        local generated_config="/tmp/voidful-vm-config.conf"
        generate_config "${CONFIG_TEMPLATE}" "${VM_DISK_PATH}" "${VM_BOOT_MODE}" "${generated_config}"

        # Copy files + config
        copy_files
        if ! copy_config "${generated_config}"; then
            log_error "Config copy failed"
            exit 1
        fi

        # Run installation
        local remote_config="${REMOTE_INSTALLER_DIR}/${REMOTE_CONFIG_NAME}"
        if ! run_installation "${remote_config}"; then
            log_error "Installation failed"
            echo ""
            log_info "Inspecting logs for diagnostics..."
            check_install_logs
            echo ""
            log_error "Fix the issues, copy updated files via SSH, and re-run:"
            log_error "  sshpass -p '${SSH_PASS}' scp -r install.sh lib/ ${SSH_USER}@${VM_GUEST_IP}:${REMOTE_INSTALLER_DIR}/"
            log_error "  ./qemu_boot_test.sh --reinstall"
            exit 1
        fi

        # Final log inspection
        echo ""
        log_info "=== Final Diagnostics ==="
        check_install_logs

        # Boot verification (reboot into the installed system)
        if [[ "${VERIFY_BOOT}" == "true" ]]; then
            echo ""
            extract_install_credentials "${generated_config}"
            _wire_serial_tcp
            verify_boot || { log_error "Boot verification FAILED (VM left running for inspection)"; BOOT_VERIFY_FAILED=1; }
        else
            log_info "Boot verification skipped (--skip-verify-boot)"
        fi

        echo ""
        log_success "============================================="
        log_success " REINSTALL COMPLETE"
        log_success "============================================="
        log_success " VM Name    : ${VM_NAME}"
        log_success " VM IP      : ${VM_GUEST_IP}"
        log_success " Disk       : ${VM_DISK_PATH}"
        log_success " Boot Mode  : ${VM_BOOT_MODE}"
        print_display_info
        log_success " Logs       : /var/log/voidful.log (on VM)"
        log_success "============================================="
        echo ""
        if [[ "${BOOT_VERIFY_FAILED}" == "1" ]]; then
            log_error "REINSTALL FAILED: boot verification failed (exit 1)"
            return 1
        fi
        if [[ "${VERIFY_BOOT}" == "true" ]]; then
            log_success "TEST PASSED (install + boot verification)"
        else
            log_success "TEST PASSED (install; boot verification skipped)"
        fi
        return 0
    fi

    # ── Full mode: create VM, install, leave running ──
    # Clean up any leftover test VM from the previous run
    if [[ "${REINSTALL}" != "true" ]]; then
        # Verify existence and clean up only if not in reinstall mode
        if virsh --connect "${VIRSH_URI}" domstate "${VM_NAME}" &>/dev/null; then
            log_info "Previous test VM found. Cleaning up..."
            destroy_vm
            rm -f "${DISK_FILE}"
            log_info "Waiting 3 seconds for resources to release..."
            sleep 3
        fi
    fi

    setup_disk

    # Phase 1: Boot and detect
    create_vm
    # Wire the serial console to tcp before the install runs: the live-ISO
    # session (and later the installed system after the verify reboot) then
    # exposes the console on CONSOLE_PORT for tests/vmconsole.sh the whole
    # time. The define takes effect from the next start/reset, i.e. the
    # verify_boot reboot; a `virsh console` attach to a live pty-less domain
    # is not needed by the harness.
    _wire_serial_tcp || log_warn "Could not rewire serial to tcp on port ${CONSOLE_PORT}; console output will be unavailable"
    if ! get_vm_ip; then
        log_error "VM did not get an IP address"
        exit 1
    fi
    # Wait for sshd port to be reachable
    log_info "Waiting for sshd to be ready on ${VM_GUEST_IP}..."
    if ! _wait_for_sshd_ready "${VM_GUEST_IP}"; then
        log_error "sshd port not reachable on ${VM_GUEST_IP} after 30s"
        exit 1
    fi

    # Wait for SSH authentication
    if ! wait_for_ssh; then
        log_error "SSH not available after VM boot"
        exit 1
    fi

    # Verify sudo
    if ! check_sudo; then
        exit 1
    fi

    # Phase 2: Detect VM hardware
    if ! detect_vm_hardware; then
        log_error "Hardware detection failed"
        exit 1
    fi

    # Phase 3: Generate adapted config
    local generated_config="/tmp/voidful-vm-config.conf"
    generate_config "${CONFIG_TEMPLATE}" "${VM_DISK_PATH}" "${VM_BOOT_MODE}" "${generated_config}"

    # Phase 4: Copy files + config
    copy_files
    if ! copy_config "${generated_config}"; then
        log_error "Config copy failed"
        exit 1
    fi

    # Phase 5: Run installation
    local remote_config="${REMOTE_INSTALLER_DIR}/${REMOTE_CONFIG_NAME}"
    if ! run_installation "${remote_config}"; then
        log_error "Installation failed"
        echo ""
        log_info "Inspecting logs for diagnostics..."
        check_install_logs
        echo ""
        log_error "Fix the issues, copy updated files via SSH, and re-run:"
        log_error "  sshpass -p '${SSH_PASS}' scp -r install.sh lib/ ${SSH_USER}@${VM_GUEST_IP}:${REMOTE_INSTALLER_DIR}/"
        log_error "  ./qemu_boot_test.sh --reinstall"
        exit 1
    fi

    # Phase 6: Final log inspection (while the VM is still on the live ISO,
    # before the boot verification reboots it into the installed system)
    echo ""
    log_info "=== Final Diagnostics ==="
    check_install_logs

    # Phase 7: Boot verification (reboot into the installed system)
    if [[ "${VERIFY_BOOT}" == "true" ]]; then
        echo ""
        extract_install_credentials "${generated_config}"
        verify_boot || { log_error "Boot verification FAILED (VM left running for inspection)"; BOOT_VERIFY_FAILED=1; }
    else
        log_info "Boot verification skipped (--skip-verify-boot)"
    fi

    echo ""
    log_success "============================================="
    if [[ "${DESTROY_ON_SUCCESS}" == "true" && "${BOOT_VERIFY_FAILED}" != "1" ]]; then
        log_info "User requested cleanup. Destroying..."
        destroy_vm
        rm -f "${DISK_FILE}"
        log_success "Resources destroyed."
    else
        log_success "INSTALLATION COMPLETE — VM LEFT RUNNING"
    fi
    log_success "============================================="
    log_success " VM Name    : ${VM_NAME}"
    log_success " VM IP      : ${VM_GUEST_IP}"
    log_success " SSH        : sshpass -p '${SSH_PASS}' ssh ${SSH_USER}@${VM_GUEST_IP}"
    log_success " Remote Dir : ${REMOTE_INSTALLER_DIR}/"
    log_success " Config     : ${remote_config}"
    log_success " Disk       : ${VM_DISK_PATH}"
    log_success " Boot Mode  : ${VM_BOOT_MODE}"
    print_display_info
    log_success " Logs       : /var/log/voidful.log (on VM)"
    log_success "============================================="
    echo ""
    log_info "To stop the VM manually:"
    log_info "  virsh destroy ${VM_NAME}"
    log_info "  virsh undefine ${VM_NAME}"
    echo ""
    if [[ "${BOOT_VERIFY_FAILED}" == "1" ]]; then
        log_error "TEST FAILED: boot verification failed (exit 1)"
        return 1
    fi
    if [[ "${VERIFY_BOOT}" == "true" ]]; then
        log_success "TEST PASSED (install + boot verification)"
    else
        log_success "TEST PASSED (install; boot verification skipped)"
    fi
    return 0
}

main "$@"
