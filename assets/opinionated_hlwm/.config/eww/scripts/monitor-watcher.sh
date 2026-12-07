#!/usr/bin/env bash
SYNC_SCRIPT="$HOME/.config/eww/scripts/sync-monitors.sh"

"$SYNC_SCRIPT"

herbstclient --idle '(monitor_added|monitor_removed|monitor_changed)' | while read -r _; do
    "$SYNC_SCRIPT"
done
