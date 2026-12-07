#!/usr/bin/env bash

SINK="@DEFAULT_AUDIO_SINK@"
SOURCE="@DEFAULT_AUDIO_SOURCE@"

case "$1" in
  up)
    wpctl set-mute "$SINK" 0
    wpctl set-volume -l 1.0 "$SINK" "${2:-5}%+"
    ;;
  down)
    wpctl set-mute "$SINK" 0
    wpctl set-volume "$SINK" "${2:-5}%-"
    ;;
  mute)
    wpctl set-mute "$SINK" toggle
    ;;
  mic-mute)
    wpctl set-mute "$SOURCE" toggle
    mic_status=$(wpctl get-volume "$SOURCE")
    mic_vol=$(awk '{print int($2 * 100 + 0.5)}' <<< "$mic_status")

    if grep -q "\[MUTED\]" <<< "$mic_status"; then
      notify-send -u low -t 1500 \
        -h string:x-dunst-stack-tag:mic \
        "Microphone" "Muted (${mic_vol}%)"
    else
      notify-send -u low -t 1500 \
        -h string:x-dunst-stack-tag:mic \
        "Microphone" "Active (${mic_vol}%)"
    fi
    exit 0
    ;;
  *)
    exit 1
    ;;
esac

# Read updated volume and mute state (+0.5 avoids float truncation like 28.99 -> 28)
status=$(wpctl get-volume "$SINK")
vol=$(awk '{print int($2 * 100 + 0.5)}' <<< "$status")

if grep -q "\[MUTED\]" <<< "$status"; then
  notify-send -u low -t 1500 \
    -h string:x-dunst-stack-tag:audio \
    -h int:value:0 \
    "Audio" "Muted (${vol}%)"
else
  notify-send -u low -t 1500 \
    -h string:x-dunst-stack-tag:audio \
    -h int:value:"$vol" \
    "Audio" "Volume: ${vol}%"
fi
