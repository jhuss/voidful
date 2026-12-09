#!/usr/bin/env bash
set -euo pipefail
# shellcheck disable=SC2154  # shared state (VM_NAME, FIRMWARE, CONSOLE_*, LUKS_PASSPHRASE, VIRSH_URI) is provided by the sourcing harness or the standalone test
# vm.sh - VM lifecycle + console-protocol + IP-detection helpers shared
# between tests/qemu_boot_test.sh (the e2e boot harness) and
# tests/qemu_suspend_hibernate_test.sh (the S3/S4 E2E test).
#
# Sourced, never executed directly. Requires the logging module
# (lib/logging.sh: log_info, log_warn, log_error, log_success) to be
# available. The console_* functions come from tests/vmconsole.sh, which
# qemu_boot_test.sh sources alongside this file (the standalone test does
# not drive the console and therefore does not source it).

# ---------------------------------------------------------------------------
# Guard against multiple sourcing
# ---------------------------------------------------------------------------
if [[ -n "${_VM_SH_LOADED:-}" ]]; then
    # shellcheck disable=SC2317
    return 0 2>/dev/null || true
fi
readonly _VM_SH_LOADED=1

# _wire_serial_tcp
#
# Rewires the VM's serial console to a TCP socket (CONSOLE_HOST:CONSOLE_PORT) that the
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

# _check_console_port_free
#
# Fail early when CONSOLE_PORT is held by another process while the test
# domain is not running: a leftover domain (or any other service) holding the
# port makes the wired serial's `virsh start` fail with an opaque "Address
# already in use", and the live-phase console protocol attaches to the wrong
# VM's serial (a silent decoy — minutes of silence, empty transcript). When
# the domain is already up, the listener may be its own serial — that is
# fine, so the check passes.
#
# Call once at harness startup (after arg parsing), before the flow.
_check_console_port_free() {
    local state
    state=$(virsh --connect "${VIRSH_URI}" domstate "${VM_NAME}" 2>/dev/null || true)
    case "${state}" in
        running|paused|suspended|intrans|pmsuspended)
            # Domain is up: its own QEMU may legitimately hold the port.
            return 0
            ;;
    esac
    if bash -c "exec 3<>/dev/tcp/${CONSOLE_HOST}/${CONSOLE_PORT}" 2>/dev/null; then
        log_error "Console port ${CONSOLE_PORT} is in use by another process (domain ${VM_NAME} is ${state:-not defined}). Free the port or set CONSOLE_PORT to a free port and retry."
        return 1
    fi
    return 0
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
# In BOTH passphrase-only and keyfile (combined) modes the LUKS device
# prompts once at boot and the feeder answers it with the passphrase: the
# user keyfile is NOT baked into the initramfs (docs/luks.md,
# docs/limitations.md) — it automates the post-install mount only, so it
# does not suppress the boot prompt. Only a system with no LUKS devices
# prompts zero times (the protocol then just wakes the GRUB menu and the
# collector returns without a prompt assertion).
# Sets CONSOLE_JOB_PID (0 if not started).
# ---------------------------------------------------------------------------
_run_console_protocol() {
    CONSOLE_JOB_PID=0
    local luks=0
    # Feed the passphrase whenever LUKS_PASSPHRASE is set — passphrase-only
    # mode AND keyfile (combined) mode. In keyfile mode the user keyfile is
    # NOT baked into the initramfs (docs/luks.md, docs/limitations.md): it
    # automates post-install mount only, so the LUKS device still prompts at
    # boot and the feeder must answer it with the passphrase (a valid slot-0
    # key). The keyfile itself is exercised by the post-install crypttab
    # mount, not by the boot prompt.
    if [[ -n "${LUKS_PASSPHRASE}" ]]; then
        luks=1
    fi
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
    if [[ "${luks}" == "1" ]]; then
        log_info "Console protocol running in background (pid ${CONSOLE_JOB_PID}; transcript ${CONSOLE_TRANSCRIPT}; LUKS passphrase feeder active)"
    else
        log_info "Console protocol running in background (pid ${CONSOLE_JOB_PID}; transcript ${CONSOLE_TRANSCRIPT})"
    fi
}

