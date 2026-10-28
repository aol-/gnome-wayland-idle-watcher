#!/usr/bin/env bash

BLANK_MS=300000    # 5 minutes: put monitors to sleep (DPMS off)
IS_BLANKED=0

while true; do
    IDLE=$(busctl --user call org.gnome.Mutter.IdleMonitor /org/gnome/Mutter/IdleMonitor/Core org.gnome.Mutter.IdleMonitor GetIdletime 2>/dev/null | awk '{print $2}')
    # Skip idle checks if any Plex process (client or server) is running
    if pgrep -i "plex" > /dev/null; then
        sleep 10
        continue
    fi

    if [[ -n "$IDLE" && "$IDLE" =~ ^[0-9]+$ ]]; then
        if (( IDLE >= BLANK_MS )); then
            if (( IS_BLANKED == 0 )); then
                busctl --user call org.gnome.Mutter.DisplayConfig /org/gnome/Mutter/DisplayConfig org.gnome.Mutter.DisplayConfig SetPowerSaveMode i 1
                IS_BLANKED=1
            fi
        elif (( IS_BLANKED == 1 && IDLE < BLANK_MS )); then
            busctl --user call org.gnome.Mutter.DisplayConfig /org/gnome/Mutter/DisplayConfig org.gnome.Mutter.DisplayConfig SetPowerSaveMode i 0
            IS_BLANKED=0
        fi
    fi

    sleep 10
done
