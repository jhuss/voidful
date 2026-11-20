#!/usr/bin/env bash
set -euo pipefail
# shellcheck disable=SC2034
# vmconsole.sh — serial-over-TCP console driver for the e2e boot harness
#
# Attaches to the VM's QEMU serial port (libvirt <serial type='tcp'>) over
# /dev/tcp and drives the boot sequence: the racing GRUB-vs-LUKS prompt
# protocol (console_boot_luks, LUKS mode), GRUB wakeup (console_grub,
# non-LUKS mode), agetty login. Every byte read is appended to
# CONSOLE_TRANSCRIPT.
#
# Sourced by tests/qemu_boot_test.sh. Requires the logging module (log_info,
# log_warn, log_error, log_success) to be available.

# ---------------------------------------------------------------------------
# Guard against multiple sourcing
# ---------------------------------------------------------------------------
if [[ -n "${_VMCONSOLE_SH_LOADED:-}" ]]; then
    # shellcheck disable=SC2317
    return 0 2>/dev/null || true
fi
readonly _VMCONSOLE_SH_LOADED=1

# ---------------------------------------------------------------------------
# Configuration (set by the harness before use)
# ---------------------------------------------------------------------------

: "${CONSOLE_HOST:=127.0.0.1}"
: "${CONSOLE_PORT:=12750}"
: "${CONSOLE_TRANSCRIPT:=/tmp/voidful-console.log}"

CONSOLE_OPEN=0
CONSOLE_EOF=0
CONSOLE_LUKS_PROMPTS=0
CONSOLE_MATCHED=""

# ---------------------------------------------------------------------------
# Low-level console API
# ---------------------------------------------------------------------------

# Attach to the VM serial port, retrying for up to 60s (1s interval).
# On success: fd 3 open (read+write), transcript truncated, returns 0.
console_open() {
    if (( CONSOLE_OPEN )); then
        log_info "console already attached (port ${CONSOLE_PORT})"
        return 0
    fi
    local waited=0
    log_info "Attaching to VM serial console ${CONSOLE_HOST}:${CONSOLE_PORT} (≤60s)..."
    # No `2>/dev/null` here: a successful `exec` applies its redirections to
    # this subshell for its entire lifetime, so suppressing stderr that way
    # would permanently discard every later `log_*` line (they go to stderr
    # when stdout is not a TTY). A refused connect is logged instead (≤60
    # lines in the worst case) — exactly the diagnostic we want.
    while (( waited < 60 )); do
        if exec 3<>/dev/tcp/"${CONSOLE_HOST}"/"${CONSOLE_PORT}"; then
            CONSOLE_OPEN=1
            : > "${CONSOLE_TRANSCRIPT}"
            log_success "console attached after ${waited}s (transcript: ${CONSOLE_TRANSCRIPT})"
            return 0
        fi
        sleep 1
        waited=$((waited + 1))
    done
    log_error "console_open: could not attach to ${CONSOLE_HOST}:${CONSOLE_PORT} after 60s (port busy or VM not up)"
    return 1
}

# Close fd 3 (idempotent; no error if already closed).
console_close() {
    if (( CONSOLE_OPEN )); then
        exec 3>&- 2>/dev/null || true
        CONSOLE_OPEN=0
    fi
    return 0
}

