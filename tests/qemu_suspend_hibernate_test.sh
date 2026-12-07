#!/usr/bin/env bash
set -euo pipefail

# qemu_suspend_hibernate_test.sh — E2E test for S3 (suspend) + S4 (hibernate)
# on an ALREADY-INSTALLED system (see docs/post_install.md, known issues;
# docs/e2e_boot_test.md section 3).
#
# This test never touches the ISO or the VM's root disk. It operates on
# the existing `voidful-test` domain left behind by
# tests/qemu_boot_test.sh (docs/e2e_boot_test.md, section 2). The VM
# CONFIG stage may power the domain off and redefine its XML
# (`virsh define` with the working-VM blocks — a configuration change,
# not a VM recreation; the domain's own on_poweroff=destroy policy
# undefines it after the graceful shutdown and the corrected define
# restores it).
#
# Prerequisites:
#   - tests/qemu_boot_test.sh completed: domain `voidful-test` exists, is
#     RUNNING, and the installed system is reachable over SSH with the
#     config credentials (default: user / changeme).
#   - Host: libvirt (virsh), sshpass, ping, ip; run as ROOT or a user
#     with the libvirt system connection (e.g. a libvirt-group member).
#
# What it does:
#   Preflight:
#     - domain is running; guest IP detected (live-ARP, see vm.sh)
#     - installed-system proof: `anon` user absent (live-ISO user removed by
#       the installer), root not a loop/squash mount, ssh auth works, swap
#       active, `sv` available
#   VM CONFIG:
#     - idempotently ensure the domain XML carries the working-VM blocks
#       (docs/e2e_boot_test.md section 3, known issue 3): <pm>
#       suspend-to-mem/disk enabled='yes', <watchdog model='itco'
#       action='none'/>, a qxl video model — the boot-test VM is created
#       with <pm> enabled='no' + action='reset' + no explicit video, the
#       configuration that hangs the S3 transition; the stage also strips
#       the <os> firmware attribute (libvirt 12.7.0 refuses to define
#       <suspend-to-disk enabled='yes'/> with it on this host — see the
#       function comment); the blocks take effect on the next QEMU start,
#       so a running domain is powered off, the XML corrected and defined,
#       and the domain started again (no-op when the blocks already match)
#   Pre-cycle:
#     - record baselines (uptime, boot-id, runit state set, swap usage,
#       dmesg "PM: Image not found" count)
#     - apply post_install/suspend_hibernate via post_install.sh (standalone
#       mode, direct execution as root in a guest scratch dir): creates the
#       one-shot /etc/sv/suspend + /etc/sv/hibernate services and sets
#       resume= in grub
#     - reboot (cold boot; with resume= set the kernel logs exactly one
#       "PM: Image not found") and verify: fresh uptime, new boot-id,
#       INN count == baseline+1, one-shot services present (hard), swap
#       active
#   Per cycle (--cycles, default 5):
#     S3 (NOT gating; on the unconfigured test VM the S3 hang is a known,
#     expected outcome - docs/e2e_boot_test.md section 3, known issue 3;
#     the VM CONFIG stage applies the working-VM blocks, so on a fixed
#     VM the S3 cycle is expected to pass):
#       - marker file + pre-uptime; `sv once suspend` (detached)
#       - expect domstate `paused` within 120s; on timeout: documented S3
#         hang -> system_reset + start (cold boot, expected INN +1), S3
#         counted as a failure
#       - checks: uptime continuity (no reset, bounded by wall clock),
#         marker intact, runit state set unchanged
#     S4 (gating):
#       - marker + pre-uptime; sentinel loop started (base64 into
#         /tmp/s4_hb.sh, PID file); `sv once hibernate` (detached)
#       - expect domstate `shut off` within 600s (image write; ~5s in
#         practice); on timeout: write stall -> guest still up, wait
#         for sshd (reset as last resort), cycle FAILS
#       - `virsh start` (kernel resumes from the swap image, resume= set by
#         the task)
#       - checks (all must hold): sentinel alive + /tmp/s4_hb fresh
#         (<15s old — primary resume proof; immune to the post-resume
#         self-reboot, known issue 1), uptime continuity (secondary),
#         marker intact, runit state set unchanged, swap usage 0B
#         (the dmesg hibernation lines do NOT survive a successful
#         resume on this kernel — the ring buffer is overwritten with
#         the pre-hibernate image contents; verified on 7 true resumes)
#
# Usage:
#   ./qemu_suspend_hibernate_test.sh [OPTIONS]
#
#   --user LOGIN     installed-system user (default: user)
#   --pass PASS      installed-system password (default: changeme)
#   --cycles N       number of S3+S4 cycles (default: 5)
#   --reboot-only    preflight + pre-cycle only (baseline, task application,
#                    reboot, sanity), then exit 0
#   -h, --help       show this help
#
# Exit codes:
#   0 = all S4 criteria passed for all cycles
#   1 = preflight or pre-cycle failure (or the environment is broken)
#   2 = one or more S4 criteria failed
#   (S3 failures are reported in the summary but never set the exit code.)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

source "${PROJECT_DIR}/lib/logging.sh"
source "${SCRIPT_DIR}/vm.sh"

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------
VM_NAME="voidful-test"
VIRSH_URI="qemu:///system"
TEST_USER="${TEST_USER:-user}"
TEST_PASS="${TEST_PASS:-changeme}"
CYCLES=5
REBOOT_ONLY=false
UPTIME_MAX=600

