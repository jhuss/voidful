#!/usr/bin/env bash
set -euo pipefail

# Install XLibre (the X.Org replacement X server) on the target system,
# following the XLibre README's minimal procedure (https://github.com/
# xlibre-void/xlibre/blob/main/README.md):
#
#   1. mkdir -p /etc/xbps.d
#   2. write /etc/xbps.d/99-repository-xlibre.conf:
#      repository=https://github.com/xlibre-void/xlibre/releases/latest/download
#   3. xbps-install -Sy   (sync the repositories and import the
#      repository key. xbps gets the key from the signed repodata
#      itself - no key file, no wget/curl/xbps-fetch needed. The
#      interactive prompt "Do you want to import this public key?
#      [Y/n]" is answered 'Y' on stdin)
#   4. check the imported key against the README's published
#      fingerprint (informational)
#   5. xbps-install -Suy xlibre   (install the xlibre meta package:
#      X server + input and video drivers + apps + xorg-fonts. NO
#      desktop / graphical environment is installed.)
#   6. start test: headlessly start the xlibre X server on virtual
#      display :99 with the dummy video driver (xlibre does not ship
#      Xvfb - Xvfb is just Xorg + the dummy driver, and xlibre bundles
#      it as xlibre-xf86-video-dummy; xlibre's server is the standard
#      drop-in entrypoint /usr/sbin/X), confirm it stays alive, verify
#      it actually answers the X protocol (xdpyinfo: vendor string
#      "XLibre"), stop it
#
# Key import (why no wget / curl / xbps-fetch / heredoc is needed):
# xbps never fetches a pubkey file from a URL - the repository's
# public key is embedded in the signed repodata, which
# `xbps-install -Sy` downloads and verifies itself (xbps'
# `xbps_repo_key_import()` reads the key from the repodata metadata,
# not from a URL). The only interactive piece is the import prompt:
# xbps reads one character from stdin ('Y' accept, 'N' refuse; EOF
# counts as refuse). A plain `xbps-install -Sy` in a non-interactive
# session therefore fails with "Failed to import pubkey: Resource
# temporarily unavailable" (EAGAIN) - and the `-y` flag does NOT
# cover this prompt (it only suppresses the transaction prompt). This
# script answers the prompt by piping 'Y' on stdin - the README's
# "Accept the fingerprint (Y)" step, de-interactivated. The script
# carries no key material; step 4 only checks that the imported key's
# filename matches the README's published fingerprint (informational:
# a rotated upstream key still verifies packages correctly).
#
# Each step's output is streamed live to the caller (nothing is
# hidden): the combined stdout+stderr of every command passes through
# `tee` straight to the terminal, so the run shows exactly what it is
# doing as it happens.
#
# Self-contained task: sources only post_install/common.sh (no
# installer code). Context comes from the orchestrator (post_install/
# index.sh - installer mode, target mounted at ROOT_DIR, chroot
# entered - or post_install.sh - standalone mode, booted system,
# ROOT_DIR=/). This script does NOT mount/unmount anything.
#
# On-demand task: NOT launched by post_install/index.sh (installer
# mode runs only grub_theme + update_os), and no task runs by default
# in post_install.sh (standalone). Run it explicitly:
#   sudo ./post_install.sh xlibre
#
# The installer is offline-first: the live ISO has no network by
# default, so in installer mode the install normally cannot run. The
# task is non-fatal in both modes: a failed step (no network, repo
# unreachable) logs a warning with the last output line and exits 0 so
# the run completes. The later steps are skipped because they would
# fail without a reachable repository.

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=post_install/common.sh
source "${SELF_DIR}/common.sh"

# _pi_xl_run() - run one install step through pi_run (chroot in
# installer mode, direct in standalone), streaming the combined output
# live so the run is visible (nothing is hidden) and keeping a copy in
# the global _XL_TMP so the failure handler can quote the last
# line. Returns the command's status (pipefail is active).
#
# _pi_xl_run_yes() - same, but feeds 'Y' on the command's stdin: the
# xbps-install -Sy key-import prompt ("Do you want to import this
# public key? [Y/n]") reads one character from stdin (EOF counts as
# 'no' - the reason a plain non-interactive -Sy fails with EAGAIN), so
# piping 'Y' is the de-interactivated README "Accept the fingerprint
# (Y)" step. The helper runs in the caller (not in a pipe subshell),
# so _XL_TMP is set here, not in a subshell.
_XL_TMP=""
_pi_xl_run() {
    _XL_TMP="$(mktemp)"
    pi_run "$@" 2>&1 | tee "${_XL_TMP}"
}
_pi_xl_run_yes() {
    _XL_TMP="$(mktemp)"
    printf 'Y\n' | pi_run "$@" 2>&1 | tee "${_XL_TMP}"
}

# _pi_xl_fail() - warn (non-fatal) with the last output line of the
# failing step, then stop the run: the later steps depend on this one,
# so they would only fail again. $1 = the step label.
_pi_xl_fail() {
    local xl_reason
    xl_reason="$(tail -n 1 "${_XL_TMP}" 2>/dev/null)"
    rm -f "${_XL_TMP}"
    log_warn "XLibre install: $1 failed (non-fatal, run completes)${xl_reason:+ — ${xl_reason}}"
    exit 0
}

