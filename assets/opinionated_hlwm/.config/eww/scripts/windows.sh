#!/usr/bin/env bash
emit() {
    python3 - << 'EOF'
import configparser, glob, json, os, re, subprocess

CACHE_FILE = "/tmp/eww_hlwm_icons.json"
FALLBACK_ICONS = ("application-x-executable", "system-run", "window")

def load_cache():
    try:
        with open(CACHE_FILE, "r") as f:
            return json.load(f)
    except Exception:
        return {}

def save_cache(cache):
    try:
        with open(CACHE_FILE, "w") as f:
            json.dump(cache, f)
    except Exception:
        pass

def resolve_icon(app_class, app_instance, cache):
    key = f"{app_class}|{app_instance}".lower()
    if key in cache and cache[key]:
        return cache[key]

    try:
        import gi
        gi.require_version("Gtk", "3.0")
        from gi.repository import Gtk
        theme = Gtk.IconTheme.get_default()
    except Exception:
        theme = None

    candidates = []
    for val in (app_instance, app_class):
        if val:
            candidates.extend([val, val.lower()])

    desktop_dirs = [
        os.path.expanduser("~/.local/share/applications"),
        "/usr/local/share/applications",
        "/usr/share/applications",
    ]
    for d in desktop_dirs:
        for path in glob.glob(os.path.join(d, "*.desktop")):
            cp = configparser.ConfigParser(interpolation=None)
            try:
                cp.read(path, encoding="utf-8")
                entry = cp["Desktop Entry"]
                wm_class = entry.get("StartupWMClass", "").lower()
                icon_val = entry.get("Icon", "")
                base = os.path.splitext(os.path.basename(path))[0].lower()
                if icon_val and (wm_class in candidates or base in candidates):
                    candidates.insert(0, icon_val)
                    break
            except Exception:
                continue

    # Nombres estándar de tu tema GTK (Papirus-Dark) como último recurso
    candidates.extend(FALLBACK_ICONS)

    icon_path = ""
    for cand in dict.fromkeys(candidates):
        if os.path.isabs(cand) and os.path.exists(cand):
            icon_path = cand
            break
        if theme:
            info = theme.lookup_icon(cand, 24, 0)
            if info and info.get_filename():
                icon_path = info.get_filename()
                break

    cache[key] = icon_path
    save_cache(cache)
    return icon_path

def hc(*args):
    try:
        r = subprocess.run(["herbstclient", *args], capture_output=True, text=True, timeout=4)
    except subprocess.TimeoutExpired:
        return ""
    return r.stdout.strip() if r.returncode == 0 else ""

cache = load_cache()
count = int(hc("attr", "monitors.count") or 0)
focused = hc("attr", "clients.focus.winid")

raw_clients = hc("attr", "clients")
winids = [
    line.strip().rstrip(".")
    for line in raw_clients.splitlines()
    if line.strip().startswith("0x")
]

by_tag = {}
for wid in winids:
    wtag = hc("attr", f"clients.{wid}.tag")
    raw_title = hc("attr", f"clients.{wid}.title")
    title = " ".join(re.sub(r"\\[nrt]", " ", raw_title).split())
    if wtag and title:
        wclass = hc("attr", f"clients.{wid}.class")
        winst = hc("attr", f"clients.{wid}.instance")
        by_tag.setdefault(wtag, []).append({
            "id": wid,
            "focused": wid == focused,
            "minimized": hc("attr", f"clients.{wid}.minimized") == "true",
            "title": title,
            "name": title,
            "icon": resolve_icon(wclass, winst, cache),
        })

res = {}
for m in range(count):
    tag = hc("attr", f"monitors.{m}.tag")
    res[str(m)] = by_tag.get(tag, [])

print(json.dumps(res.get("0", []), ensure_ascii=False), flush=True)
EOF
}

emit

while true; do
    herbstclient --idle '(focus_changed|window_title_changed|tag_changed|tag_flags|client_added|client_removed|monitor_added|monitor_removed)' 2>/dev/null | while read -r _; do
        emit
    done
    sleep 1
done