GUEST_IP=""
BASE_SV_STATE=""
S3_FAILS=0
CYCLE_FAIL=0

# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

E2E S3 (suspend) + S4 (hibernate) test on the installed VM. First applies
the VM CONFIG stage (idempotent: ensures the domain XML carries the
working-VM blocks — pm enabled, watchdog action=none, qxl video — and
strips the <os> firmware attribute (libvirt 12.7.0 + this host's EDK2
descriptor, see docs/e2e_boot_test.md section 3); powering the domain off,
redefining its XML, and starting it again when they are missing). Requires
the VM left behind by
tests/qemu_boot_test.sh (docs/e2e_boot_test.md, section 2); never
touches the ISO or the VM's root disk.

Options:
  --user LOGIN     installed-system user (default: ${TEST_USER})
  --pass PASS      installed-system password (default: changeme)
  --cycles N       S3+S4 cycles to run (default: 5)
  --reboot-only    preflight + pre-cycle only (baseline, task application,
                   reboot, sanity), then exit 0
  -h, --help       show this help

Exit codes: 0 = all S4 criteria passed; 1 = preflight/pre-cycle failure;
2 = one or more S4 criteria failed. S3 failures are reported but not
gating (docs/e2e_boot_test.md section 3, known issue 3: the S3 hang is
an expected outcome on an unconfigured test VM).
EOF
}

parse_args() {
    while (( $# > 0 )); do
        case "$1" in
            --user)        TEST_USER="${2:?--user requires a value}"; shift 2 ;;
            --pass)        TEST_PASS="${2:?--pass requires a value}"; shift 2 ;;
            --cycles)      CYCLES="${2:?--cycles requires a value}"; shift 2 ;;
            --reboot-only) REBOOT_ONLY=true; shift ;;
            -h|--help)     usage; exit 0 ;;
            *) log_error "Unknown option: $1"; usage; exit 1 ;;
        esac
    done
    if ! [[ "${CYCLES}" =~ ^[0-9]+$ ]] || (( CYCLES < 1 )); then
        log_error "--cycles must be a positive integer (got: ${CYCLES})"
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# Guest helpers
# ---------------------------------------------------------------------------
SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5)

# guest_cmd <command> — run a non-privileged command in the guest.
guest_cmd() {
    sshpass -p "${TEST_PASS}" ssh "${SSH_OPTS[@]}" "${TEST_USER}@${GUEST_IP}" "$1" 2>/dev/null
}

# guest_sudo <command> — run a command in the guest via password-fed sudo.
# The command is embedded single-quoted on the remote side: it must NOT
# contain single quotes (double quotes are fine).
guest_sudo() {
    local cmd="$1"
    sshpass -p "${TEST_PASS}" ssh "${SSH_OPTS[@]}" "${TEST_USER}@${GUEST_IP}" \
        "printf '%s\n' '${TEST_PASS}' | sudo -S -p '' bash -c '${cmd}'" 2>/dev/null
}

# guest_sudo_bg <command> — like guest_sudo, but the command is detached
# (nohup + background) inside the guest, so the ssh call returns before
# the (potentially blocking) S3/S4 action completes.
guest_sudo_bg() {
    local cmd="$1"
    sshpass -p "${TEST_PASS}" ssh "${SSH_OPTS[@]}" "${TEST_USER}@${GUEST_IP}" \
        "printf '%s\n' '${TEST_PASS}' | sudo -S -p '' bash -c \"nohup bash -c '${cmd}' >/dev/null 2>&1 &\"" 2>/dev/null
}

# wait_for_domstate <vm> <states-pipe-separated> <timeout-seconds>
# Poll domstate every 5s; match on the full state line (libvirt prints
# `shut off` with a space).
wait_for_domstate() {
    local vm="$1" states="$2" budget="${3:-120}"
    local waited=0 state
    state=$(virsh --connect "${VIRSH_URI}" domstate "${vm}" 2>/dev/null || true)
    while (( waited <= budget )); do
        case "|${states}|" in
            *"|${state}|"*)
                return 0
                ;;
        esac
        sleep 5
        waited=$((waited + 5))
        state=$(virsh --connect "${VIRSH_URI}" domstate "${vm}" 2>/dev/null || true)
    done
    log_info "VM ${vm} did not reach state '${states}' within ${budget}s (last: ${state:-unknown})"
    return 1
}

