#!/usr/bin/env bash
emit() {
    python3 - << 'EOF'
import json, subprocess

def hc(*args):
    try:
        r = subprocess.run(["herbstclient", *args], capture_output=True, text=True, timeout=4)
    except subprocess.TimeoutExpired:
        return ""
    return r.stdout if r.returncode == 0 else ""

count = int(hc("attr", "monitors.count").strip() or 0)
res = {}

for m in range(count):
    raw = hc("tag_status", str(m)).strip("\n\t")
    tags = []
    for item in raw.split("\t"):
        if not item:
            continue
        st, name = item[0], item[1:]
        cls = "focused" if st in ("#", "+") else "occupied" if st == ":" else "urgent" if st == "!" else "empty"
        tags.append({"name": name, "state": cls})
    res[str(m)] = tags

print(json.dumps(res.get("0", []), ensure_ascii=False), flush=True)
EOF
}

emit

# Retry loop: if herbstclient --idle cannot connect (e.g. hlwm still starting),
# wait 1s and try again so live updates resume and the script never exits.
while true; do
    herbstclient --idle '(tag_changed|tag_flags|focus_changed|tag_added|tag_removed|monitor_added|monitor_removed)' 2>/dev/null | while read -r _; do
        emit
    done
    sleep 1
done
