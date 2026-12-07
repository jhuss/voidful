#!/usr/bin/env bash

set -euo pipefail

THEME="$HOME/.config/rofi/nord-dark-notifications.rasi"

for cmd in dunstctl jq rofi date awk; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        notify-send -u critical "Dunst History" "Missing dependency: $cmd"
        exit 1
    fi
done

history_json=$(dunstctl history)
count=$(printf '%s' "$history_json" | jq '.data[0] | length')

if [ "$count" -eq 0 ]; then
    rofi -dmenu -p "Notifications" \
        -theme "$THEME" \
        -theme-str 'window { width: 320px; } listview { lines: 1; } element-icon { size: 16px; }' \
        <<< "No notifications in history" >/dev/null
    exit 0
fi

now_epoch=$(date +%s)
uptime_sec=$(awk '{print int($1)}' /proc/uptime)
boot_epoch=$((now_epoch - uptime_sec))

set +e
selected=$(printf '%s' "$history_json" | jq -j --argjson boot "$boot_epoch" '
  (.data[0] | sort_by(-.id.data)[]) |
  (.id.data | tostring) as $id |
  ($boot + ((.timestamp.data / 1000000) | floor) | strflocaltime("%d/%m/%Y %H:%M:%S")) as $ts |
  (.appname.data // "System" | gsub("[\r\n]+"; " ") | @html) as $app |
  (.summary.data // "" | gsub("[\r\n]+"; " ") | @html) as $sum |
  (
    .body.data // "" | gsub("\r"; "") | sub("\n+$"; "") | split("\n") |
    if . == [""] then ""
    elif length > 2 then ([.[0], (.[1] + " …")] | join("\n") | @html)
    else (join("\n") | @html)
    end
  ) as $body |
  (.icon_path.data // "") as $raw_icon |
  (if $raw_icon != "" then $raw_icon else "dialog-information" end) as $icon |
  "<span size=\"small\" foreground=\"#81a1c1\">[\($id)] \($app) • \($ts)</span>" +
  (if $sum != "" then "\n<b>\($sum)</b>" else "" end) +
  (if $body != "" then "\n\($body)" else "" end) +
  "\u0000icon\u001f\($icon)\u001e"
' | rofi -dmenu -i -show-icons -markup-rows \
    -sep '\x1e' \
    -p "Notifications ($count)" \
    -mesg "Enter: re-open  |  Alt+c: clear all" \
    -kb-custom-1 "Alt+c" \
    -no-custom \
    -theme "$THEME")
exit_code=$?
set -e

if [ "$exit_code" -eq 10 ]; then
    dunstctl history-clear
    exit 0
elif [ "$exit_code" -ne 0 ]; then
    exit 0
fi

notif_id=$(printf '%s' "$selected" | sed -n '1s/.*\[\([0-9]\+\)\].*/\1/p')
if [ -n "$notif_id" ]; then
    dunstctl history-pop "$notif_id"
fi