# power_on_vm — bring the domain up without losing state: `paused` is a
# host-paused guest (resume), `pmsuspended` is a guest-initiated S3
# (dompmwakeup; `virsh resume` is rejected on pmsuspended — "Requested
# operation is not valid: domain is pmsuspended"), `shut off|shut down`
# is an S4 image (start).
# QEMU 8.2.1 quirk: a guest S3 can leave the QEMU runstate at
# `paused (prelaunch)` while libvirt still reports `pmsuspended`;
# `dompmwakeup` then fails ("guest is not in suspended state") and the
# wake must go through the monitor `cont` (empirically resumes the S3
# guest — uptime stays continuous, no cold boot).
power_on_vm() {
    local state
    state=$(virsh --connect "${VIRSH_URI}" domstate "${VM_NAME}" 2>/dev/null || true)
    case "${state}" in
        running)
            return 0
            ;;
        paused)
            log_info "VM paused; resuming (S3 resume)"
            virsh --connect "${VIRSH_URI}" resume "${VM_NAME}" >/dev/null
            ;;
        pmsuspended)
            log_info "VM pmsuspended (guest-initiated S3); waking via dompmwakeup"
            if ! virsh --connect "${VIRSH_URI}" dompmwakeup "${VM_NAME}" >/dev/null; then
                log_warn "dompmwakeup failed (QEMU guest state is not 'suspended'); waking via monitor 'cont'"
                virsh --connect "${VIRSH_URI}" qemu-monitor-command "${VM_NAME}" --hmp cont >/dev/null
            fi
            ;;
        "shut off" | "shut down")
            log_info "VM off; starting (S4 resume from swap image)"
            virsh --connect "${VIRSH_URI}" start "${VM_NAME}" >/dev/null
            ;;
        *)
            log_warn "Unexpected VM state '${state:-unknown}'; attempting virsh start"
            virsh --connect "${VIRSH_URI}" start "${VM_NAME}" >/dev/null || true
            ;;
    esac
}

# wait_for_guest_ssh [timeout-seconds] (default 900) — detect IP + wait
# for sshd. One-shot IP detection (get_vm_ip spams log_error per attempt,
# so _detect_guest_ip is used directly).
wait_for_guest_ssh() {
    local budget="${1:-900}"
    local waited=0
    while (( waited <= budget )); do
        GUEST_IP="$(_detect_guest_ip || true)"
        if [[ -n "${GUEST_IP}" ]] && timeout 10 sshpass -p "${TEST_PASS}" ssh "${SSH_OPTS[@]}" "${TEST_USER}@${GUEST_IP}" 'whoami' >/dev/null 2>&1; then
            log_success "Guest reachable: ${TEST_USER}@${GUEST_IP}"
            return 0
        fi
        sleep 5
        waited=$((waited + 5))
    done
    log_error "Guest not reachable after ${budget}s"
    return 1
}

