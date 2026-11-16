#!/usr/bin/env bash
set -euo pipefail

IDLE_MINUTES="${IDLE_MINUTES:-15}"
INHIBIT_PROCS="${INHIBIT_PROCS:-plex|mpv|vlc}"
ACTIVE_POLL="${ACTIVE_POLL:-10}"
BLANK_POLL="${BLANK_POLL:-2}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --idle-minutes) IDLE_MINUTES="$2"; shift 2 ;;
        --inhibit-procs) INHIBIT_PROCS="$2"; shift 2 ;;
        --poll-active) ACTIVE_POLL="$2"; shift 2 ;;
        --poll-blanked) BLANK_POLL="$2"; shift 2 ;;
        -h|--help)
            cat <<EOF
Usage: $(basename "$0") [--idle-minutes 15] [--inhibit-procs "plex|mpv|vlc"]

Forces GNOME Wayland monitor DPMS sleep via org.gnome.Mutter.DisplayConfig
after idle timeout while inhibiting blanking whenever matching media processes run.
EOF
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

BLANK_MS=$(( IDLE_MINUTES * 60 * 1000 ))
IS_BLANKED=0

set_display_power() {
    local mode="$1" # 1 = standby/sleep, 0 = on
    busctl --user set-property org.gnome.Mutter.DisplayConfig /org/gnome/Mutter/DisplayConfig org.gnome.Mutter.DisplayConfig PowerSaveMode i "$mode" 2>/dev/null || \
    busctl --user call org.gnome.Mutter.DisplayConfig /org/gnome/Mutter/DisplayConfig org.gnome.Mutter.DisplayConfig SetPowerSaveMode i "$mode" 2>/dev/null || true
}

while true; do
    IDLE=$(busctl --user call org.gnome.Mutter.IdleMonitor /org/gnome/Mutter/IdleMonitor/Core org.gnome.Mutter.IdleMonitor GetIdletime 2>/dev/null | awk '{print $2}')

    if [[ -n "$INHIBIT_PROCS" ]] && pgrep -fi "$INHIBIT_PROCS" >/dev/null 2>&1; then
        sleep "$ACTIVE_POLL"
        continue
    fi

    if [[ -n "${IDLE:-}" && "$IDLE" =~ ^[0-9]+$ ]]; then
        if (( IDLE >= BLANK_MS && IS_BLANKED == 0 )); then
            set_display_power 1
            IS_BLANKED=1
        elif (( IS_BLANKED == 1 && IDLE < BLANK_MS )); then
            set_display_power 0
            IS_BLANKED=0
        fi
    fi

    if (( IS_BLANKED == 1 )); then
        sleep "$BLANK_POLL"
    else
        sleep "$ACTIVE_POLL"
    fi
done
