# GNOME Wayland Idle Watcher (`gnome-wayland-idle-watcher`)

Lightweight `busctl` DPMS idle power-save & wake-failsafe daemon for GNOME 46–51+ on Wayland (`org.gnome.Mutter.DisplayConfig` + `IdleMonitor`). Puts monitors cleanly into DPMS sleep after idle inactivity while inhibiting auto-blanking whenever media players (`plex`, `mpv`, `vlc`, etc.) are running, and detects external DPMS sleep (such as Quick Settings `display-sleep@yuup.com`) so any keypress or mouse movement wakes displays within `0.5s`.

## Features (`v1.2.0`)

- **External Sleep Wake Failsafe:** Polls Mutter's actual `PowerSaveMode` property before media-inhibitor checks, so displays put to sleep manually always wake cleanly on any user activity (with 3x `PowerSaveMode=0` verification retries).
- **Idle DPMS Sleep:** Sleeps monitors after `--idle-minutes` (default `15`) using writable `PowerSaveMode` with `SetPowerSaveMode` fallback.
- **Media Inhibitor:** Skips auto-blanking (never waking) while matching media processes are running.

## Install

```bash
install -Dm755 gnome-idle-watcher.sh ~/.local/bin/gnome-idle-watcher.sh
install -Dm644 gnome-idle-watcher.service ~/.config/systemd/user/gnome-idle-watcher.service
systemctl --user daemon-reload && systemctl --user enable --now gnome-idle-watcher.service
```

## Options

```bash
gnome-idle-watcher.sh --idle-minutes 15 --inhibit-procs "plex|mpv|vlc" --poll-active 2 --poll-blanked 0.5
```

## License

GPL-3.0-or-later — [labs.yuup.com](https://yuup.com/labs)
