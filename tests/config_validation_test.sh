#!/usr/bin/env bash
set -euo pipefail
#
# config_validation_test.sh — offline tests for the config validation seam
# (lib/config.sh), covering Reuse Mode config rules.
#
# Spec: .scratch/reuse-partitions/spec.md — ticket 02.
#
# Seam: source lib/config.sh, source a config file (which runs
# define_partition), run validate_config — no VM, no target disk. The
# dry-run path exits before any disk access, so every validation rule is
# assertable offline. Two assertion levels:
#
#   seam: a subshell sources the config module + config file and runs
#        validate_config; we assert the exit code, REUSE_MODE, and the
#        specific error message.
#   e2e:  ./install.sh --dry-run --config <conf> — the positive config
#        exits 0, the negative config exits non-zero.
#
# Usage: tests/config_validation_test.sh

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_SH="${ROOT}/install.sh"
CONFIG_SH="${ROOT}/lib/config.sh"

CASE_DIR="$(mktemp -d)"
trap 'rm -rf "${CASE_DIR}"' EXIT

# Route the logging module's file output into the case dir (its default
# is /var/log/voidful.log); every log call — including those from the
# seam subshells, which inherit this environment — lands there.
export LOG_FILE="${CASE_DIR}/voidful.log"
# shellcheck source=lib/logging.sh
source "${ROOT}/lib/logging.sh"

PASS_COUNT=0
FAIL_COUNT=0

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# check <name> <expected> <actual>
check() {
    local name="$1" expected="$2" actual="$3"
    if [ "${expected}" = "${actual}" ]; then
        PASS_COUNT=$((PASS_COUNT + 1))
        log_success "ok ${name}"
    else
        FAIL_COUNT=$((FAIL_COUNT + 1))
        log_error "FAIL ${name} (expected: ${expected}, got: ${actual})"
    fi
}

# check_grep <name> <literal> <output>
check_grep() {
    local name="$1" literal="$2" out="$3"
    if grep -qF -- "${literal}" <<<"${out}"; then
        PASS_COUNT=$((PASS_COUNT + 1))
        log_success "ok ${name}"
    else
        FAIL_COUNT=$((FAIL_COUNT + 1))
        log_error "FAIL ${name} (missing: ${literal})"
    fi
}

# check_nogrep <name> <literal> <output>
check_nogrep() {
    local name="$1" literal="$2" out="$3"
    if grep -qF -- "${literal}" <<<"${out}"; then
        FAIL_COUNT=$((FAIL_COUNT + 1))
        log_error "FAIL ${name} (unexpected: ${literal})"
    else
        PASS_COUNT=$((PASS_COUNT + 1))
        log_success "ok ${name}"
    fi
}

# run_seam <conf-file> [extra-statements]
# Sources the config module and config file in a subshell, runs
# validate_config, and prints "RESULT rc=<n> reuse_mode=<m>" along with
# the module output. A source failure (e.g., define_partition rejecting a
# bad value) is captured explicitly, so RESULT is always printed and the
# failure mode is distinguishable: "RESULT rc=<n> source-failed" for a
# rejected config file vs "RESULT rc=1 reuse_mode=..." for a
# validate_config failure.
run_seam() {
    local conf="$1"
    local extra="${2:-}"
    (
        local src_rc=0
        # shellcheck disable=SC1090
        source "${CONFIG_SH}" || src_rc=$?
        if [ "${src_rc}" -eq 0 ]; then
            # shellcheck disable=SC1090
            source "${conf}" || src_rc=$?
        fi
        if [ "${src_rc}" -eq 0 ]; then
            # shellcheck disable=SC2093
            eval "${extra}"
            if validate_config; then
                local rc=0
            else
                local rc=1
            fi
            printf 'RESULT rc=%s reuse_mode=%s\n' "${rc}" "${REUSE_MODE}"
        else
            printf 'RESULT rc=%s source-failed\n' "${src_rc}"
        fi
    ) 2>&1
}

# run_e2e <conf-file> — runs the real dry-run path (disk-free: it exits
# before preflight and the trap sees INSTALL_STARTED=false) and prints
# "E2E rc=<n>" followed by the installer output (for message asserts).
run_e2e() {
    local conf="$1"
    local rc=0
    local output
    output="$("${INSTALL_SH}" --dry-run --config "${conf}" 2>&1)" || rc=$?
    printf 'E2E rc=%s\n' "${rc}"
    printf '%s\n' "${output}"
}

# write_conf <name> (config body on stdin)
write_conf() {
    local name="$1"
    cat > "${CASE_DIR}/${name}.conf"
}

