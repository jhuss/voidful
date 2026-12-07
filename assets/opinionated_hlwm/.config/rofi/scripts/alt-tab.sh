#!/usr/bin/env bash
# alt-tab.sh
# alt+tab with rofi: lists all windows of the current tag — including
# minimized ones (herbstluftwm's cycle_all always skips them, see the
# man page). The focused window is preselected; choosing a window
# focuses it (restoring it if it was minimized). Minimized windows
# carry a "min" prefix.
set -euo pipefail

hc() { herbstclient "$@"; }

THEME="$HOME/.config/rofi/nord-dark-menu.rasi"
TAG="$(hc attr monitors.focus.tag)"
FOCUS="$(hc attr clients.focus.winid || true)"

# list_clients --title: "<winid> <title>" per line (any whitespace separator)
mapfile -t LINES < <(hc list_clients --tag="$TAG" --title)
N=${#LINES[@]}
[ "$N" -eq 0 ] && exit 0

IDX=-1
LIST=""
for i in "${!LINES[@]}"; do
    read -r WINID TITLE <<< "${LINES[$i]}"
    if [ -z "$TITLE" ]; then
        TITLE="(untitled)"
    fi
    # a tab in the title would shift the hidden winid column
    TITLE="${TITLE//$'\t'/ }"
    MIN="$(hc attr "clients.${WINID}.minimized" 2>/dev/null || echo "false")"
    if [ "$MIN" = "true" ]; then
        TITLE="min ${TITLE}"
    fi
    if [ -n "$FOCUS" ] && [ "$WINID" = "$FOCUS" ]; then
        IDX="$i"
    fi
    # column 2 (winid) is never displayed: rofi -display-columns 1
    LIST+="${TITLE}"$'\t'"${WINID}"$'\n'
done

# rofi 2.0: on accept the full raw line is printed (default -format 's');
# on cancel nothing is printed and the exit code is 1
if [ "$IDX" -ge 0 ]; then
    SEL="$(printf '%s' "$LIST" | rofi -dmenu -i -sync -p "Windows" \
        -selected-row "$IDX" -display-columns 1 \
        -theme "$THEME" \
        -theme-str 'window {width: 320px;}' || true)"
else
    SEL="$(printf '%s' "$LIST" | rofi -dmenu -i -sync -p "Windows" \
        -display-columns 1 \
        -theme "$THEME" \
        -theme-str 'window {width: 320px;}' || true)"
fi
[ -n "$SEL" ] || exit 0
case "$SEL" in
    *$'\t'*) ;;    # a list row was selected
    *) exit 0 ;;   # a custom typed entry: ignore
esac

# the winid is the last tab-separated field of the selected row
WINID="${SEL##*$'\t'}"

hc chain , set_attr "clients.${WINID}.minimized" false , jumpto "$WINID"
