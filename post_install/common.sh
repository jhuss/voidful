#!/usr/bin/env bash
# common.sh - shared self-contained header for post_install task scripts
# and the standalone runner (post_install.sh). NO installer-code
# dependency: defines its own logging and pi_run(). Task scripts source
# ONLY this file.
#
# Context contract (set by the orchestrator launching the task):
#   ROOT_DIR          target root path (installer: mounted TARGET_DIR;
#                     standalone: / on the booted system)
#   POST_INSTALL_MODE "installer" (task commands run through the chroot
#                     the index entered) or "standalone" (commands run
#                     directly on the booted system)

: "${LOG_FILE:=/var/log/voidful.log}"

readonly PI_RESET=$'\033[0m'
readonly PI_CYAN=$'\033[0;36m'
readonly PI_YELLOW=$'\033[0;33m'
readonly PI_RED=$'\033[0;31m'
readonly PI_GREEN=$'\033[0;32m'

# _pi_log() - emit to stdout/stderr (colored when stdout is a TTY) and
# append a plain copy to LOG_FILE (best-effort; non-writable is not an
# error). Args: $1=fd (1|2), $2=color, $3=tag, rest=message
_pi_log() {
    local fd="$1" color="$2" tag="$3"
    shift 3
    local plain="[$tag] $*"
    local colored="${plain}"
    if [[ -t 1 ]]; then
        colored="${color}${plain}${PI_RESET}"
    fi
    echo "${colored}" >&"${fd}"
    echo "${plain}" >> "${LOG_FILE}" 2>/dev/null || true
}

log_info()    { _pi_log 1 "${PI_CYAN}"   "INFO"  "$@"; }
log_warn()    { _pi_log 2 "${PI_YELLOW}" "WARN"  "$@"; }
log_error()   { _pi_log 2 "${PI_RED}"    "ERROR" "$@"; }
log_success() { _pi_log 1 "${PI_GREEN}"  "OK"    "$@"; }

# pi_run() - run a command in the target root: through the chroot
# (installer mode - the index bind-mounted /dev /proc /sys /dev/pts)
# or directly (standalone mode, booted system).
pi_run() {
    if [[ "${POST_INSTALL_MODE:-standalone}" == "installer" ]]; then
        chroot "${ROOT_DIR}" "$@"
    else
        "$@"
    fi
}