# ensure_guest_up [timeout-seconds] — wait for sshd; if the domain is off,
# start it and wait again. Fails only when the guest stays unreachable.
ensure_guest_up() {
    local budget="${1:-300}"
    wait_for_guest_ssh "${budget}" && return 0
    local state
    state=$(virsh --connect "${VIRSH_URI}" domstate "${VM_NAME}" 2>/dev/null || true)
    if [[ "${state}" == "shut off" || "${state}" == "shut down" ]]; then
        log_warn "Guest unreachable; VM is '${state}'; starting it"
        virsh --connect "${VIRSH_URI}" start "${VM_NAME}" >/dev/null 2>&1 || true
        wait_for_guest_ssh "${budget}" && return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# State readers
# ---------------------------------------------------------------------------
get_uptime() {
    guest_cmd 'head -1 /proc/uptime | cut -d" " -f1'
}

get_boot_id() {
    guest_cmd 'head -1 /proc/sys/kernel/random/boot_id'
}

# get_inn_count — number of "PM: Image not found" lines in dmesg. grep -c
# prints 0 AND exits 1 when there is no match, hence `|| true`.
get_inn_count() {
    guest_sudo "dmesg | grep -ci \"PM: Image not found\"" || true
}

# sv_state_set — normalized set of runit service states (one line per
# service in /var/service; timestamps and pids stripped so the set is
# stable across S3/S4 resume). The one-shot services live in
# /etc/runit/runsvdir/default (not /var/service), so they do not appear
# here — their presence is checked separately.
sv_state_set() {
    # Expansion of $d happens on the remote side.
    # shellcheck disable=SC2016
    guest_sudo 'for d in /var/service/*/; do sv status "$d" 2>/dev/null || true; done | sed -E "s/[0-9]+[smhd]//g; s/ *(pid [0-9]+)//g; s/[[:space:]]+/ /g" | sort'
}

# get_swap_used — USED column of `swapon` (0B when swap is idle).
# `--output=USED` is immune to column reordering; the `cut -f4` fallback
# uses the standard column order NAME TYPE SIZE USED PRIO.
# (The old `awk $NF` returned the PRIO column: '-2' instead of '0B'.)
get_swap_used() {
    # $(...) and $u are expanded on the guest side: the remote text is
    # single-quoted by the guest login shell, so bare $ survives to the
    # inner (root) bash.
    # shellcheck disable=SC2016
    guest_sudo 'u=$(swapon --output=USED --noheadings 2>/dev/null | head -1); if [ -n "$u" ]; then echo "$u"; else swapon --show --noheadings | head -1 | cut -d" " -f4; fi'
}

# uptime_continuity <pre> <post> <wall-seconds>
# S3/S4 invariant: the guest uptime did not reset (post >= pre - 1s slack,
# the key discriminator vs a cold boot) and did not advance faster than
# wall time + 120s of slack.
uptime_continuity() {
    awk -v a="$1" -v b="$2" -v g="$3" 'BEGIN { exit !(b + 1 >= a && b - a <= g + 120) }'
}

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
preflight() {
    log_info "========================================="
    log_info " PREFLIGHT"
    log_info "========================================="

    local tool
    for tool in virsh sshpass ping ip; do
        if ! command -v "${tool}" >/dev/null; then
            log_error "Host tool '${tool}' not found."
            exit 1
        fi
    done

    # 1. Domain exists and is running (this also verifies virsh access:
    #    root, or a user with the libvirt system connection, e.g. a
    #    libvirt-group member).
    local state
    if ! state=$(virsh --connect "${VIRSH_URI}" domstate "${VM_NAME}" 2>/dev/null); then
        log_error "Domain '${VM_NAME}' not found. Run tests/qemu_boot_test.sh first (docs/e2e_boot_test.md, section 2)."
        exit 1
    fi
    if [[ "${state}" != "running" ]]; then
        log_error "Domain '${VM_NAME}' is '${state}' (expected 'running'). Start it: virsh start ${VM_NAME}"
        exit 1
    fi

    # 2. Guest IP (live-ARP match).
    GUEST_IP="$(_detect_guest_ip || true)"
    if [[ -z "${GUEST_IP}" ]]; then
        log_error "Could not detect the guest IP (live-ARP match failed)."
        exit 1
    fi
    log_info "Guest IP: ${GUEST_IP}"

    # 3. Installed-system proof: the live-ISO `anon` user was removed by
    #    the installer; root is a real disk (not the live ISO squashfs).
    if guest_cmd 'getent passwd anon >/dev/null 2>&1'; then
        log_error "The 'anon' user still exists — this is the live-ISO session, not the installed system. Run tests/qemu_boot_test.sh first."
        exit 1
    fi
    local rootsrc
    rootsrc="$(guest_cmd 'findmnt -no SOURCE /' || true)"
    if [[ "${rootsrc}" == *loop* || "${rootsrc}" == *squash* ]]; then
        log_error "Root is '${rootsrc}' (live-ISO squashfs), not the installed system."
        exit 1
    fi

    # 4. Swap is active (S4 writes the hibernation image to swap).
    if [[ -z "$(guest_sudo 'swapon --show --noheadings' || true)" ]]; then
        log_error "No active swap in the guest; S4 (hibernate to swap) cannot work."
        exit 1
    fi

    # 5. One-shot services: SOFT pre-check — on a fresh install
    #    /etc/sv/suspend does not exist yet (the pre-cycle applies the
    #    task); only a missing `sv` is a hard failure.
    if ! guest_sudo 'command -v sv >/dev/null'; then
        log_error "sv (runit) is missing in the guest."
        exit 1
    fi
    local svc svc_state
    for svc in suspend hibernate; do
        svc_state="$(guest_sudo "sv status /etc/sv/${svc}" || true)"
        if [[ -z "${svc_state}" ]]; then
            log_warn "Service /etc/sv/${svc} not present yet (the pre-cycle applies the suspend_hibernate task)"
        else
            log_info "Service /etc/sv/${svc}: ${svc_state}"
        fi
    done
    log_success "Preflight passed"
}

# ---------------------------------------------------------------------------
# VM CONFIG — idempotently apply the known-working-VM blocks to the domain
# XML
# ---------------------------------------------------------------------------
# The boot-test VM is created with <pm> suspend-to-mem/disk enabled='no',
# an itco watchdog action='reset', and no explicit <video> — the
# configuration that hangs the S3 transition (docs/e2e_boot_test.md
# section 3, known issue 3). The known-working VM (the user's VM) has the
# same q35 + OVMF pflash base plus: <pm> both enabled='yes',
# <watchdog model='itco' action='none'/>, and a qxl video model. Those
# blocks take effect at QEMU process start, so a running domain is powered
# off first (the domain's own on_poweroff=destroy policy may undefine it
# after the graceful shutdown; the `virsh define` below restores it), the
# XML is corrected, defined, and the domain is started again. A no-op when
# the blocks already match (idempotent).
#
# libvirt 12.7.0 pitfall (worked around by the transform below): with
# <os firmware='efi'> present, `virsh define` requires the domain to match
# a firmware descriptor (auto-selection), and this host's descriptor
# (/usr/share/qemu/firmware/50-edk2-x86_64-secure.json) advertises
# acpi-s3 but NOT acpi-s4 — so defining with <suspend-to-disk
# enabled='yes'/> fails with "Unable to find 'efi' firmware that is
# compatible with the current configuration". The stage therefore also
# strips the firmware attribute + the <firmware> feature section from
# <os>: the explicit pflash <loader>/<nvram> keep the QEMU launch
# identical (libvirt falls back to the legacy/custom firmware path, no
# error). S4 is unaffected: the test triggers the hibernate guest-side
# (sysfs); the XML pm flag does not gate the guest's ACPI S4 (S4 passed
# 5/5 with the flag 'no' in the pre-config E2E run).
ensure_vm_config() {
    log_info "========================================="
    log_info " VM CONFIG (pm / watchdog / video)"
    log_info "========================================="

    local xml_file
    xml_file="$(mktemp)"
    # --inactive = the persistent (definable) XML; valid even while the
    # domain is running (no live-only <id>/<resource> bits).
    if ! virsh --connect "${VIRSH_URI}" dumpxml --inactive "${VM_NAME}" >"${xml_file}" 2>/dev/null; then
        log_error "Could not read the persistent domain XML"
        rm -f "${xml_file}"
        exit 1
    fi

    # Which blocks are missing? (libvirt's canonical dumpxml attribute
    # quoting is single quotes.)
    local need_pm=0 need_wd=0 need_vid=0
    if ! grep -q "suspend-to-mem enabled='yes'" "${xml_file}" \
        || ! grep -q "suspend-to-disk enabled='yes'" "${xml_file}"; then
        need_pm=1
    fi
    if ! grep -q "model='itco' action='none'" "${xml_file}"; then
        need_wd=1
    fi
    if ! grep -q "type='qxl'" "${xml_file}"; then
        need_vid=1
    fi

    if (( need_pm == 0 && need_wd == 0 && need_vid == 0 )); then
        log_success "VM config already OK (pm enabled, watchdog action=none, qxl video) — no change"
        rm -f "${xml_file}"
        return 0
    fi
    log_info "VM config: applying working-VM blocks (pm=${need_pm}, watchdog=${need_wd}, video=${need_vid}) + stripping the <os> firmware attribute"

    # 1. Power the running domain off (the blocks take effect on the next
    #    QEMU start; a `virsh define` on a running domain only updates the
    #    persistent config and the running QEMU does not reload it).
    local state was_up=0
    state="$(virsh --connect "${VIRSH_URI}" domstate "${VM_NAME}" 2>/dev/null || true)"
    if [[ "${state}" == "running" || "${state}" == "paused" ]]; then
        was_up=1
        log_info "Powering off the domain"
        virsh --connect "${VIRSH_URI}" shutdown "${VM_NAME}" >/dev/null 2>&1 || true
        wait_for_domstate "${VM_NAME}" "shut off|shut down" 90 || true
        state="$(virsh --connect "${VIRSH_URI}" domstate "${VM_NAME}" 2>/dev/null || true)"
        if [[ -n "${state}" && "${state}" != "shut off" && "${state}" != "shut down" ]]; then
            log_warn "Domain not off after 90 s (state: ${state}); destroying (test VM)"
            virsh --connect "${VIRSH_URI}" destroy "${VM_NAME}" >/dev/null 2>&1 || true
        fi
    fi

    # 2. Transform the persistent XML.
    #    (a) <pm> — replace an existing block, or insert one before
    #        </devices>.
    if (( need_pm )); then
        if grep -q '<pm>' "${xml_file}"; then
            awk -v q="'" '
                /<pm>/ && !done {
                    print "    <pm>"
                    print "      <suspend-to-mem enabled=" q "yes" q "/>"
                    print "      <suspend-to-disk enabled=" q "yes" q "/>"
                    print "    </pm>"
                    done = 1
                    skip = 1
                    next
                }
                skip && /<\/pm>/ { skip = 0; next }
                skip { next }
                { print }
            ' "${xml_file}" >"${xml_file}.tmp" && mv "${xml_file}.tmp" "${xml_file}"
        else
            awk -v q="'" '
                /<\/devices>/ && !done {
                    print "    <pm>"
                    print "      <suspend-to-mem enabled=" q "yes" q "/>"
                    print "      <suspend-to-disk enabled=" q "yes" q "/>"
                    print "    </pm>"
                    done = 1
                }
                { print }
            ' "${xml_file}" >"${xml_file}.tmp" && mv "${xml_file}.tmp" "${xml_file}"
        fi
    fi
    #    (b) watchdog — itco action='none' (set an existing one, or insert
    #        one before </devices>).
    if (( need_wd )); then
        if grep -q '<watchdog' "${xml_file}"; then
            sed -i "/<watchdog/s/action='reset'/action='none'/" "${xml_file}"
        else
            awk -v q="'" '
                /<\/devices>/ && !done {
                    print "    <watchdog model=" q "itco" q " action=" q "none" q "/>"
                    done = 1
                }
                { print }
            ' "${xml_file}" >"${xml_file}.tmp" && mv "${xml_file}.tmp" "${xml_file}"
        fi
    fi
    #    (c) video — a qxl model (replace an existing <video> block, or
    #        insert one before </devices>).
    if (( need_vid )); then
        awk -v q="'" '
            function emit_video() {
                print "    <video>"
                print "      <model type=" q "qxl" q " ram=" q "65536" q " vram=" q "65536" q " vgamem=" q "16384" q " heads=" q "1" q " primary=" q "yes" q "/>"
                print "    </video>"
            }
            /<video>/ {
                emit_video()
                seen = 1
                skip = 1
                if (/<\/video>/) skip = 0
                next
            }
            skip && /<\/video>/ { skip = 0; next }
            skip { next }
            /<\/devices>/ && !seen {
                emit_video()
                seen = 1
            }
            { print }
        ' "${xml_file}" >"${xml_file}.tmp" && mv "${xml_file}.tmp" "${xml_file}"
    fi

    #    (d) Strip <os firmware='...'> + the <firmware> feature section
    #        (see the function header: libvirt 12.7.0 refuses to define
    #        <suspend-to-disk enabled='yes'/> while firmware
    #        auto-selection is active on this host; the explicit pflash
    #        <loader>/<nvram> keep the QEMU launch identical).
    sed -i -e "s/<os firmware='[^']*'>/<os>/" \
          -e '/<firmware>/,/<\/firmware>/d' "${xml_file}"

    # 3. Define the corrected XML (restores the domain if the shutdown
    #    undefined it via on_poweroff=destroy).
    if ! virsh --connect "${VIRSH_URI}" define "${xml_file}" >/dev/null; then
        log_error "Failed to define the domain with the working-VM blocks"
        rm -f "${xml_file}"
        exit 1
    fi
    rm -f "${xml_file}"
    log_success "VM config: working-VM blocks defined (pm enabled, watchdog action=none, qxl video; <os> firmware attribute stripped)"

    # 4. Verify the define took effect.
    local verify pat
    verify="$(virsh --connect "${VIRSH_URI}" dumpxml --inactive "${VM_NAME}" 2>/dev/null)"
    for pat in "suspend-to-mem enabled='yes'" "model='itco' action='none'" "type='qxl'"; do
        if ! grep -q "${pat}" <<<"${verify}"; then
            log_error "VM config verify: '${pat}' missing after define"
            exit 1
        fi
    done

    # 5. Bring a previously running (or paused) domain back up.
    if (( was_up )); then
        log_info "Starting the domain"
        virsh --connect "${VIRSH_URI}" start "${VM_NAME}" >/dev/null
        if ! wait_for_guest_ssh 900; then
            log_error "Guest unreachable after the VM CONFIG start; environment broken"
            exit 1
        fi
    fi
}

# ---------------------------------------------------------------------------
# Pre-cycle: baselines, task application, reboot, sanity
# ---------------------------------------------------------------------------
pre_cycle() {
    log_info "========================================="
    log_info " PRE-CYCLE (baseline, task application, reboot)"
    log_info "========================================="

    local base_uptime base_boot_id base_inn
    base_uptime="$(get_uptime)"
    base_boot_id="$(get_boot_id)"
    base_inn="$(get_inn_count)"
    BASE_SV_STATE="$(sv_state_set)"
    log_info "Baseline: uptime=${base_uptime}s boot_id=${base_boot_id:0:8}... inn_count=${base_inn}"

    # Apply the suspend/hibernate task: copy post_install.sh + post_install/
    # into a guest scratch dir (owned by $TEST_USER so scp can write it)
    # and run the task in standalone mode (direct execution as root, no
    # chroot). Creates the one-shot runit services and sets resume= in
    # grub.
    if ! guest_cmd 'mkdir -p /tmp/voidful-s4-test'; then
        log_error "Could not create the guest scratch dir /tmp/voidful-s4-test"
        exit 1
    fi
    # Re-ownership in case a previous run left a root-owned dir there.
    guest_sudo "chown ${TEST_USER} /tmp/voidful-s4-test"
    if ! sshpass -p "${TEST_PASS}" scp -r "${SSH_OPTS[@]}" \
        "${PROJECT_DIR}/post_install.sh" "${PROJECT_DIR}/post_install" \
        "${TEST_USER}@${GUEST_IP}:/tmp/voidful-s4-test/" 2>/dev/null; then
        log_error "Could not copy post_install.sh + post_install/ into the guest"
        exit 1
    fi
    local task_out
    if ! task_out="$(guest_sudo 'cd /tmp/voidful-s4-test && bash post_install.sh suspend_hibernate')"; then
        log_error "The suspend_hibernate task failed: ${task_out}"
        exit 1
    fi
    log_success "Task applied: one-shot /etc/sv/suspend + /etc/sv/hibernate, resume= set in grub"

    # Cold reboot: with resume= now set, the kernel attempts to resume
    # and logs exactly one "PM: Image not found" (no image exists yet);
    # the post-reboot check verifies the count is 1 (dmesg is per-boot).
    guest_sudo 'reboot' || true
    sleep 5
    wait_for_guest_ssh 900

    # Post-reboot sanity (hard):
    local post_uptime post_boot_id inn
    post_uptime="$(get_uptime)"
    post_boot_id="$(get_boot_id)"
    inn="$(get_inn_count)"

    if ! awk -v a="${post_uptime}" -v b="${UPTIME_MAX}" 'BEGIN { exit !(a + 0 > 0 && a + 0 < b) }'; then
        log_error "Post-reboot uptime '${post_uptime}'s is not fresh (expected 0 < uptime < ${UPTIME_MAX}) — the VM did not reboot."
        exit 1
    fi
    if [[ "${post_boot_id}" == "${base_boot_id}" ]]; then
        log_error "boot_id unchanged after the reboot — the VM did not reboot."
        exit 1
    fi
    # dmesg is per-boot: after a cold boot with resume= in grub, the
    # kernel attempts resume exactly once and finds no image.
    if [[ "${inn}" != "1" ]]; then
        log_error "dmesg 'PM: Image not found' count is '${inn}' (expected exactly 1) — 0: this cold boot did not attempt resume (resume= not effective); >1: spurious extra attempts."
        exit 1
    fi
    # One-shot services exist and are wired into runsvdir (hard).
    if ! guest_sudo 'test -x /etc/sv/suspend/run -a -x /etc/sv/hibernate/run -a -e /etc/runit/runsvdir/default/suspend -a -e /etc/runit/runsvdir/default/hibernate'; then
        log_error "One-shot services missing after the task (run script or runsvdir symlink)."
        exit 1
    fi
    if [[ -z "$(guest_sudo 'swapon --show --noheadings' || true)" ]]; then
        log_error "Swap is not active after the reboot."
        exit 1
    fi
    log_success "Pre-cycle sanity passed (fresh uptime ${post_uptime}s, new boot_id, ${inn}x Image-not-found, one-shot services, swap active)"
}

# ---------------------------------------------------------------------------
# Per-cycle S3 + S4
# ---------------------------------------------------------------------------
run_cycle() {
    local n="$1"
    log_info "========================================="
    log_info " CYCLE ${n}/${CYCLES}"
    log_info "========================================="

    # (a) Marker: written to /tmp (a regular directory on the installed
    #     system). It must be intact after a real S3/S4 resume; it also
    #     survives a cold boot, so the resume proof is carried by the
    #     uptime-continuity + dmesg checks — the marker is a sanity check.
    guest_cmd 'date -u +%s > /tmp/s4_marker'
    local marker
    marker="$(guest_cmd 'cat /tmp/s4_marker')"

    # (b) S3 (not gating — on the unconfigured test VM the S3 hang is a
    #     known, expected outcome; docs/e2e_boot_test.md section 3, known
    #     issue 3. The VM CONFIG stage applies the working-VM blocks, so
    #     on a fixed VM this is expected to pass).
    local pre_u t0 t1
    pre_u="$(get_uptime)"
    t0="$(date +%s)"
    guest_sudo_bg 'sv once suspend'
    if wait_for_domstate "${VM_NAME}" "paused|pmsuspended" 120; then
        t1="$(date +%s)"
        log_info "S3: domain suspended in $((t1 - t0))s"
        # `paused` domain: resume it; `pmsuspended` (guest S3): dompmwakeup,
        # with the monitor 'cont' fallback (see power_on_vm). Then wait
        # for sshd.
        power_on_vm
        if ! ensure_guest_up 300; then
            log_error "Guest unreachable after the S3 resume; environment broken"
            exit 1
        fi
        # S3 checks (non-gating): uptime continuity, marker, state set.
        local post_u state_after
        post_u="$(get_uptime)"
        local s3_ok=1
        if ! uptime_continuity "${pre_u}" "${post_u}" $(( $(date +%s) - t0 )); then
            log_error "S3 check failed: uptime continuity (pre=${pre_u}s, post=${post_u}s) — the guest cold-booted instead of resuming"
            s3_ok=0
        fi
        if [[ "$(guest_cmd 'cat /tmp/s4_marker' || true)" != "${marker}" ]]; then
            log_error "S3 check failed: /tmp/s4_marker lost or changed (marker='${marker}')"
            s3_ok=0
        fi
        state_after="$(sv_state_set)"
        if [[ "${state_after}" != "${BASE_SV_STATE}" ]]; then
            log_error "S3 check failed: runit service state set changed after resume"
            s3_ok=0
        fi
        if (( s3_ok == 0 )); then
            S3_FAILS=$((S3_FAILS + 1))
            log_error "S3 ${n}/${CYCLES}: FAILED (non-gating; docs/e2e_boot_test.md section 3)"
        else
            log_success "S3 ${n}/${CYCLES}: passed (uptime continuous, marker intact, services unchanged)"
        fi
    else
        # S3 hang (docs/e2e_boot_test.md section 3, known issue 3 on an
        # unconfigured test VM): the domain never reaches the suspended
        # state. Recover with a hard reset (cold boot) and count the S3
        # cycle as failed.
        log_warn "S3 ${n}/${CYCLES}: hang — domain did not suspend within 120s; recovering with a hard reset"
        virsh --connect "${VIRSH_URI}" qemu-monitor-command "${VM_NAME}" --hmp "system_reset" >/dev/null 2>&1 || true
        sleep 10
        virsh --connect "${VIRSH_URI}" start "${VM_NAME}" >/dev/null 2>&1 || true
        ensure_guest_up 900 || { log_error "Guest unreachable after the S3 recovery reset; environment broken"; exit 1; }
        S3_FAILS=$((S3_FAILS + 1))
    fi

    # (d) S4 (gating).
    pre_u="$(get_uptime)"
    t0="$(date +%s)"
    # (d-1) Start the resume sentinel: a background loop writing
    #      /tmp/s4_hb every second (base64 avoids the guest_sudo
    #      quoting layers; the PID file records the loop's own PID).
    #      Hibernation freezes it; a true resume revives it (process
    #      alive, file fresh) — the race-proof resume proof, immune to
    #      the post-resume self-reboot (known issue 1). A cold boot
    #      leaves it dead and the file stale.
    local sentinel_b64
    sentinel_b64="$(printf '%s\n' '#!/bin/sh' 'echo $$ > /tmp/s4_hb_pid' 'while :; do date +%s > /tmp/s4_hb; sleep 1; done' | base64 -w0)"
    if ! guest_sudo "echo ${sentinel_b64} | base64 -d > /tmp/s4_hb.sh && chmod 755 /tmp/s4_hb.sh; kill \$(cat /tmp/s4_hb_pid 2>/dev/null) 2>/dev/null; nohup /tmp/s4_hb.sh >/dev/null 2>&1 & sleep 1"; then
        log_error "Could not start the S4 sentinel"
        exit 1
    fi
    guest_sudo_bg 'sv once hibernate'
    if wait_for_domstate "${VM_NAME}" "shut off" 600; then
        t1="$(date +%s)"
        log_info "S4: domain powered off (image written to swap) in $((t1 - t0))s"
        virsh --connect "${VIRSH_URI}" start "${VM_NAME}" >/dev/null
        if ! ensure_guest_up 900; then
            log_error "Guest unreachable after the S4 resume boot; environment broken"
            exit 1
        fi
        # (f) S4 checks — all five must hold.
        local post_u state_after
        post_u="$(get_uptime)"
        local s4_fail=0
        # Uptime continuity (secondary — the sentinel below is primary:
        # with a small pre_u, a fast cold boot's post_u can also pass
        # this check; the sentinel cannot).
        if ! uptime_continuity "${pre_u}" "${post_u}" $((t1 - t0)); then
            log_error "S4 check failed: uptime continuity (pre=${pre_u}s, post=${post_u}s) — the guest cold-booted instead of resuming from the image"
            s4_fail=1
        fi
        if [[ "$(guest_cmd 'cat /tmp/s4_marker' || true)" != "${marker}" ]]; then
            log_error "S4 check failed: /tmp/s4_marker lost or changed (marker='${marker}')"
            s4_fail=1
        fi
        # Sentinel — the primary resume proof (see (d-1)). Three 5s
        # retries: after a true resume the frozen loop needs a moment
        # for its first post-resume write to land (the guest clock has
        # just jumped forward, so the pre-hibernate write is stale by
        # the elapsed hibernation time). The dmesg-based proof was
        # removed: on this kernel the resume lines are printed before
        # the image restore overwrites the ring buffer with the
        # pre-hibernate contents, so a successful resume leaves no
        # 'resuming from' / 'freeing hibernation memory' line
        # (verified on 7 true resumes), while a cold boot's 'Image not
        # found' survives — the check could only ever see failures.
        local s4_sentinel=0 i
        for (( i = 1; i <= 3; i++ )); do
            if guest_sudo "pid=\$(cat /tmp/s4_hb_pid 2>/dev/null); [ -n \"\$pid\" ] && kill -0 \"\$pid\" 2>/dev/null && [ \$(( \$(date +%s) - \$(stat -c %Y /tmp/s4_hb 2>/dev/null || echo 0) )) -lt 15 ]"; then
                s4_sentinel=1
                break
            fi
            sleep 5
        done
        if (( s4_sentinel == 0 )); then
            log_error "S4 check failed: sentinel dead or stale (needs the process alive AND a /tmp/s4_hb write <15s old) — the guest cold-booted instead of resuming from the image"
            s4_fail=1
        fi
        state_after="$(sv_state_set)"
        if [[ "${state_after}" != "${BASE_SV_STATE}" ]]; then
            log_error "S4 check failed: runit service state set changed after resume"
            s4_fail=1
        fi
        local swap_used
        swap_used="$(get_swap_used || true)"
        if [[ "${swap_used}" != "0B" ]]; then
            log_error "S4 check failed: swap usage after resume is '${swap_used:-unknown}' (expected 0B)"
            s4_fail=1
        fi
        if (( s4_fail == 1 )); then
            CYCLE_FAIL=1
            log_error "S4 ${n}/${CYCLES}: FAILED"
        else
            log_success "S4 ${n}/${CYCLES}: passed (sentinel alive + fresh, uptime continuous, marker, services, swap 0B)"
        fi
    else
        # S4 write timeout: the domain never reached `shut off` (the
        # image write completes in ~5s in practice; a stall would leave
        # the guest running with the write stuck). Wait for sshd
        # (reset as a last resort).
        log_error "S4 ${n}/${CYCLES}: write timeout — domain did not power off within 600s; cycle FAILS"
        if ! ensure_guest_up 300; then
            log_warn "Guest unreachable after the S4 stall; resetting"
            virsh --connect "${VIRSH_URI}" qemu-monitor-command "${VM_NAME}" --hmp "system_reset" >/dev/null 2>&1 || true
            sleep 10
            virsh --connect "${VIRSH_URI}" start "${VM_NAME}" >/dev/null 2>&1 || true
            ensure_guest_up 900 || { log_error "Guest unreachable after the S4 recovery reset; environment broken"; exit 1; }
        fi
        CYCLE_FAIL=1
    fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    parse_args "$@"
    log_info "S3/S4 test: user=${TEST_USER} cycles=${CYCLES} reboot_only=${REBOOT_ONLY}"
    preflight
    ensure_vm_config
    pre_cycle
    if [[ "${REBOOT_ONLY}" == "true" ]]; then
        log_success "Reboot-only run completed (baseline + task + reboot + sanity)."
        exit 0
    fi
    local n
    for (( n = 1; n <= CYCLES; n++ )); do
        run_cycle "${n}"
    done
    log_info "========================================="
    log_info " SUMMARY"
    log_info "========================================="
    log_info "Cycles: ${CYCLES} | S4 failed: ${CYCLE_FAIL} | S3 failed (non-gating): ${S3_FAILS}"
    if (( CYCLE_FAIL == 1 )); then
        log_error "RESULT: FAIL — one or more S4 criteria failed"
        exit 2
    fi
    log_success "RESULT: PASS — all S4 criteria passed for all ${CYCLES} cycles"
    exit 0
}

main "$@"
