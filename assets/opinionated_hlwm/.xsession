#!/bin/sh

# Ensure a single D-Bus session bus for the ENTIRE X11 session
if [ -z "$DBUS_SESSION_BUS_ADDRESS" ] && command -v dbus-run-session >/dev/null 2>&1; then
    exec dbus-run-session "$0" "$@"
fi

# Load graphics variables (~/.xprofile) if display manager didn't
if [ -f "$HOME/.xprofile" ] && [ -z "$XPROFILE_LOADED" ]; then
    . "$HOME/.xprofile"
fi

# Update the D-Bus activation environment (DISPLAY, XAUTHORITY)
if [ -d /etc/X11/xinit/xinitrc.d ]; then
    for f in /etc/X11/xinit/xinitrc.d/?*.sh; do
        [ -x "$f" ] && . "$f"
    done
    unset f
fi

dbus-update-activation-environment DISPLAY XAUTHORITY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE GTK_USE_PORTAL QT_QPA_PLATFORM QT_QPA_PLATFORMTHEME

# Wallpaper image shown by sync-monitors.sh (feh); unset it to keep the hsetroot gradient
# image from: https://raw.githubusercontent.com/D3Ext/aesthetic-wallpapers/main/images/mecha-nostalgia.png
export WALLPAPER_IMG="${WALLPAPER_IMG:-$HOME/.local/share/images/wallpaper.png}"

# Apply X11 font and cursor configuration
[ -f "$HOME/.Xresources" ] && xrdb -merge "$HOME/.Xresources"

# Background session daemons (D-Bus and DISPLAY are already set up)
dunst &
lxqt-policykit-agent &
pipewire &
nm-applet --indicator &
picom --config "$HOME/.config/picom/picom.conf" --backend glx -b
udiskie --no-automount --appindicator --notify --password-prompt "rofi -dmenu -password -p 'Unlock {device_presentation} ({id_type})'" &
copyq &
fcitx5 -d

# Prevent screen blanking and DPMS power-off (optional)
#xset s off && xset s noblank && xset -dpms

# Start XScreenSaver daemon (automatically spawns xscreensaver-systemd for elogind)
if ! pgrep -x xscreensaver >/dev/null 2>&1; then
    xscreensaver -no-splash &
fi

# Run window manager without exec so cleanup runs on logout
herbstluftwm --locked

# # Dump history to disk before closing X11/D-Bus
if pgrep -x copyq >/dev/null 2>&1; then
    copyq exit
    while pgrep -x copyq >/dev/null 2>&1; do
        sleep 0.1
    done
fi

# Clean launched session daemons on exit
pkill -P $$ 2>/dev/null