# Wait (up to <seconds>) for <regex> (ERE) in the incoming serial stream.
# Appends every byte to the transcript, prints a heartbeat at most once per
# 15s, and matches against a rolling ~2000-char window. Returns 0 on match,
# 1 on deadline/EOF without a match. Sets CONSOLE_EOF=1 when the stream ends.
console_wait() {
    local regex="${1}"
    local budget="${2}"
    local line="" rc=0 start="${SECONDS}" last_hb="${SECONDS}" buf=""
    CONSOLE_EOF=0
    if (( CONSOLE_OPEN == 0 )); then
        log_error "console_wait: console not attached; call console_open first"
        return 1
    fi
    log_info "console: waiting for '${regex}' (≤${budget}s)"
    while :; do
        if (( SECONDS - start >= budget )); then
            break
        fi
        line="" rc=0
        if IFS= read -r -t 1 line <&3; then
            rc=0
        else
            rc=$?
            if (( rc > 128 )); then
                # read timeout: `line` holds the partial data so far. Append it
                # (no newline — the rest of the line follows in the next read).
                if [[ -n "${line}" ]]; then
                    printf '%s' "${line}" >> "${CONSOLE_TRANSCRIPT}"
                    buf="${buf}${line}"
                    if (( ${#buf} > 2000 )); then
                        buf="${buf: -2000}"
                    fi
                    # A pattern can complete inside a partial line (e.g. the
                    # dracut prompt has no trailing newline) — match now.
                    if [[ "${buf}" =~ ${regex} ]]; then
                        break
                    fi
                fi
                continue
            fi
            # rc == 1: EOF. Append any final partial, then stop.
            if [[ -n "${line}" ]]; then
                printf '%s' "${line}" >> "${CONSOLE_TRANSCRIPT}"
                buf="${buf}${line}"
                if (( ${#buf} > 2000 )); then
                    buf="${buf: -2000}"
                fi
            fi
            CONSOLE_EOF=1
            break
        fi
        # Full line (rc == 0)
        printf '%s\n' "${line}" >> "${CONSOLE_TRANSCRIPT}"
        buf="${buf}${line}"$'\n'
        if (( ${#buf} > 2000 )); then
            buf="${buf: -2000}"
        fi
        # Match as soon as it appears — do not wait for EOF/budget.
        if [[ "${buf}" =~ ${regex} ]]; then
            break
        fi
        if (( SECONDS - last_hb >= 15 )); then
            last_hb="${SECONDS}"
            log_info "console: waiting for '${regex}' ($((SECONDS - start))s elapsed) | last: '${line: -60}'"
        fi
    done
    if [[ "${buf}" =~ ${regex} ]]; then
        log_info "console: pattern '${regex}' matched after $((SECONDS - start))s"
        return 0
    fi
    log_warn "console: pattern '${regex}' not seen within ${budget}s (EOF: ${CONSOLE_EOF})"
    return 1
}

# Wait (up to <seconds>) for either <regex_a> or <regex_b> (ERE) in the
# incoming stream. Same read/append/heartbeat semantics as console_wait; on
# each iteration both patterns are checked and CONSOLE_MATCHED is set to
# "a" or "b". <regex_b> is checked first: it names the more urgent pattern
# (a live prompt burning the guest's retry budget) and must win when both
# are present in the rolling window — the other can be stale (e.g. the GRUB
# menu already auto-booted past). Returns 0 on either match, 1 on
# deadline/EOF without a match; sets CONSOLE_EOF=1 when the stream ends.
console_wait_first() {
    local regex_a="${1}"
    local regex_b="${2}"
    local budget="${3}"
    local line="" rc=0 start="${SECONDS}" last_hb="${SECONDS}" buf=""
    CONSOLE_EOF=0
    CONSOLE_MATCHED=""
    if (( CONSOLE_OPEN == 0 )); then
        log_error "console_wait_first: console not attached; call console_open first"
        return 1
    fi
    log_info "console: waiting for '${regex_a}' or '${regex_b}' (≤${budget}s)"
    while :; do
        if (( SECONDS - start >= budget )); then
            break
        fi
        line="" rc=0
        if IFS= read -r -t 1 line <&3; then
            rc=0
        else
            rc=$?
            if (( rc > 128 )); then
                # read timeout: `line` holds the partial data so far. Append it
                # (no newline — the rest of the line follows in the next read).
                if [[ -n "${line}" ]]; then
                    printf '%s' "${line}" >> "${CONSOLE_TRANSCRIPT}"
                    buf="${buf}${line}"
                    if (( ${#buf} > 2000 )); then
                        buf="${buf: -2000}"
                    fi
                    # A pattern can complete inside a partial line (e.g. the
                    # dracut prompt has no trailing newline) — match now.
                    if [[ "${buf}" =~ ${regex_b} ]]; then
                        CONSOLE_MATCHED="b"
                        break
                    fi
                    if [[ "${buf}" =~ ${regex_a} ]]; then
                        CONSOLE_MATCHED="a"
                        break
                    fi
                fi
                continue
            fi
            # rc == 1: EOF. Append any final partial, then stop.
            if [[ -n "${line}" ]]; then
                printf '%s' "${line}" >> "${CONSOLE_TRANSCRIPT}"
                buf="${buf}${line}"
                if (( ${#buf} > 2000 )); then
                    buf="${buf: -2000}"
                fi
            fi
            if [[ "${buf}" =~ ${regex_b} ]]; then
                CONSOLE_MATCHED="b"
                break
            fi
            if [[ "${buf}" =~ ${regex_a} ]]; then
                CONSOLE_MATCHED="a"
                break
            fi
            CONSOLE_EOF=1
            break
        fi
        # Full line (rc == 0)
        printf '%s\n' "${line}" >> "${CONSOLE_TRANSCRIPT}"
        buf="${buf}${line}"$'\n'
        if (( ${#buf} > 2000 )); then
            buf="${buf: -2000}"
        fi
        # Match as soon as it appears — do not wait for EOF/budget.
        if [[ "${buf}" =~ ${regex_b} ]]; then
            CONSOLE_MATCHED="b"
            break
        fi
        if [[ "${buf}" =~ ${regex_a} ]]; then
            CONSOLE_MATCHED="a"
            break
        fi
        if (( SECONDS - last_hb >= 15 )); then
            last_hb="${SECONDS}"
            log_info "console: waiting for '${regex_a}' or '${regex_b}' ($((SECONDS - start))s elapsed) | last: '${line: -60}'"
        fi
    done
    if [[ "${CONSOLE_MATCHED}" == "b" ]]; then
        log_info "console: pattern '${regex_b}' matched after $((SECONDS - start))s"
    elif [[ "${CONSOLE_MATCHED}" == "a" ]]; then
        log_info "console: pattern '${regex_a}' matched after $((SECONDS - start))s"
    else
        log_warn "console: no pattern matched within ${budget}s (EOF: ${CONSOLE_EOF})"
        return 1
    fi
    return 0
}

# True when the dracut passphrase prompt is visible in the transcript (full
# or partially received line — the prompt has no trailing newline, and the
# transcript accumulates every byte since attach). Used to decide whether a
# blind Enter would land on a LIVE prompt (must not be sent). "Enter pass"
# (prefix, not the full "Enter passphrase") so a partially received prompt
# line also counts; the prefix is unique in the LUKS boot flow.
_luks_prompt_visible() {
    grep -q "Enter pass" "${CONSOLE_TRANSCRIPT}" 2>/dev/null
}

# Send raw text to the console (no newline).
console_send() {
    printf '%s' "$1" >&3
}

# Send a carriage return (Enter).
console_key_enter() {
    printf '\r' >&3
}

# Send <cmd>, wait for the __VOIDFUL_DONE__ marker (≤budget, default 60s),
# then drain ~2s more of reads.
#
# The typed echo of the command itself contains the marker, so the wait can
# match the echo before the real output arrives; the 2s post-match drain
# captures the actual output lines (they arrive before the real marker on an
# ordered serial channel). Returns 0 if the marker was seen.
console_exec() {
    local cmd="${1}"
    local budget="${2:-60}"
    log_info "console_exec: '${cmd}' (≤${budget}s)"
    console_send "${cmd}; echo __VOIDFUL_DONE__"
    console_key_enter
    if ! console_wait "__VOIDFUL_DONE__" "${budget}"; then
        log_warn "console_exec: marker not seen within ${budget}s"
        return 1
    fi
    # Drain ~2s of trailing output (up to two 1s reads).
    local i=0 line="" rc=0
    while (( i < 2 )); do
        line="" rc=0
        if IFS= read -r -t 1 line <&3; then
            rc=0
        else
            rc=$?
            if (( rc <= 128 )); then
                break  # EOF: no more data
            fi
        fi
        if [[ -n "${line}" ]]; then
            printf '%s\n' "${line}" >> "${CONSOLE_TRANSCRIPT}"
        fi
        i=$((i + 1))
    done
    return 0
}

# Log the last <n> lines of the transcript (default 40).
console_dump_tail() {
    local n="${1:-40}"
    local line
    log_info "console transcript tail (last ${n} lines):"
    while IFS= read -r line; do
        log_info "  ${line}"
    done < <(tail -n "${n}" "${CONSOLE_TRANSCRIPT}" 2>/dev/null)
}

# ---------------------------------------------------------------------------
# High-level boot protocols
# ---------------------------------------------------------------------------

# Wake GRUB and select the default entry. Returns 0 after the wakeup sequence
# even if the GRUB pattern never matched (a missed initial serial draw is not
# fatal — the Enter sequence is the fallback); returns 1 only when the
# transport died (EOF before the sequence completed).
#
# Enter on a counting-down GRUB menu is the CANCEL key: the menu re-emits and
# stays interactive, it does NOT select the entry. If the guest has already
# auto-booted past the menu, the keystrokes land on the kernel console
# harmlessly.
console_grub() {
    log_info "console GRUB: waiting for the menu (≤240s)"
    if console_wait "GNU GRUB|Timeout in|Press ENTER" 240; then
        log_info "console GRUB: menu visible; selecting the default entry (Enter)"
        console_key_enter
        return 0
    fi
    if (( CONSOLE_EOF )); then
        log_error "console GRUB: console stream closed before the menu appeared"
        console_dump_tail
        return 1
    fi
    log_info "console GRUB: no menu seen; pressing Enter (cancel the countdown, menu re-emits)"
    console_key_enter
    log_info "console GRUB: re-waiting for the menu (≤30s)"
    console_wait "GNU GRUB|Timeout in|Press ENTER" 30 || true
    log_info "console GRUB: selecting the default entry (Enter)"
    console_key_enter
    log_info "console GRUB: wakeup sequence complete"
    return 0
}

# Answer the dracut LUKS passphrase prompt on its FIRST appearance, racing
# it against the GRUB menu so the 240s GRUB wait can never hold the
# passphrase back. A sequential GRUB-first wait would leave a live prompt
# unanswered while it runs, and its fallback Enters (designed to cancel a
# counting-down GRUB menu) would then land on the prompt, burning dracut's
# retry attempts. Requires LUKS_PASSPHRASE to be set (the harness asserts
# before calling). CONSOLE_LUKS_PROMPTS is the number of "Enter passphrase"
# lines observed in the transcript; the caller asserts it is exactly 1.
#
# - LUKS prompt first (normal case — the installed GRUB is VGA-only, so the
#   menu never reaches the serial): the prompt is already visible and
#   pending — send the passphrase immediately; NO Enter (a blind Enter would
#   land on the prompt as an empty attempt).
# - GRUB pattern first (only when GRUB output reaches the serial): one
#   Enter (cancels the countdown — safe: no prompt can be live while the
#   menu is the last thing on screen), re-wait ≤30s. Then: if the prompt
#   is already visible in the transcript (its bytes were consumed during
#   the re-wait — the menu was never re-drawn because GRUB auto-booted
#   instead of reading the Enter), the prompt is LIVE — answer it
#   directly, NO second Enter (a blind Enter would land on it as an empty
#   attempt and burn a retry). Otherwise, if the menu re-drew
#   (interactive), one Enter selects the default entry and we wait ≤240s
#   for the prompt (timeout: one Enter re-prompts + re-wait ≤60s); if
#   neither the menu nor the prompt appeared, the countdown expired and
#   GRUB auto-booted — wait ≤240s for the prompt (same timeout handling).
# - Nothing in 240s: the prompt's bytes were lost (late attach) — one Enter
#   makes dracut re-ask (if the guest already booted, it lands on agetty
#   harmlessly), then re-wait ≤60s.
console_boot_luks() {
    if [[ -z "${LUKS_PASSPHRASE:-}" ]]; then
        log_error "console_boot_luks: LUKS_PASSPHRASE is not set"
        return 1
    fi
    log_info "console boot: waiting for GRUB menu or LUKS prompt (≤240s)"
    if console_wait_first "GNU GRUB|Timeout in|Press ENTER" "Enter passphrase" 240; then
        if [[ "${CONSOLE_MATCHED}" == "b" ]]; then
            : # LUKS prompt visible and pending — answered below, no Enter
        elif _luks_prompt_visible; then
            # Degenerate: the prompt's bytes were already in the transcript
            # when the menu pattern matched — the prompt is live now;
            # answer it directly, no menu Enter.
            log_info "console LUKS: prompt visible during the GRUB match; answering directly (no menu Enter)"
        else
            log_info "console GRUB: menu seen; pressing Enter (cancel the countdown, menu re-emits)"
            console_key_enter
            log_info "console GRUB: re-waiting for the menu (≤30s)"
            local menu_redrawn=0
            if console_wait "GNU GRUB|Timeout in|Press ENTER" 30; then
                menu_redrawn=1
            fi
            if _luks_prompt_visible; then
                # The prompt's bytes arrived (and were consumed into the
                # transcript) during the 30s re-wait — the menu was never
                # re-drawn because GRUB auto-booted instead of reading the
                # Enter. The prompt is LIVE now: a second Enter would land
                # on it as an empty attempt. Answer it directly.
                log_info "console GRUB: LUKS prompt appeared during the re-wait; skipping the menu Enter, answering directly"
            elif (( menu_redrawn )); then
                # The menu is on screen (interactive — a cancelled
                # countdown stays until a key is pressed): boot has not
                # started, so no prompt can be live; Enter is safe and
                # selects the entry.
                log_info "console GRUB: menu re-emitted (interactive); selecting the default entry (Enter)"
                console_key_enter
                log_info "console LUKS: waiting for the dracut passphrase prompt (≤240s)"
                if ! console_wait "Enter passphrase" 240; then
                    if (( CONSOLE_EOF )); then
                        log_error "console_boot_luks: console stream closed while waiting for the LUKS prompt"
                        console_dump_tail
                        return 1
                    fi
                    log_info "console LUKS: no prompt within 240s; pressing Enter (dracut re-prompts), re-waiting (≤60s)"
                    console_key_enter
                    if ! console_wait "Enter passphrase" 60; then
                        if (( CONSOLE_EOF )); then
                            log_error "console_boot_luks: console stream closed before the prompt appeared"
                            console_dump_tail
                            return 1
                        fi
                        log_error "console_boot_luks: no passphrase prompt after re-wait"
                        console_dump_tail
                        return 1
                    fi
                fi
            else
                # No re-draw and no visible prompt: the countdown expired
                # and GRUB auto-booted the default entry on its own.
                log_info "console GRUB: menu not re-emitted (countdown expired, GRUB auto-booted)"
                log_info "console LUKS: waiting for the dracut passphrase prompt (≤240s)"
                if ! console_wait "Enter passphrase" 240; then
                    if (( CONSOLE_EOF )); then
                        log_error "console_boot_luks: console stream closed while waiting for the LUKS prompt"
                        console_dump_tail
                        return 1
                    fi
                    log_info "console LUKS: no prompt within 240s; pressing Enter (dracut re-prompts), re-waiting (≤60s)"
                    console_key_enter
                    if ! console_wait "Enter passphrase" 60; then
                        if (( CONSOLE_EOF )); then
                            log_error "console_boot_luks: console stream closed before the prompt appeared"
                            console_dump_tail
                            return 1
                        fi
                        log_error "console_boot_luks: no passphrase prompt after re-wait"
                        console_dump_tail
                        return 1
                    fi
                fi
            fi
        fi
    else
        if (( CONSOLE_EOF )); then
            log_error "console_boot_luks: console stream closed before any boot prompt"
            console_dump_tail
            return 1
        fi
        log_info "console boot: no prompt within 240s; pressing Enter (dracut re-prompts), re-waiting (≤60s)"
        console_key_enter
        if ! console_wait "Enter passphrase" 60; then
            if (( CONSOLE_EOF )); then
                log_error "console_boot_luks: console stream closed before the prompt appeared"
                console_dump_tail
                return 1
            fi
            log_error "console_boot_luks: no passphrase prompt after re-wait"
            console_dump_tail
            return 1
        fi
    fi
    CONSOLE_LUKS_PROMPTS=$(grep -c "Enter passphrase" "${CONSOLE_TRANSCRIPT}" 2>/dev/null || true)
    CONSOLE_LUKS_PROMPTS="${CONSOLE_LUKS_PROMPTS:-0}"
    log_info "console LUKS: sending passphrase to the first prompt"
    console_send "${LUKS_PASSPHRASE}"
    console_key_enter
    log_success "console LUKS: passphrase sent (prompt count: ${CONSOLE_LUKS_PROMPTS})"
    return 0
}

# Answer the dracut LUKS passphrase prompt. Requires LUKS_PASSPHRASE to be
# set (the harness asserts before calling).
#
# Waits up to 240s for "Enter passphrase"; on timeout sends one Enter
# (dracut re-prompts; a missed prompt's bytes were lost before we attached —
# only the re-prompt can be answered) and re-waits up to 60s. CONSOLE_LUKS_
# PROMPTS is the number of "Enter passphrase" lines observed in the
# transcript over the whole call; the caller asserts it is exactly 1.
console_luks() {
    if [[ -z "${LUKS_PASSPHRASE:-}" ]]; then
        log_error "console_luks: LUKS_PASSPHRASE is not set"
        return 1
    fi
    log_info "console LUKS: waiting for the dracut passphrase prompt (≤240s)"
    CONSOLE_LUKS_PROMPTS=0
    if ! console_wait "Enter passphrase" 240; then
        if (( CONSOLE_EOF )); then
            log_error "console_luks: console stream closed before the prompt appeared"
            console_dump_tail
            return 1
        fi
        log_info "console LUKS: no prompt within 240s; pressing Enter (dracut re-prompts), re-waiting (≤60s)"
        console_key_enter
        if ! console_wait "Enter passphrase" 60; then
            if (( CONSOLE_EOF )); then
                log_error "console_luks: console stream closed before the prompt appeared"
                console_dump_tail
                return 1
            fi
            log_error "console_luks: no passphrase prompt after re-wait"
            console_dump_tail
            return 1
        fi
    fi
    CONSOLE_LUKS_PROMPTS=$(grep -c "Enter passphrase" "${CONSOLE_TRANSCRIPT}" 2>/dev/null || true)
    console_send "${LUKS_PASSPHRASE}"
    console_key_enter
    log_success "console LUKS: passphrase sent (prompt count: ${CONSOLE_LUKS_PROMPTS})"
    return 0
}

# Log in to the agetty prompt as <user>/<pass>, up to 2 attempts.
#
# Success is proven by a canary: `console_exec "echo __VOIDFUL_LOGIN_OK__"`
# must produce a line that is EXACTLY "__VOIDFUL_LOGIN_OK__" in the
# transcript (the typed-echo false positive of console_exec is resolved by the
# exact-line match: at a login prompt the canary text is consumed as input,
# never echoed verbatim). Returns 0 on canary, 1 after 2 failed cycles.
console_login() {
    local user="${1}"
    local pass="${2}"
    local cycle
    for cycle in 1 2; do
        log_info "console login: cycle ${cycle}/2 — waiting for 'login' (≤180s)"
        if ! console_wait "login" 180; then
            if (( CONSOLE_EOF )); then
                log_error "console login: console stream closed before the login prompt"
                console_dump_tail
                return 1
            fi
            log_info "console login: no login prompt; pressing Enter to wake"
            console_key_enter
        fi
        console_send "${user}"
        console_key_enter
        log_info "console login: waiting for 'Password' (≤60s)"
        if ! console_wait "Password" 60; then
            log_warn "console login: no password prompt on cycle ${cycle} (bad username?)"
            console_key_enter
            continue
        fi
        console_send "${pass}"
        console_key_enter
        log_info "console login: verifying with canary (≤120s)"
        if console_exec "echo __VOIDFUL_LOGIN_OK__" 120 \
            && grep -qxF "__VOIDFUL_LOGIN_OK__" "${CONSOLE_TRANSCRIPT}"; then
            log_success "console login: canary confirmed — logged in as ${user}"
            return 0
        fi
        log_warn "console login: canary not confirmed on cycle ${cycle} (login incorrect?)"
    done
    console_dump_tail
    log_error "console login: 2 login cycles exhausted"
    return 1
}