# ---------------------------------------------------------------------------
# Case config files
# ---------------------------------------------------------------------------

# Positive: REUSE /home with a 32-hex serial (valid in both size-check
# modes, so this isolates parameter acceptance + REUSE_MODE derivation).
write_conf positive_reuse_32hex <<'CONF'
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no"
define_partition --mount "/" --size "+20G" --fs "ext4" --luks "no"
define_partition --mount "/home" --size "" --fs "ext4" --luks "no" --reuse "yes" --uuid "1234567890abcdef1234567890abcdef"
CONF

# Positive: REUSE /home with a 36-char dashed UUID.
write_conf positive_reuse_dashed <<'CONF'
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no"
define_partition --mount "/" --size "+20G" --fs "ext4" --luks "no"
define_partition --mount "/home" --size "" --fs "ext4" --luks "no" --reuse "yes" --uuid "123e4567-e89b-12d3-a456-426614174000"
CONF

# Positive: REUSE /boot/efi (vfat) with a 4-4-hex volume serial. REUSE on
# anything but / is allowed.
write_conf positive_reuse_vfat_serial <<'CONF'
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no" --reuse "yes" --uuid "AB12-CD34"
define_partition --mount "/" --size "" --fs "ext4" --luks "no"
CONF

# Positive regression: a plain (non-REUSE) config must yield REUSE_MODE=false.
write_conf positive_non_reuse <<'CONF'
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no"
define_partition --mount "/" --size "" --fs "ext4" --luks "no"
CONF

# Negative: --reuse must be yes|no.
write_conf negative_reuse_bad_value <<'CONF'
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no"
define_partition --mount "/" --size "" --fs "ext4" --luks "no" --reuse "maybe"
CONF

# Positive: --size is accepted on a REUSE partition (ignored in REUSE_MODE).
write_conf positive_size_ignored <<'CONF'
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no"
define_partition --mount "/" --size "+20G" --fs "ext4" --luks "no"
define_partition --mount "/home" --size "+100G" --fs "ext4" --luks "no" --reuse "yes" --uuid "1234567890abcdef1234567890abcdef"
CONF

# Positive: in REUSE_MODE the size checks are skipped — a mid-list empty
# size must not be rejected.
write_conf positive_mid_list_empty_reuse <<'CONF'
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "" --fs "vfat" --luks "no" --reuse "yes" --uuid "AB12-CD34"
define_partition --mount "/" --size "" --fs "ext4" --luks "no"
define_partition --mount "/home" --size "" --fs "ext4" --luks "no"
define_partition --mount "/data" --size "" --fs "ext4" --luks "no"
CONF

# ---------------------------------------------------------------------------
# Round 1: parameter acceptance + REUSE_MODE derivation + size gating
# ---------------------------------------------------------------------------

out="$(run_seam "${CASE_DIR}/positive_reuse_32hex.conf" "" || true)"
check "positive_reuse_32hex/rc" "RESULT rc=0" "$(grep -oE 'RESULT rc=[0-9]+' <<<"${out}" || true)"
check_grep "positive_reuse_32hex/mode" "reuse_mode=true" "${out}"
check_nogrep "positive_reuse_32hex/no-error" "[ERROR]" "${out}"

out="$(run_seam "${CASE_DIR}/positive_reuse_dashed.conf" "" || true)"
check "positive_reuse_dashed/rc" "RESULT rc=0" "$(grep -oE 'RESULT rc=[0-9]+' <<<"${out}" || true)"
check_grep "positive_reuse_dashed/mode" "reuse_mode=true" "${out}"
check_nogrep "positive_reuse_dashed/no-error" "[ERROR]" "${out}"

out="$(run_seam "${CASE_DIR}/positive_reuse_vfat_serial.conf" "" || true)"
check "positive_reuse_vfat_serial/rc" "RESULT rc=0" "$(grep -oE 'RESULT rc=[0-9]+' <<<"${out}" || true)"
check_grep "positive_reuse_vfat_serial/mode" "reuse_mode=true" "${out}"
check_nogrep "positive_reuse_vfat_serial/no-error" "[ERROR]" "${out}"

out="$(run_seam "${CASE_DIR}/positive_non_reuse.conf" "" || true)"
check "positive_non_reuse/rc" "RESULT rc=0" "$(grep -oE 'RESULT rc=[0-9]+' <<<"${out}" || true)"
check_grep "positive_non_reuse/mode" "reuse_mode=false" "${out}"

