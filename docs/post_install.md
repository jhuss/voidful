# Post-Install Task Suite

Post-install work is a suite of **self-contained task scripts** in
`post_install/`. A task script sources only `post_install/common.sh`
(no installer code), never mounts or unmounts, and reads its context
only from environment variables set by the orchestrator that launches
it:

| Variable | Installer mode | Standalone mode |
|---|---|---|
| `ROOT_DIR` | mounted `TARGET_DIR` | `/` (the booted system) |
| `POST_INSTALL_MODE` | `installer` | `standalone` |

`common.sh` also provides `pi_run()`: the only chroot-vs-direct
indirection a task uses. In installer mode `pi_run` runs the command
through the chroot the index entered (the index has bind-mounted
`/dev`, `/dev/pts`, `/sys`, `/proc`); in standalone mode it runs the
command directly on the booted system.

## Two orchestrators

| Mode | Entrypoint | When | ROOT_DIR | grub-mkconfig via | Mounts |
|---|---|---|---|---|---|
| Installer | `post_install/index.sh` (stage 7, via `POST_INSTALLATION_SCRIPT`) | During the install, before teardown | mounted `TARGET_DIR` | `chroot "$ROOT_DIR"` | index enters the chroot (bind mounts) and releases them at the end |
| Standalone | `./post_install.sh` | After the installed system has booted | `/` | directly | none |

`index.sh` (installer mode) explicitly launches its tasks — one
`bash …` line each (currently `grub_theme` + `update_os`); a new task
must be added there to run in installer mode. `post_install.sh`
(standalone) launches nothing by default: it discovers every
`post_install/<name>.sh` and runs only the tasks named on its command
line (at least one required).

Current tasks:

- `post_install/update_os.sh` — updates the OS via `xbps` (non-fatal in
  both modes; the offline clone normally has no updated repository index).
- `post_install/utils.sh` — installs a curated set of utility packages
  (zsh + zsh-autosuggestions, zsh-completions,
  zsh-syntax-highlighting, fzf, htop, unzip, zip, xz, 7zip, fd, curl,
  git, neovim, base-devel) in one `xbps-install -Sy` transaction. The
  list is the `UTILS_PACKAGES` array (append a name to add a package).
  Uses only the standard Void repository (no new repository, no key
  import). Non-fatal in both modes (needs network; the offline clone
  normally has none).
- `post_install/grub_theme.sh` — installs the `void` GRUB theme
  from `assets/grub_theme/` into `/boot/grub/themes/void/`, sets
  `GRUB_THEME` in `/etc/default/grub`, and regenerates
  `/boot/grub/grub.cfg`.
- `post_install/xlibre.sh` — installs XLibre (the X.Org
  replacement X server) following the XLibre README's minimal procedure:
  adds the XLibre xbps repository (GitHub releases), syncs — importing
  the repository key that travels inside the signed repodata (xbps'
  interactive import prompt is answered by piping `Y` on stdin; the
  README's "Accept the fingerprint (Y)" step, de-interactivated — no
  `wget`/`curl` needed, the live ISO has neither) — checks the
  imported key against the README's published fingerprint
  (informational), installs the `xlibre` meta package (X server +
  input/video drivers + apps + xorg-fonts; no desktop / graphical
  environment), and runs a start test: headlessly start the xlibre X
  server on virtual display :99 with the dummy video driver (xlibre
  does not ship Xvfb — Xvfb is just Xorg + the dummy driver, which
  xlibre bundles as `xlibre-xf86-video-dummy`; xlibre's server is the
  drop-in entrypoint `/usr/sbin/X`), confirm it stays alive, and
  verify with `xdpyinfo` that it actually answers the X protocol.
  Non-fatal in both modes (needs network; the offline clone normally
  has none). Not launched by `index.sh` (installer mode); in
  standalone, run explicitly (`sudo ./post_install.sh xlibre`).
