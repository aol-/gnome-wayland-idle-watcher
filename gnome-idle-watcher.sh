#!/usr/bin/env bash

BLANK_MS=900000    # 15 minutes (900,000 ms): put monitors to sleep (DPMS off)
IS_BLANKED=0

set_display_power() {
    local mode="$1" # 1 = sleep/standby, 0 = on
    # In modern Mutter (GNOME 46+), PowerSaveMode is a writable D-Bus property.
    # Fallback to SetPowerSaveMode method if property is unsupported.
    busctl --user set-property org.gnome.Mutter.DisplayConfig /org/gnome/Mutter/DisplayConfig org.gnome.Mutter.DisplayConfig PowerSaveMode i "$mode" 2>/dev/null || \
    busctl --user call org.gnome.Mutter.DisplayConfig /org/gnome/Mutter/DisplayConfig org.gnome.Mutter.DisplayConfig SetPowerSaveMode i "$mode" 2>/dev/null
}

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
                set_display_power 1
                IS_BLANKED=1
            fi
        elif (( IS_BLANKED == 1 && IDLE < BLANK_MS )); then
            set_display_power 0
            IS_BLANKED=0
        fi
    fi

    if (( IS_BLANKED == 1 )); then
        sleep 2
    else
        sleep 10
    fi
done
