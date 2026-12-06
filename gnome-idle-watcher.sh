#!/usr/bin/env bash
set -euo pipefail

IDLE_MINUTES="${IDLE_MINUTES:-15}"
INHIBIT_PROCS="${INHIBIT_PROCS:-plex|mpv|vlc}"
ACTIVE_POLL="${ACTIVE_POLL:-2}"
BLANK_POLL="${BLANK_POLL:-0.5}"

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
Also detects external PowerSaveMode sleep (e.g., Quick Settings Display Sleep)
and wakes displays immediately on any keypress or mouse movement.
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
LAST_IDLE=0

get_display_power() {
    busctl --user get-property org.gnome.Mutter.DisplayConfig /org/gnome/Mutter/DisplayConfig org.gnome.Mutter.DisplayConfig PowerSaveMode 2>/dev/null | awk '{print $2}' || true
}

get_idle_ms() {
    busctl --user call org.gnome.Mutter.IdleMonitor /org/gnome/Mutter/IdleMonitor/Core org.gnome.Mutter.IdleMonitor GetIdletime 2>/dev/null | awk '{print $2}' || true
}

set_display_power() {
    local mode="$1" # 1 = standby/sleep, 0 = on
    local attempt current
    for attempt in 1 2 3; do
        busctl --user set-property org.gnome.Mutter.DisplayConfig /org/gnome/Mutter/DisplayConfig org.gnome.Mutter.DisplayConfig PowerSaveMode i "$mode" 2>/dev/null || \
        busctl --user call org.gnome.Mutter.DisplayConfig /org/gnome/Mutter/DisplayConfig org.gnome.Mutter.DisplayConfig SetPowerSaveMode i "$mode" 2>/dev/null || true

        if [[ "$mode" == "0" ]]; then
            current=$(get_display_power)
            if [[ -z "${current:-}" || "$current" == "0" ]]; then
                return 0
            fi
            sleep 0.25
        else
            return 0
        fi
    done
}

while true; do
    POWER=$(get_display_power)
    IDLE=$(get_idle_ms)

    # Always wake already-sleeping displays on user activity BEFORE media-inhibit checks,
    # so externally blanked displays (e.g. Display Sleep button) never stay stuck dark.
    if [[ -n "${POWER:-}" && "$POWER" =~ ^[0-9]+$ && "$POWER" != "0" ]]; then
        if [[ -n "${IDLE:-}" && "$IDLE" =~ ^[0-9]+$ ]]; then
            if (( IS_BLANKED == 0 )); then
                IS_BLANKED=1
                LAST_IDLE="$IDLE"
                echo "[display-wake] Detected displays asleep (PowerSaveMode=$POWER, idle=${IDLE}ms); armed fast wake watch."
            elif (( IDLE < LAST_IDLE )); then
                echo "[display-wake] User activity detected (idle=${IDLE}ms < ${LAST_IDLE}ms); waking displays."
                set_display_power 0
                IS_BLANKED=0
                LAST_IDLE=0
            else
                LAST_IDLE="$IDLE"
            fi
        fi
        sleep "$BLANK_POLL"
        continue
    fi

    if (( IS_BLANKED == 1 )); then
        IS_BLANKED=0
        LAST_IDLE=0
    fi

    if [[ -n "$INHIBIT_PROCS" ]] && pgrep -fi "$INHIBIT_PROCS" >/dev/null 2>&1; then
        sleep "$ACTIVE_POLL"
        continue
    fi

    if [[ -n "${IDLE:-}" && "$IDLE" =~ ^[0-9]+$ ]]; then
        if (( IDLE >= BLANK_MS )); then
            set_display_power 1
            IS_BLANKED=1
            LAST_IDLE="$IDLE"
            sleep "$BLANK_POLL"
            continue
        fi
    fi

    sleep "$ACTIVE_POLL"
done