- `post_install/opinionated_hlwm.sh` — installs an opinionated
  graphical environment based on herbstluftwm + eww (currently the
  packages only: the base packages dbus, elogind, polkit,
  lxqt-policykit, lightdm, lightdm-gtk-greeter, dot-xsession, kitty,
  rofi, CopyQ, libnotify, dunst, hsetroot, feh, picom, jq,
  libayatana-appindicator, qt5ct, qt6ct, xdg-desktop-portal,
  xdg-desktop-portal-lxqt, xdg-desktop-portal-gtk, papirus-icon-theme,
  terminus-font, font-iosevka, nerd-fonts-ttf +
  herbstluftwm + eww + network management (NetworkManager,
  network-manager-applet) + audio support (pipewire, wireplumber,
  wireplumber-elogind, alsa-pipewire, pulsemixer, rtkit, alsa-utils) +
  storage utilities (hdparm, udisks2, udiskie, dosfstools, exfatprogs,
  ntfs-3g) + locale configuration (from the .profile asset) +
  keyboard configuration (fcitx5, fcitx5-gtk, fcitx5-gtk+3, fcitx5-qt5,
  fcitx5-configtool) + appearance (GTK themes + lightdm-gtk-greeter) +
  screen-saver (xscreensaver, xscreensaver-elogind; the
  /etc/zzz.d/suspend/01-xscreensaver hook copied from
  assets/opinionated_hlwm/xscreensaver/etc/zzz.d/suspend/ and
  symlinked as /etc/elogind/system-sleep/10-xscreensaver.sh);
  the
  opinionated setup — configs, session — is
  built on top of this foundation): first checks the pre-requisite —
  an X server binary already installed (`X` on PATH or `/usr/sbin/X`;
  the task does not install the X server or its drivers; a missing X
  server warns + exits 0 in installer mode, exits 1 in standalone
  mode) — then updates the already-installed system
  (`xbps-install -Suy`) and installs the base packages
  (`xbps-install -Suy dbus elogind polkit lxqt-policykit lightdm
  lightdm-gtk-greeter dot-xsession kitty rofi CopyQ libnotify
  dunst hsetroot feh picom jq libayatana-appindicator qt5ct qt6ct
  xdg-desktop-portal xdg-desktop-portal-lxqt xdg-desktop-portal-gtk
  papirus-icon-theme terminus-font font-iosevka nerd-fonts-ttf`),
  configures the fonts (system fontconfig: symlink
  /usr/share/fontconfig/conf.avail/70-yes-bitmaps.conf into
  /etc/fonts/conf.d/ — enable bitmap fonts —, drops
  /etc/fonts/conf.d/70-no-bitmaps-except-emoji.conf, rebuilds the
  font cache with `fc-cache -fv`), installs herbstluftwm + eww
  (`xbps-install -Suy herbstluftwm eww`; syncs the repository index,
  all from the official Void repository — no third-party repository,
  no key import), verifies both binaries are on PATH, installs the
  audio support packages (xbps-install -Suy pipewire wireplumber
  wireplumber-elogind alsa-pipewire pulsemixer rtkit alsa-utils), configures the
  audio support (symlinks the WirePlumber + pipewire-pulse sample
  configs into /etc/pipewire/pipewire.conf.d and the ALSA→PipeWire
  configs into /etc/alsa/conf.d), installs the storage utility packages
  (xbps-install -Suy hdparm udisks2 udiskie dosfstools exfatprogs
  ntfs-3g), configures the locales (the deduplicated LANG/LC_* values
  from the .profile asset uncommented in /etc/default/libc-locales +
  xbps-reconfigure -f glibc-locales; warn + skip when the .profile is
  missing or yields no values, or /etc/default/libc-locales is
  absent), installs the keyboard configuration
  packages (xbps-install -Suy fcitx5 fcitx5-gtk fcitx5-gtk+3 fcitx5-qt5
  fcitx5-configtool), configures the appearance (copies the GTK theme
  directories from assets/opinionated_hlwm/themes/ into
  /usr/share/themes, generating a minimal index.theme when a theme
  lacks one — GTK requires it to list the theme; sets the
  lightdm-gtk-greeter look in /etc/lightdm/lightdm-gtk-greeter.conf
  — theme-name Squared-nord, icon-theme-name Papirus-Dark,
  cursor-theme-name Adwaita, cursor-theme-size 24, font-name Iosevka
  Term 10 — in the first uncommented [greeter] section (a commented
  # [greeter] example block is not a section, and its commented key
  lines are left untouched when outside the section): replacing an
  existing key line inside the section (commented or uncommented) in
  place, inserting a missing key at the end of the section (a
  [greeter] section is appended when the file has no uncommented
  one), creating the file when absent), installs the screen-saver
  packages (`xbps-install -Suy xscreensaver xscreensaver-elogind`),
  copies the xscreensaver suspend hook (host-side `cp` of
  assets/opinionated_hlwm/xscreensaver/etc/zzz.d/suspend/01-xscreensaver
  into /etc/zzz.d/suspend/ after `mkdir -p`, then symlinks it as
  /etc/elogind/system-sleep/10-xscreensaver.sh — the hook locks an
  active X11 XScreenSaver session before system suspend), installs the
  network management packages (`xbps-install -Suy NetworkManager
  network-manager-applet` — a modern network manager + a tray applet
  for it; the applet needs the `user`/`group` from the
  void-networkmanager package) and adds the resolved target user to
  the `network` group (`usermod -aG network` — idempotent; no user
  resolved: warn + skip), disables the live-ISO default network
  services (`rm -f /var/service/<name>` for dhcpcd, wpa_supplicant —
  a missing symlink is simply skipped; the static network
  configuration is already in the chroot), and enables the base
  stack's runit services (`ln -sfn /etc/sv/<name>
  /var/service/<name>` for dbus, polkitd, lightdm, NetworkManager —
  idempotent; a missing `/etc/sv/<name>` directory is skipped with a
  note, no dangling symlink), and finally copies the opinionated user
  configuration to the target user's home (the .config and .local
  trees + the dotfiles from assets/opinionated_hlwm/; host-side
  `cp -rf`, per entry — nothing that already exists in the home is
  overwritten (dotfiles checked at the top level; .config and .local
  per child, down to the bottom of the tree); the skipped ones are
  listed in a warning; the target user is resolved in the network
  management step above (shared with this one): the kernel's loginuid
  of the session — the user who actually logged in through a PAM
  login, surviving su/sudo chains — read from /proc/self/loginuid,
  else the elogind session user (loginctl: XDG_SESSION_ID when set,
  else the graphical session bound to a seat, since sudo strips
  XDG_SESSION_ID from its environment); no user resolved: warn + the
  network group add is skipped, and nothing is copied here; the home
  is resolved on the target and the ownership handed over
  target-side; when zsh is missing on the target the utils
  post-install task is run first and waited for (zsh + plugins + fzf
  + utilities, one xbps transaction — zsh is not part of this task),
  then the login shell is set target-side via `usermod -s /bin/zsh` — the shell is addressed by its fixed path, not detected on PATH — the
  opinionated dotfiles are a zsh setup (.zshrc + .zprofile) — skipped
  with a note when the user is not on the target yet or zsh is still
  missing after the utils run (a missing binary would leave the user
  with a dead login shell)). The
  install/verify steps are non-fatal in both modes (needs network; the
  offline clone normally has none).
  Not launched by `index.sh` (installer mode); in standalone, run
  explicitly (`sudo ./post_install.sh opinionated_hlwm`).

On-demand task: `post_install/suspend_hibernate.sh`
— enables suspend (S3) and hibernate-to-swap (S4): checks the required
packages first (`zzz` from `runit-void`, hard; `grub-mkconfig` from `grub`,
warn + skip the GRUB step if absent), reports S3/S4 kernel support,
writes `resume=`/`resume-offset=` into `GRUB_CMDLINE_LINUX_DEFAULT`
(regenerating `grub.cfg`), and installs one-shot runit services
`/etc/sv/suspend` / `/etc/sv/hibernate` (stopped at boot via `down`
files; invoke `sv once suspend` / `sv once hibernate` or `zzz -z` /
`zzz -Z`). It is intentionally not launched by `index.sh` — in
standalone, run it explicitly (`sudo ./post_install.sh
suspend_hibernate`).

## Adding a task

1. Create `post_install/<name>.sh`: `set -euo pipefail`, sources **only**
   `post_install/common.sh`. Read context from `ROOT_DIR` /
   `POST_INSTALL_MODE`; run target commands via `pi_run`. **Never**
   mount or unmount.
2. Make it runnable:
   - `post_install/index.sh` (installer mode) — add a `bash …` launch line
     (after the existing `bash …` lines), in the order you want it to run.
   - `post_install.sh` (standalone mode) — nothing to add: it discovers
     every `post_install/<name>.sh` automatically, so the new task is
     selectable by name (and via `--list`) immediately. There is no
     default suite: standalone runs only the tasks named on its command
     line (at least one required), so every task is on-demand by default.

## Installer mode (stage 7)

The example configs set `POST_INSTALLATION_SCRIPT="post_install/index.sh"`.
The stage runs **before** `stage_teardown()`: `${TARGET_DIR}` is still
mounted and LUKS mappers are still open. The index:

1. Enters the chroot once — bind mounts `/dev`, `/dev/pts`, `/sys`,
   `/proc` (plus `efivarfs` on UEFI), the same recipe as
   `_mount_bind_filesystems` in `lib/chroot_tasks.sh`.
2. Exports `ROOT_DIR="${TARGET_DIR}"` and `POST_INSTALL_MODE="installer"`,
   then runs each task script.
3. Releases the bind mounts (all non-fatal). If a task fails before the
   release, the installer's trap (`trap_cleanup` → `_teardown`) unmounts
   the leftover nested mounts.

`index.sh` is the only post-install file that uses installer code
(`lib/logging.sh`) — it is the installer-side orchestrator. It also
refuses `TARGET_DIR=/` (or `./`): a manual run with `/` would unmount
the live system's own mounts at the end.

## Standalone mode (on the installed, booted system)

**When** — the installed system has booted and you want to apply the
post-install tasks to it: install the `void` GRUB theme + regenerate
`grub.cfg` after the fact, or re-run any post-install task.

**Prerequisites**

- root (or `sudo`) on the installed system
- the repo on this machine — `post_install/` + `assets/grub_theme/` at
  minimum (copy it via USB, a mounted ISO, or `scp`). `THEME_SRC` can be
  overridden to point at theme assets elsewhere.

**Commands**

```bash
cd /path/to/voidful   # repo on the installed machine