out="$(run_seam "${CASE_DIR}/negative_reuse_bad_value.conf" "" || true)"
check_grep "negative_reuse_bad_value/msg" "must be 'yes' or 'no'" "${out}"
check_grep "negative_reuse_bad_value/rc" "RESULT rc=1 source-failed" "${out}"

out="$(run_seam "${CASE_DIR}/positive_size_ignored.conf" "" || true)"
check "positive_size_ignored/rc" "RESULT rc=0" "$(grep -oE 'RESULT rc=[0-9]+' <<<"${out}" || true)"
check_nogrep "positive_size_ignored/no-error" "[ERROR]" "${out}"

out="$(run_seam "${CASE_DIR}/positive_mid_list_empty_reuse.conf" "" || true)"
check "positive_mid_list_empty_reuse/rc" "RESULT rc=0" "$(grep -oE 'RESULT rc=[0-9]+' <<<"${out}" || true)"
check_grep "positive_mid_list_empty_reuse/mode" "reuse_mode=true" "${out}"
check_nogrep "positive_mid_list_empty_reuse/no-error" "[ERROR]" "${out}"

# ---------------------------------------------------------------------------
# Round 2: validation checks 12–16, array consistency, REUSE+LUKS, E2E dry-run
# ---------------------------------------------------------------------------

# Negative: --reuse 'yes' on the root partition is forbidden (check 12).
write_conf negative_reuse_on_root <<'CONF'
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no"
define_partition --mount "/" --size "+20G" --fs "ext4" --luks "no" --reuse "yes" --uuid "1234567890abcdef1234567890abcdef"
CONF

# Negative: REUSE partition without --uuid (check 14).
write_conf negative_reuse_without_uuid <<'CONF'
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no"
define_partition --mount "/" --size "+20G" --fs "ext4" --luks "no"
define_partition --mount "/home" --size "+50G" --fs "ext4" --luks "no" --reuse "yes"
CONF

# Negative: --uuid on a non-REUSE partition (check 15).
write_conf negative_uuid_on_non_reuse <<'CONF'
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no"
define_partition --mount "/" --size "+20G" --fs "ext4" --luks "no"
define_partition --mount "/home" --size "+50G" --fs "ext4" --luks "no" --uuid "1234567890abcdef1234567890abcdef"
CONF

# Negative: serial-length token violations (check 16): 32 non-hex chars,
# 31-hex, 33-hex. All partitions REUSE so REUSE_MODE gates the size checks.
write_conf negative_malformed_serial <<'CONF'
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no"
define_partition --mount "/" --size "+20G" --fs "ext4" --luks "no"
define_partition --mount "/home" --size "" --fs "ext4" --luks "no" --reuse "yes" --uuid "zzzz567890abcdef1234567890abcdef"
define_partition --mount "/data" --size "" --fs "ext4" --luks "no" --reuse "yes" --uuid "1234567890abcdef1234567890abcde"
define_partition --mount "/srv" --size "" --fs "ext4" --luks "no" --reuse "yes" --uuid "1234567890abcdef1234567890abcdef1"
CONF

# Negative: dashed UUID length violations (check 16): 35-char and 37-char
# tokens (last group 11 and 13 hex digits).
write_conf negative_malformed_dashed <<'CONF'
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no"
define_partition --mount "/" --size "+20G" --fs "ext4" --luks "no"
define_partition --mount "/home" --size "" --fs "ext4" --luks "no" --reuse "yes" --uuid "123e4567-e89b-12d3-a456-42661417400"
define_partition --mount "/data" --size "" --fs "ext4" --luks "no" --reuse "yes" --uuid "123e4567-e89b-12d3-a456-4266141740000"
CONF

# Negative: volume-serial shape violations (check 16): 5-4 hex and 2-2 hex.
write_conf negative_malformed_short <<'CONF'
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no"
define_partition --mount "/" --size "+20G" --fs "ext4" --luks "no"
define_partition --mount "/home" --size "" --fs "ext4" --luks "no" --reuse "yes" --uuid "ABCDE-1234"
define_partition --mount "/data" --size "" --fs "ext4" --luks "no" --reuse "yes" --uuid "AB-CD"
CONF

# Negative regression: mid-list empty size in a NON-REUSE config must still
# be rejected (the REUSE_MODE gate must not leak).
write_conf negative_mid_list_empty_non_reuse <<'CONF'
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no"
define_partition --mount "/" --size "" --fs "ext4" --luks "no"
define_partition --mount "/home" --size "+50G" --fs "ext4" --luks "no"
CONF

