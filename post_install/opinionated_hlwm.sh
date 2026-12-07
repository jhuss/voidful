#!/usr/bin/env bash
set -euo pipefail

# Install an opinionated graphical environment on the target system
# based on the herbstluftwm tiling window manager + the eww (ElKow's
# Wacky Widgets) widget system. The task first updates the
# already-installed system (xbps-install -Suy), then installs -
# currently the packages only: the base
# packages (dbus, elogind, polkit, lxqt-policykit, lightdm,
# lightdm-gtk-greeter, dot-xsession, kitty, rofi, CopyQ, libnotify,
# dunst, hsetroot, feh, picom, jq, libayatana-appindicator, qt5ct,
# qt6ct, xdg-desktop-portal, xdg-desktop-portal-lxqt,
# xdg-desktop-portal-gtk, papirus-icon-theme, terminus-font,
# font-iosevka, nerd-fonts-ttf) + herbstluftwm + eww + audio support (pipewire, wireplumber, wireplumber-elogind, alsa-pipewire, pulsemixer, rtkit, alsa-utils) + storage utilities (hdparm, udisks2, udiskie, dosfstools, exfatprogs, ntfs-3g) + network management (NetworkManager, network-manager-applet) + screen-saver support (xscreensaver, xscreensaver-elogind; the /etc/zzz.d/suspend/01-xscreensaver hook copied from assets/opinionated_hlwm/xscreensaver/etc/zzz.d/suspend/ and symlinked as /etc/elogind/system-sleep/10-xscreensaver.sh - it locks an active X11 XScreenSaver session before system suspend), a system fontconfig step
# (enable bitmaps via 70-yes-bitmaps.conf, drop
# 70-no-bitmaps-except-emoji.conf, rebuild the font cache), the audio
# support configuration (enable WirePlumber + pipewire-pulse via the
# sample config symlinks in /etc/pipewire/pipewire.conf.d, redirect
# ALSA to PipeWire via the symlinks in /etc/alsa/conf.d), the
# keyboard configuration packages (fcitx5, fcitx5-gtk, fcitx5-gtk+3, fcitx5-qt5, fcitx5-configtool), the
# appearance configuration (copy the GTK theme directories from
# assets/opinionated_hlwm/themes/ into /usr/share/themes - a minimal
# index.theme is generated when a theme lacks one, which GTK requires
# to list the theme; set the lightdm-gtk-greeter look in
# /etc/lightdm/lightdm-gtk-greeter.conf: theme-name Squared-nord,
# icon-theme-name Papirus-Dark, cursor-theme-name Adwaita,
# cursor-theme-size 24, font-name Iosevka Term 10), plus
# the live-ISO default network services disabled (dhcpcd, wpa_supplicant) + the base stack's runit services enabled (dbus, polkitd, lightdm, NetworkManager) + the resolved target user added to the 'network' group (usermod -aG network - idempotent; no user resolved: warn + skip), and
# finally the opinionated user configuration (the .config and .local
# trees + the dotfiles from assets/opinionated_hlwm) copied to the
# target user's home (the kernel's loginuid of this session - the user
# who actually logged in, surviving su/sudo chains - else the elogind
# session user: XDG_SESSION_ID when set, else the graphical session
# bound to a seat, since sudo strips XDG_SESSION_ID from its
# environment; no user resolved: warn + nothing copied; nothing that
# already exists in the home is overwritten -
# .config and .local checked per child, down to the bottom of the
# tree - the skipped ones are listed in a warning; ownership handed
# to that user; the login shell set to zsh - the opinionated dotfiles
# are a zsh setup (.zshrc + .zprofile); zsh itself is not part of
# this task: when it is missing, the utils post-install task is run
# first (zsh + plugins + fzf + utilities, one xbps transaction) and
# waited for - skipped with a note when the user is not on the
# target yet or zsh is still missing after that); the opinionated
# setup (configs, session) is built on top of this foundation.
#
# Pre-requisite (checked first): an X server binary must ALREADY
# be installed - this task does NOT install an X server or video/input
# drivers (that is explicitly not its responsibility; the X server comes
# from xlibre or must be resolved in advance). Detection matches
# xlibre's own start test: 'X' on PATH, else /usr/sbin/X executable.
# Failure behavior is mode-dependent:
#   installer mode: the offline clone normally has neither network nor
#     an X server, so a missing X server warns and exits 0 (the rest of
#     the task would fail anyway) - a hard exit would abort stage 7,
#     whose non-zero exit propagates under the installer's set -e.
#   standalone mode: the booted system is the real target, so a missing
#     X server is a true pre-requisite violation: log_error + exit 1
#     (mirrors suspend_hibernate's hard 'zzz' check; the standalone
#     runner propagates the task's non-zero exit code).
#
# All packages are in the official Void Linux repository (void-
# packages), so there is no third-party repository to add and no
# repository key to import (the live ISO already carries the official
# repository key). The install commands are:
#
#   xbps-install -Suy
#   xbps-install -Suy dbus elogind polkit lxqt-policykit lightdm \
#       lightdm-gtk-greeter dot-xsession kitty rofi CopyQ libnotify \
#       dunst hsetroot feh picom jq libayatana-appindicator qt5ct \
#       qt6ct xdg-desktop-portal xdg-desktop-portal-lxqt \
#       xdg-desktop-portal-gtk papirus-icon-theme terminus-font \
#       font-iosevka nerd-fonts-ttf
#
#   xbps-install -Suy herbstluftwm eww
#   xbps-install -Suy pipewire wireplumber wireplumber-elogind alsa-pipewire pulsemixer rtkit alsa-utils
#   xbps-install -Suy hdparm udisks2 udiskie dosfstools exfatprogs ntfs-3g
#   xbps-install -Suy xscreensaver xscreensaver-elogind
#   xbps-install -Suy fcitx5 fcitx5-gtk fcitx5-gtk+3 fcitx5-qt5 fcitx5-configtool
#   xbps-install -Suy NetworkManager network-manager-applet
#
# (sync the repository index + install the packages; the -y flag
# covers the transaction prompt - there is no other interactive prompt)
#
# After the packages are installed, the live-ISO default network
# services (dhcpcd, wpa_supplicant) are disabled first
# (`rm /var/service/<name>` - the standard void-runit disablement; a
# not-enabled service is skipped with a note), and the base stack's
# runit services (dbus, polkitd, lightdm, NetworkManager) are enabled
# with `ln -sfn /etc/sv/<name> /var/service/<name>` - the standard
# void-runit enablement (the void-runit package itself links its own
# services this way). The links are idempotent (a re-run replaces
# them) and a missing /etc/sv/<name> directory is skipped with a note
# instead of leaving a dangling symlink.
#
# The installer is offline-first: the live ISO has no network by
# default, so in installer mode the install normally cannot run. The
# install/verify steps are non-fatal in both modes: a failed step (no
# network, repo unreachable) logs a warning with the last output line
# and exits 0 so the run completes. A failed step also skips the
# verification, which would only fail again.
#
# Each step's output is streamed live to the caller (nothing is
# hidden): the combined stdout+stderr of every command passes through
# `tee` straight to the terminal, so the run shows exactly what it is
# doing as it happens (a copy is kept only to quote the last line in
# the failure warning).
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
#   sudo ./post_install.sh opinionated_hlwm

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=post_install/common.sh
source "${SELF_DIR}/common.sh"

