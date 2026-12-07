#!/usr/bin/env bash
# win-toggle.sh WINID
# Panel button:
# - not focused, not minimized -> focus only (no minimize)
# - focused, not minimized     -> minimize it (it can come back via
#                                last-minimized or clicking the panel button
#                                again)
# - minimized                  -> restore it and focus it
set -euo pipefail

WINID="${1:?usage: win-toggle.sh WINID}"

hc() { herbstclient "$@"; }

# Same source/format the windows widget uses for its "focused" flag.
# The clients.focus attribute only exists while a client is focused
# (hlwm object docs); the query then fails and must not abort the
# script under set -e.
FOCUSED="$(hc attr "clients.focus.winid" 2>/dev/null || true)"

MINIMIZED="$(hc attr "clients.${WINID}.minimized")"

if [ "$MINIMIZED" = "true" ]; then
    # restore + focus, regardless of previous focus
    hc chain , set_attr "clients.${WINID}.minimized" false , jumpto "$WINID"
elif [ "$WINID" = "$FOCUSED" ]; then
    hc set_attr "clients.${WINID}.minimized" true
else
    hc jumpto "$WINID"
fi
