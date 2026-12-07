#!/usr/bin/env bash

WINID="${1:-focus}"

sleep 0.15

if [ "$WINID" = "focus" ]; then
    MON="-1"
else
    MON="-3"
fi

is_floating=$(herbstclient get_attr "clients.${WINID}.floating" 2>/dev/null)
is_fullscreen=$(herbstclient get_attr "clients.${WINID}.fullscreen" 2>/dev/null)
is_minimized=$(herbstclient get_attr "clients.${WINID}.minimized" 2>/dev/null)

[ "$is_floating" = "true" ] && float_label="Tile" || float_label="Floating"
[ "$is_fullscreen" = "true" ] && fs_label="Exit Fullscreen" || fs_label="Fullscreen"
[ "$is_minimized" = "true" ] && min_label="Unminimize" || min_label="Minimize"

action=$(printf "Close\n%s\n%s\n%s" "$float_label" "$fs_label" "$min_label" | \
    rofi -dmenu -i -m "$MON" -p "Window" -theme "$HOME/.config/rofi/nord-dark-menu.rasi" -theme-str 'listview {lines: 4;}')

case "$action" in
    "Close")
        if [ "$WINID" = "focus" ]; then
            herbstclient close
        else
            herbstclient close "$WINID"
        fi
        ;;
    "Floating"|"Tile")
        herbstclient set_attr "clients.${WINID}.floating" toggle
        ;;
    "Fullscreen"|"Exit Fullscreen")
        if [ "$WINID" = "focus" ] || [ "$is_fullscreen" = "true" ]; then
            herbstclient set_attr "clients.${WINID}.fullscreen" toggle
        else
            herbstclient chain , set_attr "clients.${WINID}.fullscreen" true , jumpto "$WINID"
        fi
        ;;
    "Minimize"|"Unminimize")
        if [ "$WINID" = "focus" ] || [ "$is_minimized" != "true" ]; then
            herbstclient set_attr "clients.${WINID}.minimized" toggle
        else
            herbstclient chain , set_attr "clients.${WINID}.minimized" false , jumpto "$WINID"
        fi
        ;;
esac