# Positive: REUSE + LUKS coexist; the LUKS credentials check applies as usual
# (credentials present).
write_conf positive_reuse_luks_with_creds <<'CONF'
export LUKS_PASSPHRASE="test-passphrase"
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no"
define_partition --mount "/boot" --size "+1G" --fs "ext4" --luks "no"
define_partition --mount "/" --size "+20G" --fs "ext4" --luks "yes"
define_partition --mount "/home" --size "" --fs "ext4" --luks "no" --reuse "yes" --uuid "1234567890abcdef1234567890abcdef"
CONF

# Negative: REUSE + LUKS without credentials — the existing LUKS credentials
# check fires.
write_conf negative_reuse_luks_without_creds <<'CONF'
unset LUKS_PASSPHRASE LUKS_KEYFILE
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no"
define_partition --mount "/boot" --size "+1G" --fs "ext4" --luks "no"
define_partition --mount "/" --size "+20G" --fs "ext4" --luks "yes"
define_partition --mount "/home" --size "" --fs "ext4" --luks "no" --reuse "yes" --uuid "1234567890abcdef1234567890abcdef"
CONF

out="$(run_seam "${CASE_DIR}/negative_reuse_on_root.conf" "" || true)"
check_grep "negative_reuse_on_root/msg" "--reuse 'yes' is forbidden on the root partition" "${out}"
check_nogrep "negative_reuse_on_root/no-success" "RESULT rc=0" "${out}"

out="$(run_seam "${CASE_DIR}/negative_reuse_without_uuid.conf" "" || true)"
check_grep "negative_reuse_without_uuid/msg" "--uuid is required on REUSE partitions" "${out}"
check_nogrep "negative_reuse_without_uuid/no-success" "RESULT rc=0" "${out}"

out="$(run_seam "${CASE_DIR}/negative_uuid_on_non_reuse.conf" "" || true)"
check_grep "negative_uuid_on_non_reuse/msg" "--uuid is only valid with --reuse 'yes'" "${out}"
check_nogrep "negative_uuid_on_non_reuse/no-success" "RESULT rc=0" "${out}"

out="$(run_seam "${CASE_DIR}/negative_malformed_serial.conf" "" || true)"
check_grep "negative_malformed_serial/nonhex" "invalid --uuid token 'zzzz567890abcdef1234567890abcdef'" "${out}"
check_grep "negative_malformed_serial/31hex" "invalid --uuid token '1234567890abcdef1234567890abcde'" "${out}"
check_grep "negative_malformed_serial/33hex" "invalid --uuid token '1234567890abcdef1234567890abcdef1'" "${out}"
check_nogrep "negative_malformed_serial/no-success" "RESULT rc=0" "${out}"

out="$(run_seam "${CASE_DIR}/negative_malformed_dashed.conf" "" || true)"
check_grep "negative_malformed_dashed/35char" "invalid --uuid token '123e4567-e89b-12d3-a456-42661417400'" "${out}"
check_grep "negative_malformed_dashed/37char" "invalid --uuid token '123e4567-e89b-12d3-a456-4266141740000'" "${out}"
check_nogrep "negative_malformed_dashed/no-success" "RESULT rc=0" "${out}"

out="$(run_seam "${CASE_DIR}/negative_malformed_short.conf" "" || true)"
check_grep "negative_malformed_short/5-4" "invalid --uuid token 'ABCDE-1234'" "${out}"
check_grep "negative_malformed_short/2-2" "invalid --uuid token 'AB-CD'" "${out}"
check_nogrep "negative_malformed_short/no-success" "RESULT rc=0" "${out}"

# Array-length consistency: inject an extra element into one of the new
# arrays via the seam's eval hook.
out="$(run_seam "${CASE_DIR}/positive_reuse_32hex.conf" 'PART_REUSE+=(x)' || true)"
check_grep "array_consistency_reuse/msg" "Partition arrays have inconsistent lengths: PART_MOUNTS(3), PART_REUSE(4)" "${out}"
check_nogrep "array_consistency_reuse/no-success" "RESULT rc=0" "${out}"

out="$(run_seam "${CASE_DIR}/positive_reuse_32hex.conf" 'PART_UUIDS+=(x)' || true)"
check_grep "array_consistency_uuids/msg" "Partition arrays have inconsistent lengths: PART_MOUNTS(3), PART_UUIDS(4)" "${out}"
check_nogrep "array_consistency_uuids/no-success" "RESULT rc=0" "${out}"

out="$(run_seam "${CASE_DIR}/positive_reuse_luks_with_creds.conf" "" || true)"
check "positive_reuse_luks_with_creds/rc" "RESULT rc=0" "$(grep -oE 'RESULT rc=[0-9]+' <<<"${out}" || true)"
check_grep "positive_reuse_luks_with_creds/mode" "reuse_mode=true" "${out}"
check_nogrep "positive_reuse_luks_with_creds/no-error" "[ERROR]" "${out}"