# _pi_hl_run() - run one install step through pi_run (chroot in
# installer mode, direct in standalone), streaming the combined output
# live so the run is visible (nothing is hidden) and keeping a copy in
# the global _HLWM_TMP so the failure handler can quote the last
# line. Returns the command's status (pipefail is active).
_HLWM_TMP=""
_pi_hl_run() {
    _HLWM_TMP="$(mktemp)"
    pi_run "$@" 2>&1 | tee "${_HLWM_TMP}"
}

# _pi_hl_fail() - warn (non-fatal) with the last output line of the
# failing step, then stop the run: the later steps depend on this one,
# so they would only fail again. $1 = the step label.
_pi_hl_fail() {
    local hl_reason
    hl_reason="$(tail -n 1 "${_HLWM_TMP}" 2>/dev/null)"
    rm -f "${_HLWM_TMP}"
    log_warn "HLWM install: $1 failed (non-fatal, run completes)${hl_reason:+ — ${hl_reason}}"
    exit 0
}

# _pi_hl_no_xserver() - the pre-requisite check failed. Installer mode:
# warn (non-fatal) and exit 0 - the offline clone normally has no X
# server yet and no network either, so the rest of the task would only
# fail again; a hard exit would abort stage 7 under the installer's
# set -e. Standalone mode: the booted system is the real target and a
# missing X server is a true pre-requisite violation (this task does
# not install the X server or its drivers) - refuse with a hard
# failure.
_pi_hl_no_xserver() {
    local hl_reason
    hl_reason="$(tail -n 1 "${_HLWM_TMP}" 2>/dev/null)"
    rm -f "${_HLWM_TMP}"
    if [[ "${POST_INSTALL_MODE:-standalone}" == "installer" ]]; then
        log_warn "HLWM install: no X server installed (non-fatal in installer mode, run completes)${hl_reason:+ — ${hl_reason}}"
        exit 0
    fi
    log_error "HLWM install: no X server installed (looked for X on PATH and /usr/sbin/X) - pre-requisite not met, refusing to install (this task does not install the X server or its drivers)"
    exit 1
}

log_info "HLWM install: pre-requisite: an X server binary is already installed (X on PATH, else /usr/sbin/X - the same detection xlibre's start test uses)"
if ! _pi_hl_run sh -c '
    # POSIX sh tests only (this block runs under /bin/sh, which is
    # dash on the installed system): [ -x ], not [[ ]].
    X_BIN="$(command -v X 2>/dev/null || true)"
    if [ -z "${X_BIN}" ]; then
        X_BIN=/usr/sbin/X
    fi
    if [ ! -x "${X_BIN}" ]; then
        echo "no X server binary found (looked for X on PATH and /usr/sbin/X)"
        exit 1
    fi
    echo "X server binary found: ${X_BIN}"
'; then
    _pi_hl_no_xserver
fi
rm -f "${_HLWM_TMP}"