# Reap the background console protocol and assert the LUKS boot invariants:
# whenever LUKS_PASSPHRASE is set (passphrase-only OR keyfile/combined mode)
# the LUKS device prompts once at boot and the feeder answers it with the
# passphrase — exactly one "Enter passphrase" line must have been observed
# (single-prompt layout invariant; the user keyfile is not in the initramfs,
# so it does NOT suppress the boot prompt, docs/luks.md +
# docs/limitations.md). The keyfile is exercised by the post-install
# crypttab mount, not by the boot. Without LUKS (no passphrase) the protocol
# only wakes GRUB and the collector returns without a prompt assertion. In all
# LUKS modes the transcript must NOT contain "Illegal number" — the dash error
# cryptroot-ask prints when the rd.luks.* cmdline is duplicated (an
# initramfs-baked cmdline on top of the GRUB one; docs/luks.md).
# Returns 1 when the expected prompt count was not observed, or when
# "Illegal number" appears in the transcript.
_collect_console_protocol() {
    local prompt_count=0
    local pid="${CONSOLE_JOB_PID:-0}"
    local keyfile_mode=0
    [[ -n "${LUKS_KEYFILE:-}" ]] && keyfile_mode=1
    local luks=0
    [[ -n "${LUKS_PASSPHRASE}" ]] && luks=1
    if (( pid > 0 )); then
        wait "${pid}" || log_warn "Console protocol exited non-zero (see transcript ${CONSOLE_TRANSCRIPT})"
    fi
    prompt_count=$(grep -c "Enter passphrase" "${CONSOLE_TRANSCRIPT}" 2>/dev/null || true)
    prompt_count="${prompt_count:-0}"
    # Shared failure for all LUKS modes: a duplicated rd.luks.* cmdline makes
    # dash's cryptroot-ask print "Illegal number".
    if grep -q "Illegal number" "${CONSOLE_TRANSCRIPT}" 2>/dev/null; then
        log_error "Console: 'Illegal number' error in the boot transcript (duplicated rd.luks.* cmdline)"
        console_dump_tail 40 || true
        return 1
    fi
    # A LUKS device prompts once at boot in BOTH passphrase-only and
    # keyfile (combined) modes — the user keyfile is not in the initramfs,
    # so it does not suppress the boot prompt (the feeder answers it with
    # the passphrase; the keyfile is exercised by the post-install
    # crypttab mount). Single-prompt layout: exactly one.
    if [[ "${luks}" == "1" ]]; then
        local mode_label
        [[ "${keyfile_mode}" == "1" ]] && mode_label="keyfile (combined)" || mode_label="passphrase-only"
        if [[ "${prompt_count}" -eq 1 ]]; then
            log_success "Console: exactly one LUKS prompt observed, answered (${mode_label}; single-prompt layout confirmed)"
            log_success "Console: no 'Illegal number' errors in the boot transcript"
            return 0
        fi
        log_error "Console: expected exactly one LUKS prompt in ${mode_label} mode, observed ${prompt_count}"
        console_dump_tail 40 || true
        return 1
    fi
    # No LUKS (no passphrase): the protocol only woke the GRUB menu.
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

# cleanup_nvram — remove the domain's OVMF NVRAM files (stale from a
# previous run). destroy_vm() already undefines with --nvram, but if that
# fails (the fallback undefine without --nvram then succeeds), the NVRAM
# files survive and the next virt-install run reuses them: OVMF with
# --boot menu=on halts at the boot menu waiting for F2/F8 input because
# the old boot entries exist. A fresh NVRAM has no entries, so no menu is
# shown and OVMF falls back to the default boot order (empty disk, then
# ISO cdrom).
cleanup_nvram() {
    local stale_nvram
    for stale_nvram in /var/lib/libvirt/qemu/nvram/"${VM_NAME}"*; do
        if [[ -e "${stale_nvram}" ]]; then
            log_info "Removing stale OVMF NVRAM: ${stale_nvram}"
            rm -f "${stale_nvram}"
        fi
    done
}

# _fix_test_vm_watchdog — set action='none' on the iTCO watchdog in the
# PERSISTENT domain config. `virsh define` on a running domain only updates
# the persistent config, so the fix takes effect from the next start/reset —
# no domain restart is needed. QEMU's iTCO watchdog (part of ich9, action
# defaults to reset) reboots the VM 10-70 s after every successful S4 resume;
# with action='none', S4 cycles leave the VM in the resumed state (docs/
# post_install.md, known issue 1 — resolved). UEFI only: the BIOS test VM
# uses i440fx, which has no iTCO.
#
# MUST also be called from verify_boot() after _wire_serial_tcp: the serial
# define dumps the LIVE xml (still action='reset') and, on a running domain,
# overwrites this fix in the persistent config.
_fix_test_vm_watchdog() {
    if [[ "${FIRMWARE}" != "uefi" ]]; then
        return 0
    fi
    local vm_xml wdfixed wdfile
    vm_xml=$(virsh --connect "${VIRSH_URI}" dumpxml "${VM_NAME}" 2>/dev/null) || return 1
    if ! grep -q "<watchdog" <<< "${vm_xml}"; then
        # Element absent: insert before </devices>.
        wdfile=$(mktemp)
        # shellcheck disable=SC2001
        printf '%s\n' "${vm_xml}" | sed 's|</devices>|    <watchdog model="itco" action="none"/>\n  </devices>|' > "${wdfile}"
        if virsh --connect "${VIRSH_URI}" define "${wdfile}"; then
            log_info "Watchdog action=none set on ${VM_NAME} (prevents post-S4-resume self-reboot)"
        else
            log_warn "Could not set watchdog action=none on ${VM_NAME}; S4 cycles may self-reboot after resume"
        fi
        rm -f "${wdfile}"
        return 0
    fi
    if grep -q "<watchdog[^>]*action=.\{0,1\}none" <<< "${vm_xml}"; then
        log_info "Watchdog already action=none on ${VM_NAME}"
        return 0
    fi
    # Element present (virt-install adds it with the default action=reset;
    # dumpxml prints single-quoted attributes). Rewrite the action attribute;
    # add it when the element has no action attribute at all.
    wdfixed=$(sed -E "s|(<watchdog[^>]*[[:space:]])action=['\"][a-zA-Z]+['\"]|\1action='none'|" <<< "${vm_xml}")
    if ! grep -q "<watchdog[^>]*action=" <<< "${wdfixed}"; then
        # No action attribute: add it. Two forms: void (…/> at end of line)
        # and non-void (…> with child elements on following lines). The t
        # branch stops after the void-form match.
        wdfixed=$(sed -E "s|<watchdog([^>]*[^>[:space:]])(/>)\$|<watchdog\1 action='none'\2|; t; s|<watchdog([^>]*[^>[:space:]])>\$|<watchdog\1 action='none'>|" <<< "${wdfixed}")
    fi
    wdfile=$(mktemp)
    printf '%s\n' "${wdfixed}" > "${wdfile}"
    if virsh --connect "${VIRSH_URI}" define "${wdfile}"; then
        log_info "Watchdog action=none set on ${VM_NAME} (prevents post-S4-resume self-reboot)"
    else
        log_warn "Could not set watchdog action=none on ${VM_NAME}; S4 cycles may self-reboot after resume"
    fi
    rm -f "${wdfile}"
}

# Print the guest's live IP, or fail. A lease row's IP is the guest's only
# if the host ARP resolves it to the domain's MAC. The domifaddr MAC column
# is NOT a liveness signal: libvirt fills the domain MAC into a stale lease
# row for the domain's own tap (e.g. right after verify_boot recreates the
# domain reusing the same MAC, the pre-restart lease still sits there and
# may be served to a leftover VM), while the row for the guest's actual
# current lease can show a "-" MAC. Other live VMs on the network have
# their own MACs. A TCP probe to the guest's sshd port populates the host
# ARP entry we then inspect. It is a bash /dev/tcp connect (no
# CAP_NET_RAW needed, unlike ping, which is unavailable on many hosts) and
# confirms sshd is accepting connections — the exact prerequisite for the
# SSH steps that follow.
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
        timeout 3 bash -c "exec 3</dev/tcp/${row_ip}/22" >/dev/null 2>&1 || continue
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