out="$(run_seam "${CASE_DIR}/negative_reuse_luks_without_creds.conf" "" || true)"
check_grep "negative_reuse_luks_without_creds/msg" "LUKS partitions detected but no credentials set" "${out}"
check_nogrep "negative_reuse_luks_without_creds/no-success" "RESULT rc=0" "${out}"

out="$(run_seam "${CASE_DIR}/negative_mid_list_empty_non_reuse.conf" "" || true)"
check_grep "negative_mid_list_empty_non_reuse/msg" "only the last partition may have empty size" "${out}"
check_nogrep "negative_mid_list_empty_non_reuse/no-success" "RESULT rc=0" "${out}"

# E2E: the real dry-run path (disk-free) — positive REUSE config exits 0,
# negative REUSE config exits non-zero with the specific message.
out="$(run_e2e "${CASE_DIR}/positive_reuse_32hex.conf")"
check "e2e_positive/rc" "E2E rc=0" "$(grep -oE 'E2E rc=[0-9]+' <<<"${out}" || true)"

out="$(run_e2e "${CASE_DIR}/negative_reuse_on_root.conf")"
check_nogrep "e2e_negative_reuse_on_root/rc" "E2E rc=0" "${out}"
check_grep "e2e_negative_reuse_on_root/msg" "forbidden on the root partition" "${out}"

# ---------------------------------------------------------------------------
# Round 3: cross-disk REUSE (--disk; checks 17-18, ticket 10)
# ---------------------------------------------------------------------------

# Positive: a REUSE row on a foreign disk (--disk + --uuid + LUKS). The seam
# only validates — no disk access — so the foreign device need not exist.
write_conf positive_cross_disk <<'CONF'
export LUKS_PASSPHRASE="test-passphrase"
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no"
define_partition --mount "/boot" --size "+1G" --fs "ext4" --luks "no"
define_partition --mount "/" --size "+20G" --fs "btrfs" --luks "yes" --subvol "@"
define_partition --mount "/home" --size "" --fs "btrfs" --luks "yes" --subvol "@home" --reuse "yes" --uuid "123e4567-e89b-12d3-a456-426614174000" --disk "/dev/nvme0n1"
CONF

# Negative: --disk without --reuse (check 17).
write_conf negative_disk_without_reuse <<'CONF'
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no"
define_partition --mount "/" --size "" --fs "ext4" --luks "no" --disk "/dev/nvme0n1"
CONF

# Negative: --disk that is not an absolute device path (check 18).
write_conf negative_disk_relative <<'CONF'
BOOT_MODE="uefi"
define_partition --mount "/boot/efi" --size "+100M" --fs "vfat" --luks "no"
define_partition --mount "/" --size "" --fs "ext4" --luks "no"
define_partition --mount "/home" --size "" --fs "ext4" --luks "no" --reuse "yes" --uuid "1234567890abcdef1234567890abcdef" --disk "nvme0n1"
CONF

out="$(run_seam "${CASE_DIR}/positive_cross_disk.conf" "" || true)"
check "positive_cross_disk/rc" "RESULT rc=0" "$(grep -oE 'RESULT rc=[0-9]+' <<<"${out}" || true)"
check_grep "positive_cross_disk/mode" "reuse_mode=true" "${out}"
check_nogrep "positive_cross_disk/no-error" "[ERROR]" "${out}"

out="$(run_e2e "${CASE_DIR}/positive_cross_disk.conf")"
check "e2e_positive_cross_disk/rc" "E2E rc=0" "$(grep -oE 'E2E rc=[0-9]+' <<<"${out}" || true)"

out="$(run_seam "${CASE_DIR}/negative_disk_without_reuse.conf" "" || true)"
check_grep "negative_disk_without_reuse/msg" "--disk is only valid with --reuse 'yes'" "${out}"
check_nogrep "negative_disk_without_reuse/no-success" "RESULT rc=0" "${out}"

out="$(run_seam "${CASE_DIR}/negative_disk_relative.conf" "" || true)"
check_grep "negative_disk_relative/msg" "must be an absolute device path" "${out}"
check_nogrep "negative_disk_relative/no-success" "RESULT rc=0" "${out}"

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
if [ "${FAIL_COUNT}" -eq 0 ]; then
    log_success "${PASS_COUNT} passed, ${FAIL_COUNT} failed"
else
    log_error "${PASS_COUNT} passed, ${FAIL_COUNT} failed"
    exit 1
fi