# _pi_hl_resolve_target_user() - resolve the target user: the user
# this run configures (network group add, user-configuration copy,
# chown, zsh login shell). Resolution: the kernel's loginuid of this
# session - the user who actually logged in through a PAM login
# (login, sshd, ...). It is set by pam_loginuid at login and survives
# su/sudo chains (user sudo su; root sudo ./installer).
# 4294967295 (NO_LOGINUID_USER) marks a session with no loginuid - a
# graphical lightdm session has none (lightdm does not load
# pam_loginuid). The uid is resolved on the target (the mounted root's
# /etc/passwd in installer mode, /etc/passwd in standalone mode): the
# user may have been created there and not exist on the live ISO. No
# usable loginuid: the elogind session user (loginctl): XDG_SESSION_ID
# when set, else - sudo strips it from its environment (env_reset, not
# in the default env_keep) - the session is discovered: the non-root
# sessions bound to a seat (a graphical login; tty and headless
# sessions have no seat). Zero or several distinct candidates:
# ambiguous, treated as no user. No user resolved at all: no fallback -
# the result is "" (the caller warns and skips).
#
# Host-side session context (loginuid / loginctl - the live system in
# installer mode) + the target's passwd; sets hlwm_target_user.
_pi_hl_resolve_target_user() {
    local hlwm_login_uid hlwm_session_user hlwm_seat_users hlwm_seat_count hlwm_seat_list
    hlwm_target_user=""
    hlwm_login_uid="$(cat /proc/self/loginuid 2>/dev/null || true)"
    if [ -n "${hlwm_login_uid}" ] && [ "${hlwm_login_uid}" != "4294967295" ]; then
        hlwm_target_user="$(awk -F: -v u="${hlwm_login_uid}" '$3 == u { print $1; exit }' "${ROOT_DIR}/etc/passwd" 2>/dev/null || true)"
    fi
    if [ -z "${hlwm_target_user}" ] && command -v loginctl >/dev/null 2>&1; then
        if [ -n "${XDG_SESSION_ID:-}" ]; then
            hlwm_session_user="$(loginctl show-session "${XDG_SESSION_ID}" -p Name --value 2>/dev/null || true)"
            if [ -n "${hlwm_session_user}" ] && [ "${hlwm_session_user}" != "root" ]; then
                hlwm_target_user="${hlwm_session_user}"
            fi
        else
            # sudo strips XDG_SESSION_ID: discover the graphical session
            # instead. loginctl list-sessions columns (this elogind):
            # SESSION UID USER SEAT TTY; SEAT/TTY may be empty, so the
            # seat is column 4 when present. A graphical (seat-bound)
            # session; tty and headless sessions have no seat.
            hlwm_seat_users="$(loginctl list-sessions --no-legend 2>/dev/null | awk '$3 != "root" && $4 ~ /^seat[0-9]+$/ { print $3 }' | sort -u || true)"
            hlwm_seat_count="$(printf '%s\n' "${hlwm_seat_users}" | grep -c . || true)"
            if [ "${hlwm_seat_count}" -eq 1 ]; then
                hlwm_target_user="${hlwm_seat_users}"
            elif [ "${hlwm_seat_count}" -gt 1 ]; then
                # intentional word split: usernames contain no spaces
                # shellcheck disable=SC2086
                hlwm_seat_list="$(printf '%s ' ${hlwm_seat_users})"
                log_warn "HLWM install: several graphical (seat-bound) sessions from different users (${hlwm_seat_list% }) - the target user is ambiguous"
            fi
        fi
    fi
}

log_info "HLWM install: update the already-installed system (xbps-install -Suy - sync the repository index + update all installed packages)"
if ! _pi_hl_run xbps-install -Suy; then
    _pi_hl_fail "update installed packages"
fi
rm -f "${_HLWM_TMP}"

log_info "HLWM install: install the base packages from the official Void repository"
if ! _pi_hl_run xbps-install -Suy dbus elogind polkit lxqt-policykit lightdm lightdm-gtk-greeter dot-xsession kitty rofi CopyQ libnotify dunst hsetroot feh picom jq \
    libayatana-appindicator qt5ct qt6ct xdg-desktop-portal xdg-desktop-portal-lxqt \
    xdg-desktop-portal-gtk papirus-icon-theme terminus-font font-iosevka \
    nerd-fonts-ttf; then
    _pi_hl_fail "install base packages"
fi
rm -f "${_HLWM_TMP}"

log_info "HLWM install: configure fonts (system fontconfig: enable bitmaps via 70-yes-bitmaps.conf, drop 70-no-bitmaps-except-emoji.conf, rebuild the font cache)"
if ! _pi_hl_run sh -c '
    # POSIX sh block (runs under /bin/sh, which is dash on the
    # installed system). No sudo: pi_run already runs as root
    # (chroot in installer mode, directly in standalone mode).
    set -e
    ln -sf /usr/share/fontconfig/conf.avail/70-yes-bitmaps.conf /etc/fonts/conf.d/
    rm -f /etc/fonts/conf.d/70-no-bitmaps-except-emoji.conf
    fc-cache -fv