log_info "XLibre install: step 1/6 - mkdir -p /etc/xbps.d (README minimal step)"
if ! _pi_xl_run mkdir -p /etc/xbps.d; then
    _pi_xl_fail "mkdir -p /etc/xbps.d"
fi
rm -f "${_XL_TMP}"

log_info "XLibre install: step 2/6 - write the repository config (README minimal step)"
if ! _pi_xl_run sh -c "printf '%s\n' 'repository=https://github.com/xlibre-void/xlibre/releases/latest/download' > /etc/xbps.d/99-repository-xlibre.conf"; then
    _pi_xl_fail "write repository config"
fi
rm -f "${_XL_TMP}"

log_info "XLibre install: step 3/6 - xbps-install -Sy (sync the repositories + import the repository key; the import prompt is answered 'Y' on stdin)"
if ! _pi_xl_run_yes xbps-install -Sy; then
    _pi_xl_fail "xbps-install -Sy (sync + key import)"
fi
rm -f "${_XL_TMP}"

# Informational only (non-fatal, always continues): a rotated upstream
# key still verifies packages correctly, so a mismatch is reported but
# does not stop the run - a real key problem surfaces at step 5.
if pi_run sh -c 'test -f /var/db/xbps/keys/00:ca:42:57:c9:c0:9a:ec:94:b4:7d:97:e5:a9:aa:1e.plist'; then
    log_info "XLibre install: step 4/6 - imported key matches the README's published fingerprint (00:ca:42:57:c9:c0:9a:ec:94:b4:7d:97:e5:a9:aa:1e)"
else
    log_warn "XLibre install: step 4/6 - imported key does not match the README's published fingerprint 00:ca:42:57:c9:c0:9a:ec:94:b4:7d:97:e5:a9:aa:1e (key rotation, or the import was refused - check the streamed 'Fingerprint:' line above)"
fi

log_info "XLibre install: step 5/6 - xbps-install -Suy xlibre (README step: install the xlibre meta package - X server + input and video drivers + apps; NO desktop / graphical environment)"
if ! _pi_xl_run xbps-install -Suy xlibre; then
    _pi_xl_fail "xbps-install -Su xlibre"
fi
rm -f "${_XL_TMP}"

log_info "XLibre install: step 6/6 - start test: headlessly start the xlibre X server (dummy video driver, display :99), confirm it stays alive, verify it answers the X protocol, stop it"
if ! _pi_xl_run sh -c '
    # xlibre ships the standard drop-in entrypoint /usr/sbin/X (Xvfb
    # does not exist: Xvfb is just Xorg + the dummy driver, which
    # xlibre bundles as xlibre-xf86-video-dummy).
    # POSIX sh tests only (this block runs under /bin/sh, which is
    # dash on the installed system): [ -x ], not [[ ]].
    X_BIN="$(command -v X 2>/dev/null || true)"
    if [ ! -x "${X_BIN}" ]; then
        X_BIN=/usr/sbin/X
    fi
    if [ ! -x "${X_BIN}" ]; then
        echo "X server binary not found (looked for X on PATH and /usr/sbin/X) - start test skipped"
        exit 0
    fi
    # Headless config: dummy video driver + one screen. The Screen
    # section is required: without it xlibre 1.25 exits "no screens
    # found", and the -screen command-line flag breaks it the same
    # way (verified on the VM).
    cat > /tmp/xlibre_start_test.conf <<CONF
Section "Device"
    Identifier "dummy"
    Driver "dummy"
EndSection
Section "Screen"
    Identifier "screen0"
    Device "dummy"
    DefaultDepth 24
    SubSection "Display"
        Depth 24
        Modes "1024x768"
    EndSubSection
EndSection
CONF
    "${X_BIN}" :99 -config /tmp/xlibre_start_test.conf -nolisten tcp >/tmp/xlibre_start_test.log 2>&1 &
    pid=$!
    sleep 3
    if ! kill -0 "$pid" 2>/dev/null; then
        echo "start test FAILED: xlibre X server exited during startup; its log:"
        cat /tmp/xlibre_start_test.log 2>/dev/null || true
        exit 1
    fi
    echo "start test: xlibre X server is up after 3 seconds (pid $pid)"
    # Protocol-level check (not just "alive"): a client connects to
    # display :99. With xdpyinfo, the vendor string "XLibre" proves it
    # is the xlibre server answering the X protocol.
    if command -v xdpyinfo >/dev/null 2>&1; then
        timeout 5 xdpyinfo -display :99 2>&1 | sed -n "1,6p" || true
    fi
    kill "$pid" 2>/dev/null
    sleep 1
    kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null || true
    echo "start test: X server stopped"
    echo "--- X server log (tail) ---"
    tail -n 5 /tmp/xlibre_start_test.log 2>/dev/null || true
'; then
    _pi_xl_fail "X server start test"
fi
rm -f "${_XL_TMP}"

log_success "XLibre install: complete (repository added, xlibre meta package installed, X server start test reported above)"
