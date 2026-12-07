#!/usr/bin/env bash

if ! pgrep -x eww > /dev/null; then
    eww daemon &
    sleep 0.3
fi

for win in $(eww active-windows | grep '^bar_'); do
    eww close "$win"
done

FIRST=true
for mon in $(herbstclient list_monitors | cut -d: -f1); do
    herbstclient pad "$mon" 24 0 0 0
    eww open bar --id "bar_${mon}" --arg "mon=${mon}" --arg "show_tray=${FIRST}"
    FIRST=false
done

hsetroot -add '#242933' -add '#2e3440' -add '#3b4252' -gradient 135
if [ -n "${WALLPAPER_IMG:-}" ]; then
    feh --bg-scale "$WALLPAPER_IMG"
fi

