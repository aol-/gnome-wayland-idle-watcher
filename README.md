# GNOME Wayland Idle Watcher (`gnome-wayland-idle-watcher`)

Lightweight `busctl` DPMS idle power-save daemon for GNOME 46–51+ on Wayland (`org.gnome.Mutter.DisplayConfig` + `IdleMonitor`). Puts monitors cleanly into DPMS sleep after idle inactivity even when native GNOME idle blanking gets inhibited or unreliable, while automatically skipping blanking whenever media players (`plex`, `mpv`, `vlc`, etc.) are running.

## Install

```bash
install -Dm755 gnome-idle-watcher.sh ~/.local/bin/gnome-idle-watcher.sh
install -Dm644 gnome-idle-watcher.service ~/.config/systemd/user/gnome-idle-watcher.service
systemctl --user daemon-reload && systemctl --user enable --now gnome-idle-watcher.service
```

## Options

```bash
gnome-idle-watcher.sh --idle-minutes 15 --inhibit-procs "plex|mpv|vlc"
```

## License

GPL-3.0-or-later — [labs.yuup.com](https://yuup.com/labs)