'; then
    _pi_hl_fail "configure fonts"
fi
rm -f "${_HLWM_TMP}"

log_info "HLWM install: xbps-install -Suy herbstluftwm eww (install herbstluftwm + eww from the official Void repository)"
if ! _pi_hl_run xbps-install -Suy herbstluftwm eww; then
    _pi_hl_fail "xbps-install -Suy herbstluftwm eww"
fi
rm -f "${_HLWM_TMP}"

log_info "HLWM install: verify: herbstluftwm and eww binaries are on PATH"
if ! _pi_hl_run sh -c 'command -v herbstluftwm >/dev/null && command -v eww >/dev/null'; then
    _pi_hl_fail "verify binaries"
fi
rm -f "${_HLWM_TMP}"

log_info "HLWM install: install audio support packages (pipewire, wireplumber, wireplumber-elogind, alsa-pipewire, pulsemixer, rtkit, alsa-utils) from the official Void repository"
if ! _pi_hl_run xbps-install -Suy pipewire wireplumber wireplumber-elogind alsa-pipewire pulsemixer rtkit alsa-utils; then
    _pi_hl_fail "install audio support packages"
fi
rm -f "${_HLWM_TMP}"

log_info "HLWM install: configure audio support (enable WirePlumber + pipewire-pulse in PipeWire via the sample config symlinks; redirect ALSA to PipeWire via the alsa.conf.d symlinks)"
if ! _pi_hl_run sh -c '
    # POSIX sh block (runs under /bin/sh, which is dash on the
    # installed system). No sudo: pi_run already runs as root
    # (chroot in installer mode, directly in standalone mode).
    set -e
    # PipeWire: enable the WirePlumber and pipewire-pulse sample
    # configs (idempotent: -f replaces an existing symlink on
    # re-run).
    mkdir -p /etc/pipewire/pipewire.conf.d
    ln -sf /usr/share/examples/wireplumber/10-wireplumber.conf /etc/pipewire/pipewire.conf.d/
    ln -sf /usr/share/examples/pipewire/20-pipewire-pulse.conf /etc/pipewire/pipewire.conf.d/
    # ALSA: redirect to PipeWire (idempotent: -f replaces an
    # existing symlink on re-run).
    mkdir -p /etc/alsa/conf.d
    ln -sf /usr/share/alsa/alsa.conf.d/50-pipewire.conf /etc/alsa/conf.d/
    ln -sf /usr/share/alsa/alsa.conf.d/99-pipewire-default.conf /etc/alsa/conf.d/
'; then
    _pi_hl_fail "configure audio support"
fi
rm -f "${_HLWM_TMP}"

log_info "HLWM install: install storage utility packages (hdparm, udisks2, udiskie, dosfstools, exfatprogs, ntfs-3g) from the official Void repository"
if ! _pi_hl_run xbps-install -Suy hdparm udisks2 udiskie dosfstools exfatprogs ntfs-3g; then
    _pi_hl_fail "install storage utility packages"
fi
rm -f "${_HLWM_TMP}"

log_info "HLWM install: configure locales (read LANG + LC_* values from the opinionated .profile, enable the deduplicated set in /etc/default/libc-locales, regenerate the locale database)"

# Extract the locale values from the .profile (host-side: the asset lives in
# the repo, not on the target). The values almost always repeat (LANG and
# several LC_* share one value), so deduplicate to the unique set.
locale_list=""
if [ -f "${SELF_DIR}/../assets/opinionated_hlwm/.profile" ]; then
    # The no-match grep returns 1; guard with || true so a value-less
    # .profile does not abort the script under set -euo pipefail.
    locale_list="$(grep -oE '(LANG|LC_[A-Z]+)="[^"]+"' "${SELF_DIR}/../assets/opinionated_hlwm/.profile" 2>/dev/null \
        | sed -E 's/^[A-Z_]+="//; s/"$//' \
        | sort -u \
        | tr '\n' ' ' || true)"
else
    log_warn "HLWM install: locale source file not found: ${SELF_DIR}/../assets/opinionated_hlwm/.profile"
fi

if [ -z "${locale_list}" ]; then
    log_warn "HLWM install: no locale values found in the .profile; skipping locale configuration."
elif [ ! -f "${ROOT_DIR}/etc/default/libc-locales" ]; then
    log_warn "HLWM install: libc-locales not found at ${ROOT_DIR}/etc/default/libc-locales; skipping locale configuration."