# Run specific tasks, in the given order (bare name or .sh form) —
# at least one task is required (no args is an error):
sudo ./post_install.sh update_os
sudo ./post_install.sh update_os grub_theme

# Discover what is available (does not require root):
./post_install.sh --list
```

**Selecting tasks**

At least one TASK is required — running with no tasks is an error
(listing the available tasks). The selected tasks run in the given
order. A TASK is the bare script name (`update_os`) or its
filename (`update_os.sh`) and must resolve to a real `post_install/<name>.sh`;
the orchestrator (`index.sh`) and the shared lib (`common.sh`) are not
runnable. `--list` shows the runnable tasks; `-h`/`--help` shows usage.

**Expected success output**

```text
[INFO] Post-install (standalone): selected tasks: grub_theme
[INFO] Post-install (standalone): running on the installed system, ROOT_DIR=/, no chroot, no bind mounts
[INFO] Post-install (standalone): running task scripts
[INFO] Post-install (standalone): running grub_theme
[INFO] GRUB theme: installing 'void' from /path/to/voidful/assets/grub_theme
[INFO] GRUB theme: files copied to /boot/grub/themes/void
[INFO] GRUB theme: GRUB_THEME set in /etc/default/grub
[INFO] GRUB theme: grub.cfg regenerated
[OK]   GRUB theme: active in /boot/grub/grub.cfg
[OK]   Post-install (standalone): all task scripts complete
```

**Effects per task** (current suite)

- `update_os.sh`: updates the OS via `xbps` in three steps
  (`-Sy`, `-uy xbps`, `-uy`). Each step's combined output is streamed
  live to the caller (nothing is hidden — the run shows exactly what
  `xbps-install` is doing as it runs; a `tee` copy is kept only to
  quote the last line in the failure warning). A failed step is
  non-fatal: it warns and skips the later steps, which depend on it.
- `utils.sh`: installs the curated utility package list (the
  `UTILS_PACKAGES` array: zsh, zsh-autosuggestions, zsh-completions,
  zsh-syntax-highlighting, fzf, htop, unzip, zip, xz, 7zip, fd, curl,
  git, neovim, base-devel) in a single `xbps-install -Sy` transaction
  (syncs the repository index; `-y` suppresses the transaction prompt).
  The combined output is streamed live to the caller (nothing is
  hidden — the run shows exactly what `xbps-install` is doing as it
  runs; a `tee` copy is kept only to quote the last line in the
  failure warning). A failure is non-fatal: it warns and exits 0, so
  the run completes (the offline clone normally has no network).
- `grub_theme.sh`: copies the theme into
  `/boot/grub/themes/void/`, sets
  `GRUB_THEME="/boot/grub/themes/void/theme.txt"` in
  `/etc/default/grub`, and regenerates `/boot/grub/grub.cfg` via
  `grub-mkconfig`.
- `xlibre.sh`: installs XLibre following the README's minimal
  procedure in 6 steps (mkdir /etc/xbps.d; repository config;
  `xbps-install -Sy` — syncs the repositories and imports the
  repository key, which travels inside the signed repodata: xbps never
  fetches a pubkey file from a URL, so the README's `wget` step is
  unnecessary (the live ISO has no `wget`/`curl`, and `xbps-fetch` is
  not needed either); xbps' interactive prompt "Do you want to import
  this public key? [Y/n]" reads one character from stdin (EOF counts
  as "no" — the reason a plain non-interactive `-Sy` fails with
  "Failed to import pubkey: Resource temporarily unavailable", and
  `-y` does not cover this prompt — it only suppresses the
  transaction prompt), so the prompt is answered by piping `Y` on
  stdin (the README's "Accept the fingerprint (Y)" step,
  de-interactivated); a check of the imported key against the README's
  published fingerprint (informational — a rotated upstream key still
  verifies packages); `xbps-install -Suy xlibre`; start test:
  headlessly start the xlibre X server on virtual display :99 — the
  drop-in entrypoint `/usr/sbin/X` (xlibre does not ship Xvfb, which
  is just Xorg + the dummy driver, bundled as
  `xlibre-xf86-video-dummy`) with a dummy-driver config (the Screen
  section is required: xlibre 1.25 exits "no screens found" without
  it, and the `-screen` command-line flag breaks it the same way) —
  confirm it stays alive for 3 seconds, verify with `xdpyinfo` that it
  answers the X protocol (vendor string "XLibre"), stop it). The
  script carries no key material. Each step's combined output is
  streamed live to the caller (nothing is hidden — the run shows
  exactly what `xbps-install` and the X server are doing as it runs;
  a `tee` copy is kept only to quote the last line in the failure
  warning). A failed step is non-fatal: it warns and skips the later
  steps, which depend on it. Missing X server binary (PATH or
  `/usr/sbin/X`) → the start test is skipped with a streamed note.
- `opinionated_hlwm.sh`: installs the opinionated graphical environment
  based on herbstluftwm + eww (currently the packages only: base
  packages + the two window-manager/widget packages + network
  management (NetworkManager, network-manager-applet) + audio support
  (pipewire, wireplumber, wireplumber-elogind, alsa-pipewire,
  pulsemixer, rtkit, alsa-utils) + keyboard configuration
  (fcitx5, fcitx5-gtk, fcitx5-gtk+3, fcitx5-qt5, fcitx5-configtool) +
  screen-saver (xscreensaver, xscreensaver-elogind)) —
  pre-requisite:
  an X server binary already installed (`X` on PATH, else
  `/usr/sbin/X` executable, the same detection xlibre's start test
  uses; a missing X server warns + exits 0 in installer mode,
  `log_error` + exits 1 in standalone mode — the task does not install
  the X server or its drivers); first `xbps-install -Suy` (update the
  already-installed system); `xbps-install -Suy dbus elogind
  polkit lxqt-policykit lightdm lightdm-gtk-greeter dot-xsession
  kitty rofi CopyQ libnotify dunst hsetroot feh picom jq
  libayatana-appindicator qt5ct qt6ct xdg-desktop-portal
  xdg-desktop-portal-lxqt xdg-desktop-portal-gtk papirus-icon-theme
  terminus-font font-iosevka nerd-fonts-ttf\` —
  syncs the repository index
  installs the base packages (the D-Bus daemon, elogind, polkit, the
  LXQt polkit agent, the lightdm session manager + its GTK greeter,
  the xsession dotfiles, the kitty terminal, rofi (combiner/launcher),
  CopyQ (clipboard manager), libnotify (notifications library), dunst
  (notification daemon), hsetroot (wallpaper setter), feh (image
  viewer / file browser), picom (compositor), jq (JSON processor),
  libayatana-appindicator (application indicator / tray library),
  qt5ct + qt6ct (Qt appearance configuration), xdg-desktop-portal +
  its LXQt and GTK backends (portal API for screen sharing, file
  picking, etc.), papirus-icon-theme (the greeter's Papirus-Dark
  icons), terminus-font (monospace terminal font), font-iosevka (the
  greeter's Iosevka Term font), nerd-fonts-ttf (terminal icon
  glyphs)),
  all from the
  official Void repository, no third-party repository / key import;
  fonts: `ln -sf /usr/share/fontconfig/conf.avail/70-yes-bitmaps.conf
  /etc/fonts/conf.d/` (enable bitmap fonts), `rm -f
  /etc/fonts/conf.d/70-no-bitmaps-except-emoji.conf`, rebuild the
  font cache with `fc-cache -fv`;
  `xbps-install -Suy herbstluftwm eww` — installs the herbstluftwm
  tiling window manager and the eww (ElKow's Wacky Widgets) widget
  system; verification: `command -v` on both binaries; installs the
  audio support packages (xbps-install -Suy pipewire wireplumber
  wireplumber-elogind alsa-pipewire pulsemixer rtkit alsa-utils); audio
  configuration: `mkdir -p /etc/pipewire/pipewire.conf.d` + `ln -sf`
  the WirePlumber and pipewire-pulse sample configs
  (`/usr/share/examples/wireplumber/10-wireplumber.conf`,
  `/usr/share/examples/pipewire/20-pipewire-pulse.conf`) into it,
  `mkdir -p /etc/alsa/conf.d` + `ln -sf` the ALSA→PipeWire configs
  (`/usr/share/alsa/alsa.conf.d/50-pipewire.conf`,
  `/usr/share/alsa/alsa.conf.d/99-pipewire-default.conf`) into it
  (idempotent: `-f` replaces an existing symlink on re-run); installs
  the storage utility packages (`xbps-install -Suy hdparm udisks2
  udiskie dosfstools exfatprogs ntfs-3g`); configures the locales —
  host-side read of the LANG/LC_* values from the .profile asset
  (deduplicated — LANG and several LC_* share one value), uncommented
  (dot-escaped fixed-string match, warn only when a line is missing)
  in /etc/default/libc-locales, then `xbps-reconfigure -f glibc-locales`
  builds the enabled locales (warn + skip when the .profile is missing
  or yields no values, or /etc/default/libc-locales is absent);
  installs the
  keyboard configuration packages (`xbps-install -Suy fcitx5 fcitx5-gtk
  fcitx5-gtk+3 fcitx5-qt5 fcitx5-configtool`); appearance: `cp -rf`
  the contents of assets/opinionated_hlwm/themes/ into
  /usr/share/themes (host-side — the assets live in the repo, not on
  the target, so this step bypasses `pi_run`; a minimal index.theme is
  generated when a theme lacks one, which GTK requires to list the
  theme — a repo-provided index.theme wins), then
  /etc/lightdm/lightdm-greeter.conf (created when absent) is set to
  theme-name Squared-nord, icon-theme-name Papirus-Dark,
  cursor-theme-name Adwaita, cursor-theme-size 24, font-name Iosevka
  Term 10 — in the first uncommented [greeter] section (a commented
  # [greeter] example block is not a section, and its commented key
  lines are left untouched when outside the section; an existing key
  line inside the section — commented or uncommented — is replaced in
  place; a missing key is inserted at the end of the section before
  the next section header; a [greeter] section is appended when the
  file has no uncommented one); screen-saver: `xbps-install -Suy
  xscreensaver xscreensaver-elogind` (the screensaver + its elogind
  session integration), then a host-side `cp` of
  assets/opinionated_hlwm/xscreensaver/etc/zzz.d/suspend/01-xscreensaver
  into /etc/zzz.d/suspend/ after `mkdir -p`, then symlinks it as
  /etc/elogind/system-sleep/10-xscreensaver.sh (the asset lives in the
  repo, not on the target, so this step bypasses `pi_run`) — the zzz.d
  suspend hook locks an active X11 XScreenSaver session before system
  suspend; network management: `xbps-install -Suy NetworkManager
  network-manager-applet` (a modern network manager + a tray applet
  for it; the applet needs the `user`/`group` from the
  void-networkmanager package), then the resolved target user is added
  to the `network` group target-side via `usermod -aG network`
  (idempotent; no user resolved: warn + skip — the group add is the
  only user-dependent part of this step, so the resolution runs here,
  in the network management step, and is shared with the user
  configuration step below); service disablement: `rm -f
  /var/service/<name>` for dhcpcd, wpa_supplicant (the live-ISO
  default network services — a missing symlink is simply skipped; the
  static network configuration is already in the chroot); service
  enablement: `ln -sfn /etc/sv/<name> /var/service/<name>` for dbus,
  polkitd, lightdm, NetworkManager (the standard void-runit
  enablement; idempotent; a
  missing `/etc/sv/<name>` directory is skipped with a note, no
  dangling symlink); finally, copies the opinionated user
  configuration to the target user's home: `cp -rf` (host-side — the
  assets live in the repo, not on the target, so this step bypasses
  `pi_run`) of the .config and .local trees + the dotfiles
  (.Xresources, .profile, .xinitrc, .xprofile, .xscreensaver,
  .xsession, .zprofile, .zshrc) from assets/opinionated_hlwm/ after `mkdir -p`
  of the home, per entry: nothing that already exists in the home is
  overwritten — dotfiles are checked at the top level, .config and
  .local per child down to the bottom of the tree (an existing path
  is skipped and recorded, a missing one is copied, missing parents
  are created with mkdir -p before their children — find lists a
  directory before its contents); the skipped ones are listed in a
  warning after the copy. The target user is resolved in the network
  management step above by `_pi_hl_resolve_target_user()` and shared
  with this step — the kernel's loginuid of the
  session, the user who actually logged in through a PAM login
  (login, sshd, …): PAM (pam_loginuid) sets it at login and su/sudo do
  not reset it, so it names the real user across a su/sudo chain
  (user sudo su; root sudo ./installer), which $SUDO_USER loses; it is
  read from /proc/self/loginuid (the uid in decimal; 4294967295 =
  NO_LOGINUID_USER marks a session with no loginuid — a graphical
  lightdm session has none: lightdm does not load pam_loginuid); the
  uid is resolved to a name on the target from its /etc/passwd (the
  mounted root in installer mode, /etc/passwd in standalone) — a
  user created there by the installer's chroot configuration
  resolves. No usable loginuid: the elogind session user
  (`loginctl`): `$XDG_SESSION_ID` when set
  (`loginctl show-session $XDG_SESSION_ID -p Name`, root filtered
  out); else — sudo strips `XDG_SESSION_ID` from its environment
  (`env_reset`, not in the default `env_keep`) — the session is
  discovered: the non-root sessions bound to a seat (`loginctl
  list-sessions`; a graphical login; tty and headless sessions have
  no seat). Zero or several distinct candidates: ambiguous, treated
  as no user. If no
  user can be resolved there is no fallback: a warn fires, the
  network group add is skipped, and nothing is copied to a user's
  home (the rest of the install continues).
  The home is resolved the same way — a missing user falls back to
  /home/<user> with a warning. The ownership is handed over
  target-side as `user:group` (`chown -R` via `pi_run`, so a user
  that only exists on the target resolves; the group is the user's
  primary group resolved on the target — a chown with only a user
  would keep the group the host-side copy created the files with,
  root's under sudo) and skipped when the copy ran as the target
  user itself or when the user is not on the target yet.
  ; finally, the login shell step: when `/bin/zsh` is missing on the target,
  the `utils` task is run first and waited for (one xbps transaction — zsh
  is not part of this task), then the login shell is set via
  `usermod -s /bin/zsh` (the fixed path, not detected on PATH); skipped
  with a note when the user is not on the target or `/bin/zsh` is still
  missing after the utils run (a missing binary would leave the user with
  a dead login shell).
  Each step's combined output is streamed live to the
  caller (nothing is hidden — the run shows exactly what
  `xbps-install` is doing; a `tee` copy is kept only to quote the
  last line in the failure warning). A failed install/verify step is
  non-fatal: it warns and skips the later steps, which depend on it
  (exits 0; the run completes).
- `suspend_hibernate.sh` (on-demand): checks required packages first
  (`/usr/sbin/zzz` hard — exit 1; `grub-mkconfig` warn + skip the GRUB
  step), reports S3/S4 support from `/sys/power/state` (warn only),
  idempotently sets `resume=`/`resume-offset=` in
  `GRUB_CMDLINE_LINUX_DEFAULT` + regenerates `grub.cfg`, and creates
  `/etc/sv/suspend` + `/etc/sv/hibernate` (run + `down` file) with
  symlinks in `/etc/runit/runsvdir/default/`. Re-run is a no-op: existing
  `resume=` tokens are stripped before re-append, service files are
  overwritten, symlinks replaced with `ln -sfn`. Exits 1 only when `zzz`
  is missing; missing swap / missing GRUB / unsupported S3-S4 are
  non-fatal warnings.
  Swap detection: a `UUID=` fstab entry (swap partition) maps to
  `resume=UUID=` with no offset. A swap **file** entry maps to
  `resume=<device>` + `resume-offset=<pages>` (the file header's
  position in `PAGE_SIZE` units from the device start; the kernel
  skips the header itself — no adjustment). The device and filesystem
  type come from `df --output=target` (mountpoint) + `findmnt`
  (SOURCE with the btrfs `[subvolume]` suffix stripped, FSTYPE), with
  a `/proc/mounts` fallback. The offset comes from
  `btrfs inspect-internal map-swapfile` (its `Resume offset:` line;
  since btrfs-progs 6.1) on btrfs — where `filefrag`/FIEMAP report a
  logical chunk-tree address, not a device offset — and from
  `filefrag -b$(getconf PAGESIZE) -v` (first-extent physical offset)
  on other filesystems; it is sanity-checked against
  `blockdev --getsize64`. Both tools run directly on the mounted path
  (in installer mode the target fs is mounted with LUKS mappers open;
  in standalone mode the booted system is the target). An uncomputable
  offset (missing `btrfs` package, unsuitable file) warns and writes
  `resume=` without `resume-offset`.

**Idempotency** — the task is safe to re-run (e.g. after a theme asset
update): `cp -rf` overwrites the theme files, the `GRUB_THEME` line is
replaced (not appended), and `grub-mkconfig` regenerates `grub.cfg`
from scratch.

**Exit codes**

- `1` — an unknown task, a path (not a bare name), or a non-runnable task
  (`index`/`common`) was selected (this check runs before the root gate)
- `1` — not root
- `1` — theme assets missing (repo bug)
- a task's non-zero exit code propagates (the runner runs under
  `set -e`, so the first failing task aborts the run with that code)

**Logging** — colored on a TTY, plain append to `/var/log/voidful.log`
(best-effort: a non-writable log file is not an error).

**Safety** — standalone mode performs no mounts/unmounts and no LUKS
interaction: it writes to the already-mounted `/` and runs
`grub-mkconfig` directly. The installer path can never unmount live
mounts: `index.sh` refuses `TARGET_DIR=/` (and `./`).

## S3/S4 (suspend / hibernate) validation

`suspend_hibernate` (on-demand task, above) is validated end-to-end on
the QEMU test VM (q35 + ICH9 + OVMF, 4 GiB RAM, 4 GB swap partition):

- `resume=UUID=<swap-uuid>` lands in `GRUB_CMDLINE_LINUX_DEFAULT`
  (task steps 3–4) and `grub.cfg` is regenerated; the kernel's
  deferred-resume mechanism picks it up at boot.
- **QEMU fully supports S3/S4** on this platform (q35 + ICH9 + OVMF).
  A missing `mem`/`disk` in `/sys/power/state` on other VM
  configurations is a domain configuration matter, not a QEMU
  limitation: declare `<pm><suspend-to-mem enabled="yes"/>
  <suspend-to-disk enabled="yes"/></pm>` in the domain XML and
  keep **OVMF Secure Boot off** (with Secure Boot enabled, S3 and
  S4 do not work — observed with EDK II). Verified on a real
  laptop (LUKS + btrfs swap file) and a personal QEMU VM with
  q35 + OVMF pflash + that `<pm>` block + qxl + `itco` watchdog
  `action="none"`.
- S4 hibernate + resume-from-image: six consecutive cycles — five
  successful resumes, each verified by the five criteria in
  `docs/e2e_boot_test.md` (section 4, per-cycle flow) —
  uptime continuity, pre-hibernate marker intact, root `dmesg`
  resume lines, runit service-state continuity, `swapon --show`
  `USED=0B`; cycle 7's resume failed (see Known issues below).
- Invocation on the installed system: `zzz -z` / `zzz -Z` (direct) or
  `sv once suspend` / `sv once hibernate` (the task's one-shot runit
  services, stopped at boot via their `down` files).
- Real hardware (user laptop, LUKS + btrfs swap file): two
  consecutive S4 cycles — one via direct `zzz -Z`, one via
  `sv once hibernate` — both resumed correctly (uptime
  continuity, marker intact, `dmesg` resume lines, `swapon`
  active). The `down` files keep the one-shot services stopped
  at boot and return them to `down` after `zzz` exits;
  `svd` supervises the enablement links both at boot and at
  runtime.
- Full-pipeline validation (fresh test VM, 2026-11-22): fresh
  `tests/qemu_boot_test.sh` install (UEFI, ext4, 4 GB swap
  partition) → standalone `post_install.sh suspend_hibernate` →
  reboot (deferred resume: `resume=UUID=<swap-uuid>` on
  `/proc/cmdline`; the expected `PM: Image not found` cold-boot
  line, see the diagnostic note) → S4 via `sv once hibernate`:
  all five criteria passed — write completed in ~2–3 min (slow;
  see Known issue 2), uptime continuity exact (688 s), marker
  intact, `dmesg` resume lines, `swapon USED=0B`. No post-resume
  self-reboot in 374 s — but this run's running domain still had
  the default `action='reset'` (the serial-console rewire's
  `virsh define` overwrote the `create_vm()` fix; the harness now
  re-applies the fix in `verify_boot()`), so this stability is
  not attributable to the watchdog setting. S3 on the unconfigured
  test VM: both attempts (2/2) hung mid-transition (guest frozen,
  network dead, vCPU idle, domain stays `running`) — an
  unconfigured-VM anomaly (known issue 3 in
  `docs/e2e_boot_test.md`). S3 is verified on real hardware and
  the user's QEMU VM (see above). The automated test applies the
  working-VM configuration before its cycles (the VM CONFIG stage
  in `tests/qemu_suspend_hibernate_test.sh`); verified 2026-11-22
  with a full 5-cycle E2E: S3 5/5 (domain → `pmsuspended`, woken
  by `dompmwakeup`, uptime continuous) and S4 5/5 with all five
  criteria (see `docs/e2e_boot_test.md` section 4).

**Known issues (test VM)** — two distinct anomalies were observed
across the six cycles (do not conflate them); issue 1 is now
resolved, issue 2 remains open:

1. **Post-resume self-reboot — RESOLVED 2026-11-22 (actor
   identified: QEMU iTCO watchdog).** The VM rebooted 10–70 s
   (median ≈30 s) after every *successful* resume: raw kernel
   resets (wtmp "system boot" records only, zero shutdown records)
   that bypassed the `reboot`/`halt`/`shutdown`/`poweroff`
   binaries. Identified from the user's fully-working personal VM
   configuration: QEMU's iTCO watchdog (part of ich9, `action`
   defaults to `reset`) triggers a host-level reset shortly after
   the S4 resume. Fix: declare `<watchdog model="itco"
   action="none"/>` in the domain XML — with that setting (plus
   the `<pm>` block, q35 + OVMF pflash + qxl), the user's VM
   runs S3 + S4 with no post-resume reboot. `tests/
   qemu_boot_test.sh` now sets `action="none"` on the test VM
   (UEFI domains; the BIOS test VM is i440fx and has no iTCO),
   applied in `create_vm()` and re-applied in `verify_boot()`
   after the serial-console rewire, whose `virsh define` dumps
   the live XML (still `action='reset'`) and would otherwise
   overwrite the fix in the persistent config. The earlier "iTCO inactive" elimination is superseded
   by this finding.
2. **Cycle 7 resume failure — no valid image on boot.** The S4
   write stalled at ~4 min (cycle 8's baseline write completed in
   ~2 s). The write in the subsequent full-pipeline validation
   cycle (fresh install, `sv once hibernate`) took ~2–3 min — far
   slower than the baseline but completed, and its image resumed
   correctly. The following cold boot after cycle 7 reported
   `PM: Image not found (code -22)` at [2.39 s], before any swap
   activity — the resume image did not survive the write. On-disk
   forensics are inconclusive: the swap partition is contaminated
   by post-boot swap activity (a live swap page of the post-boot
   session had been allocated at the hibernation signature page),
   so the failure cause is not resolvable from the guest disk. If
   a resume failure recurs with a normal write duration, the fault
   is in image validation, not the write.

**Diagnostic note** — `PM: Image not found (code -22)` is *expected*
on any cold boot after a successful resume: the kernel's
auto-resume (`resume=UUID=...` on the command line, passed by GRUB
on every boot) searches the freed swap and finds no signature. The
same log line is produced both by a genuine resume failure
(cycle 7: no RESUMED marker, stalled write) and by a cold boot
after a consumed image (cycle 8's post-reboot: RESUMED recorded,
fast write, marker intact). Distinguish by context, not by the line
alone: a genuine resume failure is accompanied by a new `boot_id`
and a reset uptime; a count of 1 where the line sits in the
*original* boot's initramfs sequence (small timestamp, before
`dracut: Switching root`) while `boot_id` and uptime are
continuous is the expected line of that original cold boot —
observed in the full-pipeline validation cycle (the line at
[2.29 s] belonged to the first boot, ~90 s before hibernation was
triggered).

## See also

- `docs/end_actions.md` — `POST_INSTALLATION_SCRIPT` and `END_ACTION`
- `docs/configuration.md` — configuration reference
- `lib/` — installer modules (only `post_install/index.sh` uses
  installer logging)
