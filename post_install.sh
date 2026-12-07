#!/usr/bin/env bash
set -euo pipefail

# post_install.sh - standalone post-install runner.
#
# Runs the post_install/ task suite on the INSTALLED system after it has
# booted (no chroot, no bind mounts, target root is /). The installer's
# stage 7 runs the same self-contained task scripts via
# post_install/index.sh with the target mounted at TARGET_DIR.
#
# Usage: sudo ./post_install.sh TASK [TASK ...]
# Requires: root; the repo on this machine (post_install/ +
# assets/grub_theme/; see docs/post_install.md).

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=post_install/common.sh
source "${SELF_DIR}/post_install/common.sh"

TASKS_DIR="${SELF_DIR}/post_install"

# _task_list() - printable space-joined list of runnable task names (every
# post_install/*.sh except the orchestrator index.sh and the shared lib
# common.sh), for help/errors.
_task_list() {
    local f
    local names=()
    for f in "${TASKS_DIR}"/*.sh; do
        [[ -e "${f}" ]] || continue
        case "$(basename "${f}")" in
            index.sh|common.sh) ;;
            *) names+=("$(basename "${f}" .sh)") ;;
        esac
    done
    (IFS=$'\n'; printf '%s\n' "${names[@]}" | sort | tr '\n' ' ')
}

# _is_runnable_task() - true if $1 is a real post_install task file: exists,
# is a file, and is not index.sh / common.sh.
_is_runnable_task() {
    local file="$1"
    [[ -f "${file}" ]] || return 1
    case "$(basename "${file}")" in
        index.sh|common.sh) return 1 ;;
        *) return 0 ;;
    esac
}

print_help() {
    cat <<EOF
post_install.sh - run voidful post-install tasks on the installed system

Usage: post_install.sh [OPTIONS] TASK [TASK ...]

At least one TASK is required. TASK is the bare script name
(update_os) or its filename (update_os.sh). The selected tasks run,
in the given order.
A TASK must be a real post_install/<name>.sh; the orchestrator (index.sh)
and the shared lib (common.sh) are not runnable.

Options:
  --list        List the available tasks
  -h, --help    Show this help message

Available tasks:
$( _task_list | tr ' ' '\n' )

Runs each selected post_install/ task directly on the booted system
(ROOT_DIR=/, no chroot, no bind mounts). Must be run as root.
EOF
}

TASKS=()
for arg in "$@"; do
    case "$arg" in
        -h|--help) print_help; exit 0 ;;
        --list)    _task_list | tr ' ' '\n'; exit 0 ;;
    esac
    if [[ "$arg" == */* ]]; then
        log_error "Use the bare task name (e.g. update_os), not a path: ${arg}"
        exit 1
    fi
    local_name="${arg%.sh}"
    file="${TASKS_DIR}/${local_name}.sh"
    if ! _is_runnable_task "${file}"; then
        available_tasks="$(_task_list)"
        log_error "Unknown task: ${arg} (available: ${available_tasks% })"
        exit 1
    fi
    TASKS+=("${file}")
done

# No tasks: nothing runs by default — require an explicit selection.
# Checked before the root check so the error is observable without root.
if [[ ${#TASKS[@]} -eq 0 ]]; then
    available_tasks="$(_task_list)"
    log_error "No TASK given: at least one task is required (available: ${available_tasks% })"
    exit 1
fi

# Show the selection before the root check so it is observable without root.
# Print the bare task names (directory and .sh stripped), space-joined, e.g.
# "update_os grub_theme".
_selected_names=""
for f in "${TASKS[@]}"; do
    _selected_names+="${_selected_names:+ }$(basename "${f}" .sh)"
done
log_info "Post-install (standalone): selected tasks: ${_selected_names}"

if [[ "$(id -u)" -ne 0 ]]; then
    log_error "post_install.sh must be run as root"
    exit 1
fi

log_info "Post-install (standalone): running on the installed system, ROOT_DIR=/, no chroot, no bind mounts"
export ROOT_DIR="/"
export POST_INSTALL_MODE="standalone"

log_info "Post-install (standalone): running task scripts"
for f in "${TASKS[@]}"; do
    log_info "Post-install (standalone): running $(basename "${f}" .sh)"
    bash "$f"
done

log_success "Post-install (standalone): all task scripts complete"