else
    log_info "HLWM install: locales to enable: ${locale_list}"
    # Escape the dots so each locale is matched as a fixed string (not a
    # regex) when un-commenting lines in libc-locales.
    esc_locale_list="${locale_list//./\\.}"

    # Uncomment the locale lines (per-locale: a missing line warns only; a
    # hard sed failure stops the run via _pi_hl_fail).
    if ! _pi_hl_run sh -c '
        LOCALE_FILE=/etc/default/libc-locales
        rc=0
        for loc in $1; do
            # loc is dot-escaped (en_US\.UTF-8) for the regex match; derive a
            # clean value (en_US.UTF-8) for the human-readable log messages.
            loc_clean="$(printf "%s\n" "$loc" | sed "s/\\\\././g")"
            if ! grep -qi "^[#[:space:]]*${loc}\$" "${LOCALE_FILE}"; then
                echo "WARN: no line matched for locale ${loc_clean}"
            fi
            if ! sed -E -i "/^[#[:space:]]*${loc}([[:space:]].*)?\$/I s/^[#[:space:]]*//" "${LOCALE_FILE}"; then
                echo "ERROR: sed failed for locale ${loc_clean}"
                rc=1
            fi
        done
        exit $rc
    ' _ "${esc_locale_list}"; then
        _pi_hl_fail "uncomment locales in libc-locales"
    fi
    rm -f "${_HLWM_TMP}"

    # Regenerate the locale database so the enabled locales are actually
    # built.
    if ! _pi_hl_run xbps-reconfigure -f glibc-locales; then
        _pi_hl_fail "xbps-reconfigure glibc-locales"
    fi
    rm -f "${_HLWM_TMP}"
fi

log_info "HLWM install: install keyboard configuration packages (fcitx5, fcitx5-gtk, fcitx5-gtk+3, fcitx5-qt5, fcitx5-configtool) from the official Void repository"
if ! _pi_hl_run xbps-install -Suy fcitx5 fcitx5-gtk fcitx5-gtk+3 fcitx5-qt5 fcitx5-configtool; then
    _pi_hl_fail "install keyboard configuration packages"
fi
rm -f "${_HLWM_TMP}"

log_info "HLWM install: install the GTK themes (copy the contents of assets/opinionated_hlwm/themes/ into ${ROOT_DIR}/usr/share/themes - host-side: the assets live in the repo, not on the target; a minimal index.theme is generated when a theme lacks one, which GTK requires to list the theme)"
themes_src="${SELF_DIR}/../assets/opinionated_hlwm/themes"
themes_dest="${ROOT_DIR}/usr/share/themes"
if [[ ! -d "${themes_src}" ]]; then
    _pi_hl_fail "install GTK themes (source not found: ${themes_src})"
fi
mkdir -p "${themes_dest}"
_HLWM_TMP="$(mktemp)"
if ! cp -rf "${themes_src}/." "${themes_dest}/" 2>&1 | tee "${_HLWM_TMP}"; then
    _pi_hl_fail "install GTK themes"
