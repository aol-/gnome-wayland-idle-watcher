# GNOME Wayland Idle Watcher (`gnome-wayland-idle-watcher`)

Event-driven deep DPMS sleep & physical-only wake guardian for GNOME 46–51+ on Wayland (`org.gnome.Mutter.DisplayConfig` + `org.gnome.Mutter.IdleMonitor` + Linux `evdev` `/dev/input/event*`).

## Features (`v1.5.0`)

- **Physical-Only Wake (`evdev`):** Monitors physical USB/Bluetooth/PS2/I2C keyboards and mice directly via `/dev/input/event*` (`GLib.unix_fd_add` + `inotify` hotplug tracking) with `<10ms` wake latency and `0%` idle CPU polling — ignoring Mutter `Meta.IdleMonitor` false resets from wireless mouse power-save disconnects (`DEVICE_REMOVED`), DisplayPort/HDMI ALSA audio jack switches, virtual devices (`ydotoold`, XTEST, RemoteDesktop), `UPower` property updates, and 1–5 count optical sensor micro-jitter.
- **Deep DPMS Sleep Lock (`PowerSaveMode = 3`):** Upgrades external display sleep (such as Quick Settings `display-sleep@yuup.com`) to deep hardware DPMS `Off` (`3`) and blocks spurious non-physical `PowerSaveMode = 0` wakes by immediately re-asserting `PowerSaveMode = 3` until physical mouse or keyboard input occurs.
- **Active-Playback Media Inhibitor (`--inhibit-mode active|process|none`):** Sleeps monitors after `--idle-minutes` (default `5`) of physical inactivity — even when browsers hold stale `Video Wake Lock`s or ghost silent audio nodes — while deferring auto-sleep only during **actual media playback**:
  - **MPRIS (`org.mpris.MediaPlayer2.*`):** Checks session D-Bus `PlaybackStatus == "Playing"` (browsers, VLC, Spotify, etc.), ignoring `Paused`/`Stopped` tabs.
  - **PipeWire / PulseAudio (`pw-dump` + `pactl` fallback):** Matches `--inhibit-procs` by `/proc/<pid>/comm`, executable basename, or PipeWire stream metadata (supporting containerized/Flatpak players without false-positive cmdline matching) and requires a live, uncorked, unmuted audio output stream.
  - **Post-Playback Grace Countdown:** Tracks when active playback ends so monitors wait a full `--idle-minutes` interval after a movie or video finishes instead of blanking immediately.
- **D-Bus & PipeWire Restart Hardening:** Disables `exit_on_close` on session D-Bus connections, monitors `org.freedesktop.DBus.NameOwnerChanged` for `org.gnome.Mutter.DisplayConfig`, automatically reconnects with exponential backoff (`1s–30s`) across session bus drops or GNOME Shell restarts, resyncs `PowerSaveMode` and signal subscriptions when Mutter returns, and falls back smoothly to `pactl` while PipeWire restarts.
- **Diagnostics (`--status`, `--dry-run`, `--json`):** Inspects session D-Bus connectivity, `PowerSaveMode`, `org.gnome.Mutter.IdleMonitor.GetIdletime`, classified physical input devices, MPRIS players, PipeWire/PulseAudio streams, runtime stamps, and idle sleep decisions without modifying display power state.
- **Wake-Stamp `evdev` Corroboration & Post-Wake Contest Recovery:** Tags physical wake stamps, requires kernel `evdev` hardware input corroboration for untagged legacy wake stamps whenever physical `/dev/input/event*` watchers are active, resets the physical idle clock cleanly on every wake path, writes `$XDG_RUNTIME_DIR/yuup-display-idle-sleep` on auto-idle sleep, and guards genuine physical `evdev` wakes against `<600ms` stale-extension sleep bounces.

## Install

```bash
install -Dm755 gnome-idle-watcher.sh ~/.local/bin/gnome-idle-watcher.sh
install -Dm644 gnome-idle-watcher.service ~/.config/systemd/user/gnome-idle-watcher.service
systemctl --user daemon-reload && systemctl --user restart gnome-idle-watcher.service
```

## Usage & Diagnostics

```bash
# Run guardian daemon
gnome-idle-watcher.sh --idle-minutes 5 --inhibit-mode active --inhibit-procs "plex|mpv|vlc" --poll-active 2

# Inspect live status (human-readable or JSON)
gnome-idle-watcher.sh --status
gnome-idle-watcher.sh --status --json

# Dry-run idle & media-inhibition decision without changing PowerSaveMode
gnome-idle-watcher.sh --dry-run
gnome-idle-watcher.sh --dry-run --json
```

## Testing

Run the isolated `/tmp` integration & mocked-fixture test suite (launches a private `dbus-daemon` in `/tmp`, never touches live desktop services or user session D-Bus):

```bash
bash tests/test_idle_watcher.sh
```

## License

GPL-3.0-or-later — [labs.yuup.com](https://yuup.com/labs)
