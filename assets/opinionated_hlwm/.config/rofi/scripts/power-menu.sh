#!/usr/bin/env bash
# Power menu: rofi (modal, no search field).
# Launched from eww (button in session-control). Each press spawns a
# new rofi process. Close: Escape, right click, click outside the window
# (native in rofi 2.x: click-to-exit) or click on an entry.
# Each option asks for confirmation in a second rofi dialog before executing.
# ONLY set -u: rofi exits with 1 on cancel and that must NOT abort the script.

set -u

THEME="$HOME/.config/rofi/nord-dark-menu.rasi"

rofi_menu() {
    rofi -dmenu \
      -m -1 \
      -no-lazy-grab \
      -hover-select \
      -me-select-entry '' \
      -me-accept-entry MousePrimary \
      -theme "$THEME"
}

confirm() {
    local action="$1"
    sleep 0.12
    case "$(printf '%s\n' "Yes, ${action}" "Cancel" | rofi_menu)" in
        "Yes, ${action}")
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

case "$(printf '%s\n' "Lock" "Quit" "Suspend" "Hibernate" "Reboot" "Power off" | rofi_menu)" in
  "Lock")
      # Lock is non-destructive: no confirmation, straight to xscreensaver.
      xscreensaver-command -lock
      ;;
  "Quit")
      confirm "Quit" && herbstclient quit
      ;;
  "Suspend")
      confirm "Suspend" && loginctl suspend
      ;;
  "Hibernate")
      confirm "Hibernate" && loginctl hibernate
      ;;
  "Reboot")
      confirm "Reboot" && loginctl reboot
      ;;
  "Power off")
      confirm "Power off" && loginctl poweroff
      ;;
esac

# Cancellations (menu or confirmation) -> no action, exit 0.
