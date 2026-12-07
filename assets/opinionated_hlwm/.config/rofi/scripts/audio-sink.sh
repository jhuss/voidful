#!/usr/bin/env bash

# Small delay so GTK/eww releases the right-click X11 pointer grab
sleep 0.15

sinks=$(wpctl status | awk '
  /Sinks:/ { flag=1; next }
  /Sources:|Filters:|Streams:|Video/ { flag=0 }
  flag && /[0-9]+\./ {
    gsub(/^[ │├└─]+/, "")
    sub(/ \[vol:.*\]$/, "")
    print $0
  }
')

if [ -z "$sinks" ]; then
  notify-send -u low -h string:x-dunst-stack-tag:audio "Audio" "No audio output sinks found"
  exit 1
fi

chosen=$(printf '%s\n' "$sinks" | rofi -dmenu -i -no-lazy-grab -p "Audio Output")
[ -z "$chosen" ] && exit 0

clean_choice=$(sed 's/^\*[[:space:]]*//' <<< "$chosen")
sink_id=$(awk -F'.' '{print $1}' <<< "$clean_choice")
sink_name=$(sed 's/^[0-9]\+\.[[:space:]]*//' <<< "$clean_choice")

wpctl set-default "$sink_id"

notify-send -u low -t 2000 \
  -h string:x-dunst-stack-tag:audio \
  "Audio Output" "$sink_name"