fi
# The repo's theme directories ship without an index.theme; GTK only
# lists a theme directory that has one, so generate a minimal one when
# the copy did not bring one (a repo-provided index.theme wins).
for theme_dir in "${themes_dest}"/*/; do
    [[ -d "${theme_dir}" ]] || continue
    theme_name="$(basename "${theme_dir}")"
    if [[ ! -f "${theme_dir}/index.theme" ]]; then
        printf "[Theme]\nName=%s\nThemeType=standard\n" "${theme_name}" > "${theme_dir}/index.theme"
        log_info "HLWM install: generated missing index.theme for ${theme_name}"
    fi
done
rm -f "${_HLWM_TMP}"

log_info "HLWM install: configure the lightdm-gtk-greeter appearance in /etc/lightdm/lightdm-greeter.conf (theme-name Squared-nord, icon-theme-name Papirus-Dark, cursor-theme-name Adwaita, cursor-theme-size 24, font-name Iosevka Term 10, in the first uncommented [greeter] section - a commented # [greeter] example block is not a section and its commented key lines are left untouched when outside the section; an existing key line inside the section (commented or uncommented) is replaced in place, a missing key inserted at the end of the section, a [greeter] section appended when the file has no uncommented one, the file created when absent)"
if ! _pi_hl_run sh -c '
    # POSIX sh (this block runs under /bin/sh, which is dash on the
    # installed system). No sudo: pi_run already runs as root
    # (chroot in installer mode, directly in standalone mode).
    set -e
    CONF=/etc/lightdm/lightdm-gtk-greeter.conf
    mkdir -p /etc/lightdm
    [ -f "${CONF}" ] || echo "# lightdm-gtk-greeter appearance (voidful)" > "${CONF}"
    # set_conf: set key = value in the first uncommented [greeter]
    # section (INI format; a commented # [greeter] example block is
    # not a section and is left untouched, including its commented
    # key lines when they sit outside the section): an existing key
    # line inside the section (commented or uncommented) is replaced
    # in place; a missing key is inserted at the end of the section
    # (before the next section header, or at EOF when it is the last
    # section); when the file has no uncommented [greeter] section,
    # one is appended at the end of the file.
    set_conf() {
        key="$1"
        val="$2"
        if awk -v key="${key}" -v val="${val}" "
            \$0 ~ /^[[:space:]]*\\[/ {
                if (pending) {
                    if (!seen) print key \" = \" val
                    done = 1
                }
                s = \$0
                sub(/^[[:space:]]*\\[/, \"\", s)
                sub(/\\].*$/, \"\", s)
                pending = (s == \"greeter\" && !done)
                print
                next
            }
            pending && !seen && \$0 ~ \"^#?[[:space:]]*\" key \"[[:space:]]*=\" {
                print key \" = \" val
                seen = 1
                next
            }
            { print }
            END {
                if (pending && !seen) print key \" = \" val
                if (!pending && !done) { print \"\"; print \"[greeter]\"; print key \" = \" val }
            }
        " "${CONF}" > "${CONF}.new"; then
            mv "${CONF}.new" "${CONF}"
        else
            rm -f "${CONF}.new"
            exit 1
        fi
    }
    set_conf theme-name "Squared-nord"
    set_conf icon-theme-name "Papirus-Dark"
    set_conf cursor-theme-name "Adwaita"
    set_conf cursor-theme-size "24"
    set_conf font-name "Iosevka Term 10"
'; then
    _pi_hl_fail "configure lightdm-gtk-greeter appearance"
fi
rm -f "${_HLWM_TMP}"

log_info "HLWM install: install screen-saver packages (xscreensaver, xscreensaver-elogind) from the official Void repository"
if ! _pi_hl_run xbps-install -Suy xscreensaver xscreensaver-elogind; then
    _pi_hl_fail "install screen-saver packages"
fi
rm -f "${_HLWM_TMP}"

log_info "HLWM install: install the xscreensaver suspend hook (copy assets/opinionated_hlwm/xscreensaver/etc/zzz.d/suspend/01-xscreensaver to ${ROOT_DIR}/etc/zzz.d/suspend/ and symlink it as ${ROOT_DIR}/etc/elogind/system-sleep/10-xscreensaver.sh - host-side: the asset lives in the repo, not on the target; the hook locks an active X11 XScreenSaver session before system suspend)"
suspend_hook_src="${SELF_DIR}/../assets/opinionated_hlwm/xscreensaver/etc/zzz.d/suspend/01-xscreensaver"
if [[ ! -f "${suspend_hook_src}" ]]; then
    _pi_hl_fail "install xscreensaver suspend hook (source not found: ${suspend_hook_src})"
fi
mkdir -p "${ROOT_DIR}/etc/zzz.d/suspend"
_HLWM_TMP="$(mktemp)"
if ! cp -f "${suspend_hook_src}" "${ROOT_DIR}/etc/zzz.d/suspend/01-xscreensaver" 2>&1 | tee "${_HLWM_TMP}"; then
    _pi_hl_fail "install xscreensaver suspend hook"
fi
# elogind's system-sleep hook directory (the installed system runs
# elogind, not zzz.d alone): a symlink to the copied hook so the
# lock-on-suspend hook is picked up by elogind too (idempotent: -f
# replaces an existing link on re-run).
mkdir -p "${ROOT_DIR}/etc/elogind/system-sleep"
if ! ln -sf /etc/zzz.d/suspend/01-xscreensaver "${ROOT_DIR}/etc/elogind/system-sleep/10-xscreensaver.sh" 2>&1 | tee "${_HLWM_TMP}"; then
    _pi_hl_fail "install xscreensaver suspend hook (elogind system-sleep symlink)"
fi
rm -f "${_HLWM_TMP}"

log_info "HLWM install: install network management packages (NetworkManager, network-manager-applet) from the official Void repository + add the resolved target user to the 'network' group (user-level NetworkManager control: nmcli)"
if ! _pi_hl_run xbps-install -Suy NetworkManager network-manager-applet; then
    _pi_hl_fail "install network management packages"
fi
rm -f "${_HLWM_TMP}"
# The resolved target user needs the 'network' group for user-level
# NetworkManager control (nmcli): add it on the target (idempotent:
# -a appends, a re-run is a no-op). No user resolved: warn + skip
# (consistent with the user-configuration step below).
_pi_hl_resolve_target_user
if [ -n "${hlwm_target_user}" ]; then
    if ! _pi_hl_run usermod -aG network "${hlwm_target_user}"; then
        _pi_hl_fail "add ${hlwm_target_user} to the network group"
    fi
    rm -f "${_HLWM_TMP}"
else
    log_warn "HLWM install: no target user could be resolved - skipping the network group add"
fi

log_info "HLWM install: disable the live-ISO default network services (dhcpcd, wpa_supplicant) and enable runit services: dbus, polkitd, lightdm, NetworkManager (symlink /etc/sv/<name> into /var/service/ - idempotent; a missing service directory is skipped with a note, no dangling symlink)"
if ! _pi_hl_run sh -c '
    # POSIX sh tests only (this block runs under /bin/sh, which is
    # dash on the installed system): [ -d ], not [[ ]].
    rc=0
    # NetworkManager replaces the live-ISO default network services:
    # disable them before enabling any service (a service that is not
    # enabled is skipped with a note).
    for svc in dhcpcd wpa_supplicant; do
        if [ -e "/var/service/${svc}" ] || [ -L "/var/service/${svc}" ]; then
            if ! rm -f "/var/service/${svc}"; then
                echo "failed to disable service ${svc}"
                rc=1
            else
                echo "disabled service ${svc}"
            fi
        else
            echo "service ${svc} not enabled, nothing to disable"
        fi
    done
    for svc in dbus polkitd lightdm NetworkManager; do
        if [ ! -d "/etc/sv/${svc}" ]; then
            echo "/etc/sv/${svc} not found (package not installed?), skipping ${svc}"
            continue
        fi
        if ! ln -sfn "/etc/sv/${svc}" "/var/service/${svc}"; then
            echo "failed to enable service ${svc}"
            rc=1
        else
            echo "enabled service ${svc}"
        fi
    done
    exit $rc
'; then
    _pi_hl_fail "disable dhcpcd + wpa_supplicant and enable services (dbus, polkitd, lightdm, NetworkManager)"
fi
rm -f "${_HLWM_TMP}"

log_info "HLWM install: copy the opinionated user configuration to the target user's home (the .config and .local trees + the dotfiles from assets/opinionated_hlwm - host-side copy from the repo assets, not on the target; nothing that already exists in the home is overwritten - dotfiles are checked at the top level, .config and .local per child down to the bottom of the tree - the skipped ones are listed in a warning; the target user is the one resolved by the network management step above (kernel's loginuid of this session - the user who actually logged in, surviving su/sudo chains - else the elogind session user - XDG_SESSION_ID when set, else the graphical session bound to a seat, since sudo strips XDG_SESSION_ID); no user resolved: warn + nothing is copied; the home is resolved on the target and the ownership handed over target-side so a user that only exists on the target, e.g. created by the installer's chroot configuration, resolves; when zsh is missing on the target the utils post-install task is run first and waited for (zsh + plugins + fzf + utilities - zsh is not part of this task), then the login shell is set to zsh target-side via usermod, skipped with a note when the user is not on the target yet or zsh is still missing after that)"
# The target user is resolved by _pi_hl_resolve_target_user() in the
# network management step above (sets hlwm_target_user - "" when no
# user resolved). hlwm_current_user: the user this script runs as
# (root under sudo) - the chown below is skipped when it is the
# target user.
hlwm_current_user="$(id -un)"
if [ -n "${hlwm_target_user}" ]; then
    # Resolve the target user's home on the TARGET (the target's passwd
    # via the mounted root in installer mode, /etc/passwd in
    # standalone): the user may have been created there and not exist
    # on the live ISO. Missing user: /home/<user> fallback with a
    # warning (ownership cannot be handed over yet, see below).
    hlwm_user_known=0
    hlwm_user_home="$(awk -F: -v u="${hlwm_target_user}" '$1 == u { print $6; exit }' "${ROOT_DIR}/etc/passwd" 2>/dev/null || true)"
    if [ -n "${hlwm_user_home}" ]; then
        hlwm_user_known=1
    else
        hlwm_user_home="/home/${hlwm_target_user}"
        log_warn "HLWM install: user ${hlwm_target_user} not found in ${ROOT_DIR}/etc/passwd; defaulting to ${hlwm_user_home}"
    fi
    hlwm_home="${ROOT_DIR%/}${hlwm_user_home}"
    mkdir -p "${hlwm_home}"
    _HLWM_TMP="$(mktemp)"
    # Nothing that already exists in the home is overwritten (a re-run,
    # or a user who keeps their own config, must not clobber it); the
    # skipped ones are listed in a warning after the copy.
    #   - dotfile: checked at the top level (the file itself)
    #   - .config / .local: checked per child, down to the bottom of the
    #     tree - each existing path (file or directory) is skipped and
    #     recorded, each missing one is copied (missing parents are
    #     created with mkdir -p first; find lists a directory before its
    #     contents, so parents are ready before their children)
    hlwm_skipped=""
    for hl_asset in .Xresources .profile .xinitrc .xprofile .xscreensaver .xsession .zprofile .zshrc; do
        if [ -e "${hlwm_home}/${hl_asset}" ]; then
            hlwm_skipped="${hlwm_skipped} ${hl_asset}"
        elif ! cp -rf "${SELF_DIR}/../assets/opinionated_hlwm/${hl_asset}" "${hlwm_home}/" 2>&1 | tee "${_HLWM_TMP}"; then
            _pi_hl_fail "copy ${hl_asset} to ${hlwm_home}"
        fi
    done
    for hl_asset in .config .local; do
        hlwm_tree_src="${SELF_DIR}/../assets/opinionated_hlwm/${hl_asset}"
        hlwm_tree_dest="${hlwm_home}/${hl_asset}"
        if [ ! -d "${hlwm_tree_src}" ]; then
            _pi_hl_fail "copy ${hl_asset} to ${hlwm_home} (asset missing: ${hlwm_tree_src})"
        elif [ ! -e "${hlwm_tree_dest}" ] && [ ! -L "${hlwm_tree_dest}" ]; then
            # dest absent: copy the whole tree in one go
            if ! cp -rf "${hlwm_tree_src}" "${hlwm_home}/" 2>&1 | tee "${_HLWM_TMP}"; then
                _pi_hl_fail "copy ${hl_asset} to ${hlwm_home}"
            fi
        else
            # dest exists: per-child check, down to the bottom of the tree
            hlwm_tree_fail=0
            while IFS= read -r hl_path; do
                hl_rel="${hl_path#"${hlwm_tree_src}"/}"
                if [ -e "${hlwm_tree_dest}/${hl_rel}" ] || [ -L "${hlwm_tree_dest}/${hl_rel}" ]; then
                    hlwm_skipped="${hlwm_skipped} ${hl_rel}"
                elif [ -d "${hl_path}" ]; then
                    if ! mkdir -p "${hlwm_tree_dest}/${hl_rel}"; then
                        hlwm_tree_fail=1
                    fi
                elif ! cp -rf "${hl_path}" "${hlwm_tree_dest}/${hl_rel}" 2>&1 | tee "${_HLWM_TMP}"; then
                    hlwm_tree_fail=1
                fi
            done < <(find "${hlwm_tree_src}" -mindepth 1)
            if [ "${hlwm_tree_fail}" -eq 1 ]; then
                _pi_hl_fail "copy ${hl_asset} to ${hlwm_home}"
            fi
        fi
    done
    if [ -n "${hlwm_skipped}" ]; then
        log_warn "HLWM install: not copied (already exist in ${hlwm_home}):${hlwm_skipped}"
    fi
    # The copy ran as the script's user (root under sudo, root in
    # installer mode); hand the files to the target user TARGET-side
    # (chroot in installer mode, directly in standalone) - a host-side
    # chown would not resolve a user that only exists on the target.
    # The group is the user's primary group on the TARGET (a chown
    # with only a user would keep the group the host-side copy
    # created the files with - root's under sudo; the group is
    # resolved target-side for the same reason as the user). Skipped
    # when the copy ran as the target user itself, or when the user
    # is not on the target yet (the missing-home warning above
    # already fired; there is nothing to hand the files to).
    if [ "${hlwm_user_known}" -eq 1 ] && [ "${hlwm_current_user}" != "${hlwm_target_user}" ]; then
        hlwm_target_group="$(pi_run id -gn "${hlwm_target_user}" 2>/dev/null || true)"
        if [ -n "${hlwm_target_group}" ]; then
            if ! _pi_hl_run chown -R "${hlwm_target_user}:${hlwm_target_group}" "${hlwm_user_home}"; then
                _pi_hl_fail "chown user configuration to ${hlwm_target_user}"
            fi
        else
            log_warn "HLWM install: could not resolve the primary group of ${hlwm_target_user} on the target - chown with the user only (the group is left as the host-side copy set it)"
            if ! _pi_hl_run chown -R "${hlwm_target_user}" "${hlwm_user_home}"; then
                _pi_hl_fail "chown user configuration to ${hlwm_target_user}"
            fi
        fi
    fi
    # Set the target user's login shell to /bin/zsh (the opinionated
    # dotfiles are a zsh setup: .zshrc + .zprofile). The shell is
    # addressed by its fixed path /bin/zsh, not detected on PATH. zsh
    # is not part of this task: the utils post-install task installs
    # it (zsh + plugins + fzf + utilities, one xbps transaction). When
    # /bin/zsh is missing on the target, that task is run and waited
    # for before the login shell is applied (it is non-fatal: a failed
    # run - no network in installer mode - warns and exits 0, the
    # binary is then re-checked in the usermod step, which skips with
    # a note when it is still missing - a missing binary would leave
    # the user with a dead login shell). Skipped when the user is not
    # on the target yet (nothing to apply it to). usermod runs on the
    # target (chroot in installer mode, directly in standalone) - the
    # user may exist only there.
    if [ "${hlwm_user_known}" -eq 1 ]; then
        if ! _pi_hl_run sh -c '[ -x /bin/zsh ]'; then
            log_info "HLWM install: /bin/zsh not found on the target - running the utils post-install task (zsh + plugins + fzf + utilities) and waiting for it to complete"
            bash "${SELF_DIR}/utils.sh" || true # the task is non-fatal: a failure (no network in installer mode) warns inside it and exits 0; its return value never interrupts this task
        fi
        if ! _pi_hl_run sh -c '
            # POSIX sh (runs under /bin/sh, which is dash on the
            # installed system). No sudo: pi_run already runs as root.
            set -e
            if [ ! -x /bin/zsh ]; then
                echo "/bin/zsh still not found on the target - not changing the login shell (it stays the current one)"
                exit 0
            fi
            usermod -s /bin/zsh "$1"
            echo "login shell set to /bin/zsh"
        ' _ "${hlwm_target_user}"; then
            _pi_hl_fail "set ${hlwm_target_user}'s login shell to /bin/zsh"
        fi
    fi
    rm -f "${_HLWM_TMP}"
else
    log_warn "HLWM install: no target user could be resolved (no usable loginuid - e.g. a lightdm session without pam_loginuid - and no single graphical (seat-bound) elogind session) - nothing was copied to a user's home"
fi

if [ -n "${hlwm_target_user}" ]; then
    hlwm_done_user="user ${hlwm_target_user} in the network group; user configuration copied to ${hlwm_target_user}'s home at ${hlwm_home}"
else
    hlwm_done_user="user configuration not copied (no target user resolved)"
fi
log_success "HLWM install: complete (base packages + herbstluftwm + eww + audio support + storage utilities + keyboard configuration + screen-saver + network management installed; fonts + audio + appearance + screen-saver configured - GTK themes + lightdm-gtk-greeter + xscreensaver suspend hook; dhcpcd + wpa_supplicant disabled, dbus, polkitd, lightdm, NetworkManager enabled; ${hlwm_done_user})"
