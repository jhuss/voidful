#!/bin/sh

count=$(herbstclient attr tags.focus.frame_count 2>/dev/null)
if [ "${count:-1}" -gt 1 ]; then
    herbstclient set show_frame_decorations 'if_empty'
else
    herbstclient set show_frame_decorations 'none'
fi
