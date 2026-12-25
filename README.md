# GNOME Wayland Idle Watcher (`gnome-wayland-idle-watcher`)

Event-driven deep DPMS sleep & physical-only wake guardian for GNOME 46–51+ on Wayland (`org.gnome.Mutter.DisplayConfig` + Linux `evdev` `/dev/input/event*`).

## Features (`v1.4.0`)

- **Physical-Only Wake (`evdev`):** Monitors physical USB/Bluetooth/PS2/I2C keyboards and mice directly via `/dev/input/event*` (`GLib.unix_fd_add` + `inotify` hotplug tracking) with `<10ms` wake latency and `0%` idle CPU polling — ignoring Mutter `Meta.IdleMonitor` false resets from wireless mouse power-save disconnects (`DEVICE_REMOVED`), DisplayPort/HDMI ALSA audio jack switches, virtual devices (`ydotoold`, XTEST, RemoteDesktop), `UPower` property updates, and 1–5 count optical sensor micro-jitter.
- **Deep DPMS Sleep Lock (`PowerSaveMode = 3`):** Upgrades external display sleep (such as Quick Settings `display-sleep@yuup.com`) to deep hardware DPMS `Off` (`3`) and blocks spurious non-physical `PowerSaveMode = 0` wakes by immediately re-asserting `PowerSaveMode = 3` until physical mouse or keyboard input occurs.
- **Active-Playback Media Inhibitor (`--inhibit-mode active|process|none`):** Sleeps monitors after `--idle-minutes` (default `5`) of physical inactivity — even when browsers hold stale `Video Wake Lock`s or ghost silent audio nodes — while deferring auto-sleep only during **actual media playback**:
  - **MPRIS (`org.mpris.MediaPlayer2.*`):** Checks session D-Bus `PlaybackStatus == "Playing"` (browsers, VLC, Spotify, etc.), ignoring `Paused`/`Stopped` tabs.
  - **PipeWire / PulseAudio (`pw-dump` + `pactl` fallback):** Matches `--inhibit-procs` strictly by `/proc/<pid>/comm` and executable basename (never full command lines, eliminating false positives from unrelated daemons mentioning player names in CLI flags) and requires a live, uncorked, unmuted audio output stream so open-but-idle players (like Plex Desktop on the home screen or paused `mpv`) still allow displays to sleep.
  - **Post-Playback Grace Countdown:** Tracks when active playback ends so monitors wait a full `--idle-minutes` interval after a movie or video finishes instead of blanking immediately.
- **Wake-Stamp `evdev` Corroboration & Post-Wake Contest Recovery:** Tags physical wake stamps, requires kernel `evdev` hardware input corroboration for untagged legacy wake stamps whenever physical `/dev/input/event*` watchers are active, resets the physical idle clock cleanly on every wake path, writes `$XDG_RUNTIME_DIR/yuup-display-idle-sleep` on auto-idle sleep so manual-sleep hooks can distinguish idle blanking from manual clicks, and guards genuine physical `evdev` wakes against `<600ms` stale-extension sleep bounces.

## Install

```bash
install -Dm755 gnome-idle-watcher.sh ~/.local/bin/gnome-idle-watcher.sh
install -Dm644 gnome-idle-watcher.service ~/.config/systemd/user/gnome-idle-watcher.service
systemctl --user daemon-reload && systemctl --user restart gnome-idle-watcher.service
```

## Options

```bash
gnome-idle-watcher.sh --idle-minutes 5 --inhibit-mode active --inhibit-procs "plex|mpv|vlc" --poll-active 2
```

## License

GPL-3.0-or-later — [labs.yuup.com](https://yuup.com/labs)
