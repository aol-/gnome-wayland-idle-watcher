# GNOME Wayland Idle Watcher (`gnome-wayland-idle-watcher`)

Event-driven deep DPMS sleep & physical-only wake guardian for GNOME 46–51+ on Wayland (`org.gnome.Mutter.DisplayConfig` + Linux `evdev` `/dev/input/event*`).

## Features (`v1.3.2`)

- **Physical-Only Wake (`evdev`):** Monitors physical USB/Bluetooth/PS2/I2C keyboards and mice directly via `/dev/input/event*` (`GLib.unix_fd_add` + `inotify` hotplug tracking) with `<10ms` wake latency and `0%` idle CPU polling — ignoring Mutter `Meta.IdleMonitor` false resets from wireless mouse power-save disconnects (`DEVICE_REMOVED`), DisplayPort/HDMI ALSA audio jack switches, virtual devices (`ydotoold`, XTEST, RemoteDesktop), `UPower` property updates, and 1–5 count optical sensor micro-jitter.
- **Deep DPMS Sleep Lock (`PowerSaveMode = 3`):** Upgrades external display sleep (such as Quick Settings `display-sleep@yuup.com`) to deep hardware DPMS `Off` (`3`) and blocks spurious non-physical `PowerSaveMode = 0` wakes by immediately re-asserting `PowerSaveMode = 3` until physical mouse or keyboard input occurs.
- **Wake-Stamp `evdev` Corroboration & Post-Wake Contest Recovery:** Tags physical wake stamps, requires kernel `evdev` hardware input corroboration for untagged legacy wake stamps whenever physical `/dev/input/event*` watchers are active, and guards genuine physical `evdev` wakes against `<600ms` stale-extension sleep bounces (automatically clearing a contested `display-sleep@yuup.com` lock via `org.gnome.Shell.Extensions` and re-asserting `PowerSaveMode = 0` inside live Wayland sessions).
- **Idle DPMS Sleep & Media Inhibitor:** Sleeps monitors after `--idle-minutes` (default `15`) of physical inactivity while skipping auto-blanking (never manual sleep) when matching `--inhibit-procs` media players are running.

## Install

```bash
install -Dm755 gnome-idle-watcher.sh ~/.local/bin/gnome-idle-watcher.sh
install -Dm644 gnome-idle-watcher.service ~/.config/systemd/user/gnome-idle-watcher.service
systemctl --user daemon-reload && systemctl --user restart gnome-idle-watcher.service
```

## Options

```bash
gnome-idle-watcher.sh --idle-minutes 15 --inhibit-procs "plex|mpv|vlc" --poll-active 2
```

## License

GPL-3.0-or-later — [labs.yuup.com](https://yuup.com/labs)
