#!/usr/bin/env bash
set -euo pipefail

VERSION="1.5.0"
IDLE_MINUTES="${IDLE_MINUTES:-5}"
INHIBIT_PROCS="${INHIBIT_PROCS:-plex|mpv|vlc}"
INHIBIT_MODE="${INHIBIT_MODE:-active}"
ACTIVE_POLL="${ACTIVE_POLL:-2}"
BLANK_POLL="${BLANK_POLL:-0.5}"
MODE="daemon"
STATUS="0"
WATCH="0"
DRY_RUN="0"
JSON_OUT="0"

require_arg() {
    if [[ $# -lt 2 || -z "${2:-}" || "${2:-}" == --* ]]; then
        echo "Option $1 requires a value." >&2
        exit 2
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --idle-minutes)
            require_arg "$1" "${2:-}"
            IDLE_MINUTES="$2"
            shift 2
            ;;
        --inhibit-procs)
            require_arg "$1" "${2:-}"
            INHIBIT_PROCS="$2"
            shift 2
            ;;
        --inhibit-mode)
            require_arg "$1" "${2:-}"
            INHIBIT_MODE="$2"
            shift 2
            ;;
        --poll-active)
            require_arg "$1" "${2:-}"
            ACTIVE_POLL="$2"
            shift 2
            ;;
        --poll-blanked)
            require_arg "$1" "${2:-}"
            BLANK_POLL="$2"
            shift 2
            ;;
        --status)
            STATUS="1"
            shift
            ;;
        --dry-run)
            DRY_RUN="1"
            shift
            ;;
        --watch|--loop)
            WATCH="1"
            shift
            ;;
        --json)
            JSON_OUT="1"
            shift
            ;;
        -V|--version)
            echo "gnome-wayland-idle-watcher ${VERSION}"
            exit 0
            ;;
        -h|--help)
            cat <<EOF
Usage: $(basename "$0") [OPTIONS]

gnome-wayland-idle-watcher ${VERSION}
Event-driven GNOME Wayland deep DPMS sleep & physical-wake guardian.

Options:
  --idle-minutes N          Idle minutes before deep sleep (default: 5, 0 disables auto-idle)
  --inhibit-procs REGEX     Process/stream regex for media inhibition (default: "plex|mpv|vlc")
  --inhibit-mode MODE       Media inhibition mode: active|process|none (default: active)
  --poll-active SEC         Active periodic check interval in seconds (default: 2)
  --poll-blanked SEC        Retained for CLI compatibility (default: 0.5)
  --status                  Print live D-Bus, Mutter DisplayConfig/IdleMonitor, evdev,
                            MPRIS, PipeWire, and runtime-stamp diagnostics and exit
  --dry-run                 Evaluate idle & media-inhibition decision without changing
                            PowerSaveMode or writing runtime stamps (single pass by default;
                            combine with --watch to run continuous dry-run monitoring)
  --json                    Emit machine-readable JSON for --status or --dry-run
  -V, --version             Print version and exit
  -h, --help                Show this help and exit

Details:
- Puts monitors into deep hardware DPMS sleep (PowerSaveMode=3 / Off) after
  physical mouse/keyboard inactivity.
- Media inhibition modes (--inhibit-mode):
  * active (default): Only defer idle sleep while media is actively playing —
    either via MPRIS (PlaybackStatus=Playing for browsers/players) or an active,
    uncorked, unmuted PipeWire/PulseAudio output stream matching --inhibit-procs.
    Resumes a full --idle-minutes countdown once playback stops.
  * process: Defer idle sleep whenever a process whose comm/executable matches
    --inhibit-procs is running.
  * none: Always sleep displays on physical inactivity regardless of media apps.
- Automatically reconnects to session D-Bus and resyncs PowerSaveMode across
  GNOME Shell and PipeWire restarts.
- Wakes displays immediately (<10ms) ONLY on genuine physical mouse or
  physical keyboard hardware input via /dev/input/event*.
EOF
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

if [[ "$STATUS" == "1" ]]; then
    MODE="status"
elif [[ "$DRY_RUN" == "1" && "$WATCH" == "0" ]]; then
    MODE="dry-run"
else
    MODE="daemon"
fi

export GIW_VERSION="$VERSION"
export GIW_IDLE_MINUTES="$IDLE_MINUTES"
export GIW_INHIBIT_PROCS="$INHIBIT_PROCS"
export GIW_INHIBIT_MODE="$INHIBIT_MODE"
export GIW_ACTIVE_POLL="$ACTIVE_POLL"
export GIW_BLANK_POLL="$BLANK_POLL"
export GIW_MODE="$MODE"
export GIW_DRY_RUN="$DRY_RUN"
export GIW_JSON="$JSON_OUT"

exec /usr/bin/python3 - <<'PY'
import errno
import glob
import json
import math
import os
import re
import shutil
import signal
import struct
import subprocess
import sys

import gi
gi.require_version("Gio", "2.0")
gi.require_version("GLib", "2.0")
from gi.repository import Gio, GLib
try:
    gi.require_version("GLibUnix", "2.0")
    from gi.repository import GLibUnix
    unix_fd_add_full = GLibUnix.fd_add_full
    unix_signal_add = GLibUnix.signal_add
except (ValueError, ImportError):
    unix_fd_add_full = GLib.unix_fd_add_full
    unix_signal_add = GLib.unix_signal_add


def _parse_non_negative_float(env_name: str, default: str, allow_zero: bool = True) -> float:
    raw = os.environ.get(env_name, default)
    try:
        val = float(raw)
    except ValueError:
        sys.stderr.write(f"Invalid numeric value for {env_name}: '{raw}'\n")
        sys.exit(2)
    if not math.isfinite(val) or val < 0 or (not allow_zero and val <= 0):
        op = ">=" if allow_zero else ">"
        sys.stderr.write(f"Value for {env_name} must be finite and {op} 0 (got '{raw}')\n")
        sys.exit(2)
    return val


VERSION = os.environ.get("GIW_VERSION", "1.5.0")
IDLE_MINUTES = _parse_non_negative_float("GIW_IDLE_MINUTES", "5", allow_zero=True)
INHIBIT_PROCS = os.environ.get("GIW_INHIBIT_PROCS", "plex|mpv|vlc")
INHIBIT_MODE = os.environ.get("GIW_INHIBIT_MODE", "active").strip().lower()
if INHIBIT_MODE not in ("active", "process", "none"):
    sys.stderr.write(f"Unknown --inhibit-mode '{INHIBIT_MODE}'; expected active, process, or none.\n")
    sys.exit(2)
try:
    INHIBIT_PROCS_RE = re.compile(INHIBIT_PROCS, re.IGNORECASE) if INHIBIT_PROCS else None
except re.error as exc:
    sys.stderr.write(f"Invalid --inhibit-procs regex '{INHIBIT_PROCS}': {exc}\n")
    sys.exit(2)

ACTIVE_POLL_SEC = max(0.2, _parse_non_negative_float("GIW_ACTIVE_POLL", "2", allow_zero=False))
_parse_non_negative_float("GIW_BLANK_POLL", "0.5", allow_zero=False)

RUN_MODE = os.environ.get("GIW_MODE", "daemon").strip().lower()
DRY_RUN = os.environ.get("GIW_DRY_RUN", "0") == "1"
JSON_OUT = os.environ.get("GIW_JSON", "0") == "1"

SYS_INPUT_DIR = os.environ.get("GIW_SYS_INPUT_DIR", "/sys/class/input")
DEV_INPUT_DIR = os.environ.get("GIW_DEV_INPUT_DIR", "/dev/input")
PROC_DIR = os.environ.get("GIW_PROC_DIR", "/proc")

BLANK_US = int(IDLE_MINUTES * 60 * 1_000_000)
MEDIA_CHECK_INTERVAL_US = 5_000_000
DEEP_SLEEP_MODE = 3

WAKE_ARM_DELAY_MS = 350
SPURIOUS_WAKE_RECHECK_MS = 120
SLEEP_ENFORCE_VERIFY_MS = 420
WAKE_VERIFY_DELAY_MS = 280
PHYSICAL_WAKE_GRACE_US = 2_500_000
WAKE_CONTEST_WINDOW_US = 600_000
DBUS_RECONNECT_INITIAL_MS = 1000
DBUS_RECONNECT_MAX_MS = 30_000
DISPLAY_SLEEP_EXT_UUID = "display-sleep@yuup.com"

# Cumulative raw mouse counts within MOTION_WINDOW_US required to wake
# (filters 1-5 count high-DPI optical sensor micro-jitter from desk vibration).
MOTION_WAKE_COUNTS = 20
MOTION_WINDOW_US = 1_500_000

EVENT_STRUCT = struct.Struct("@llHHi")
EV_KEY = 0x01
EV_REL = 0x02

REL_X = 0x00
REL_Y = 0x01
REL_HWHEEL = 0x06
REL_WHEEL = 0x08
REL_WHEEL_HI_RES = 0x0B
REL_HWHEEL_HI_RES = 0x0C
SCROLL_CODES = {REL_WHEEL, REL_HWHEEL, REL_WHEEL_HI_RES, REL_HWHEEL_HI_RES}

BTN_TOUCH = 0x14A

PHYSICAL_BUS_TYPES = {
    0x0003,  # BUS_USB (wired USB & 2.4GHz wireless USB receivers)
    0x0005,  # BUS_BLUETOOTH
    0x0011,  # BUS_I8042 (PS/2)
    0x0018,  # BUS_I2C
    0x001C,  # BUS_SPI
}

IGNORED_NAME_RE = re.compile(
    r"(power button|sleep button|lid switch|video bus|pc speaker|"
    r"\bhda\b|hd-audio|hdmi/dp|system control$|consumer control$|"
    r"ydotool|virtual|xtest)",
    re.IGNORECASE,
)

DBUS_BUS = "org.freedesktop.DBus"
DBUS_PATH = "/org/freedesktop/DBus"
DISPLAY_BUS = "org.gnome.Mutter.DisplayConfig"
DISPLAY_PATH = "/org/gnome/Mutter/DisplayConfig"
IDLE_MONITOR_BUS = "org.gnome.Mutter.IdleMonitor"
IDLE_MONITOR_PATH = "/org/gnome/Mutter/IdleMonitor/Core"
PROPS_IFACE = "org.freedesktop.DBus.Properties"

POWER_SAVE_LABELS = {
    0: "on",
    1: "standby",
    2: "suspend",
    3: "off",
}


def log(msg: str) -> None:
    stream = sys.stderr if JSON_OUT else sys.stdout
    print(msg, file=stream, flush=True)


def unpack_variant(val):
    depth = 0
    while isinstance(val, GLib.Variant) and depth < 8:
        val = val.unpack()
        depth += 1
    return val


def unpack_variant_int(val) -> int | None:
    cur = unpack_variant(val)
    if isinstance(cur, tuple) and len(cur) == 1:
        cur = unpack_variant(cur[0])
    if isinstance(cur, bool):
        return None
    if isinstance(cur, (int, float)):
        return int(cur)
    return None


def get_runtime_dir() -> str:
    return os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"


def get_wake_stamp_path() -> str:
    return os.path.join(get_runtime_dir(), "yuup-display-physical-wake")


def get_idle_sleep_stamp_path() -> str:
    return os.path.join(get_runtime_dir(), "yuup-display-idle-sleep")


def get_sleep_state_path() -> str:
    return os.path.join(get_runtime_dir(), "yuup-display-sleep-state")


def write_idle_sleep_stamp() -> None:
    if DRY_RUN:
        return
    try:
        now_us = GLib.get_monotonic_time()
        path = get_idle_sleep_stamp_path()
        tmp = f"{path}.tmp.{os.getpid()}"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(f"{now_us} idle\n")
        os.replace(tmp, path)
    except OSError as exc:
        log(f"[display-sleep] Warning: failed to write idle sleep stamp: {exc}")


def write_wake_stamp() -> None:
    if DRY_RUN:
        return
    try:
        now_us = GLib.get_monotonic_time()
        path = get_wake_stamp_path()
        tmp = f"{path}.tmp.{os.getpid()}"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(f"{now_us} physical\n")
        os.replace(tmp, path)
    except OSError as exc:
        log(f"[display-wake] Warning: failed to write wake stamp: {exc}")


def has_recent_external_physical_wake(
    since_us: int,
    has_evdev_watchers: bool = False,
    last_evdev_activity_us: int = 0,
) -> bool:
    try:
        with open(get_wake_stamp_path(), "r", encoding="utf-8") as f:
            parts = f.read().strip().split()
        if not parts:
            return False
        stamp_us = int(parts[0])
        is_tagged_physical = len(parts) >= 2 and parts[1] == "physical"
    except (OSError, ValueError):
        return False
    now_us = GLib.get_monotonic_time()
    if not (stamp_us >= since_us and (now_us - stamp_us) <= PHYSICAL_WAKE_GRACE_US):
        return False
    if is_tagged_physical:
        return True
    if has_evdev_watchers:
        return (
            last_evdev_activity_us >= since_us
            and (now_us - last_evdev_activity_us) <= PHYSICAL_WAKE_GRACE_US
        )
    return True


def read_sysfs(path: str) -> str:
    try:
        with open(path, "r", encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return ""


def parse_bitmask(raw: str) -> int:
    val = 0
    for word in raw.split():
        val = (val << 64) | int(word, 16)
    return val


def classify_physical_input(event_name: str, check_readable: bool = True) -> tuple[bool, str]:
    sys_class = os.path.join(SYS_INPUT_DIR, event_name)
    try:
        real = os.path.realpath(sys_class)
    except OSError:
        return False, ""

    if "/devices/virtual/" in real:
        return False, ""

    dev_dir = os.path.join(sys_class, "device")
    name = read_sysfs(os.path.join(dev_dir, "name"))
    if not name or IGNORED_NAME_RE.search(name):
        return False, ""

    phys = read_sysfs(os.path.join(dev_dir, "phys"))
    if not phys or phys.upper() == "ALSA":
        return False, ""

    bus_hex = read_sysfs(os.path.join(dev_dir, "id", "bustype"))
    try:
        bus_id = int(bus_hex, 16)
    except ValueError:
        return False, ""

    if bus_id not in PHYSICAL_BUS_TYPES:
        return False, ""

    try:
        ev_mask = parse_bitmask(read_sysfs(os.path.join(dev_dir, "capabilities", "ev")))
        rel_mask = parse_bitmask(read_sysfs(os.path.join(dev_dir, "capabilities", "rel")))
        key_mask = parse_bitmask(read_sysfs(os.path.join(dev_dir, "capabilities", "key")))
    except ValueError:
        return False, ""

    is_pointer = bool((ev_mask & (1 << EV_REL)) and ((rel_mask & 0x3) == 0x3))
    is_touchpad = bool((ev_mask & (1 << EV_KEY)) and (key_mask & (1 << BTN_TOUCH)))
    qwerty_bits = ((1 << 42) - 1) << 16  # KEY_Q .. KEY_SPACE/KEY_CAPSLOCK range
    is_keyboard = bool((ev_mask & (1 << EV_KEY)) and (key_mask & qwerty_bits))

    if not (is_pointer or is_touchpad or is_keyboard):
        return False, ""

    if check_readable:
        dev_path = os.path.join(DEV_INPUT_DIR, event_name)
        if not os.access(dev_path, os.R_OK):
            return False, ""

    return True, name


class DeepSleepGuardian:
    def __init__(self, connect_now: bool = True) -> None:
        self.bus: Gio.DBusConnection | None = None
        self.loop = GLib.MainLoop()

        self.deep_sleep_locked = False
        self.wake_armed = False
        self.sleep_started_us = 0
        self.last_physical_input_us = GLib.get_monotonic_time()
        self.last_media_active_us = 0
        self.last_media_check_us = 0
        self._last_inhibit_reason = ""
        self.last_evdev_activity_us = 0
        self.last_physical_wake_us = 0
        self.last_ext_reset_us = 0

        self.motion_accum = 0
        self.last_motion_us = 0

        self.arm_timer_id = 0
        self.recheck_timer_id = 0
        self.enforce_timer_id = 0
        self.wake_verify_timer_id = 0
        self.deferred_sync_timer_id = 0
        self.poll_timer_id = 0
        self.reconnect_timer_id = 0

        self._props_sub_id = 0
        self._owner_sub_id = 0
        self._bus_closed_id = 0
        self._dbus_reconnect_delay_ms = DBUS_RECONNECT_INITIAL_MS
        self.dbus_reconnects = 0
        self.display_config_available = False
        self._pipewire_healthy = True
        self._last_pipewire_error = ""

        # event_name -> (fd, source_id, human_name)
        self.watched_devices: dict[str, tuple[int, int, str]] = {}
        self.dir_monitor = None

        if connect_now:
            self._connect_bus(initial=True)

    def _open_session_bus(self) -> Gio.DBusConnection | None:
        """Open an active session D-Bus connection, bypassing any closed GIO singleton."""
        try:
            addr = Gio.dbus_address_get_for_bus_sync(Gio.BusType.SESSION, None)
            if addr:
                bus = Gio.DBusConnection.new_for_address_sync(
                    addr,
                    Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT
                    | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION,
                    None,
                    None,
                )
                bus.set_exit_on_close(False)
                return bus
        except Exception:
            pass

        try:
            bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
            if bus and not bus.is_closed():
                bus.set_exit_on_close(False)
                return bus
        except Exception:
            pass
        return None

    def _unsubscribe_dbus_signals(self) -> None:
        if self.bus is not None:
            for attr in ("_props_sub_id", "_owner_sub_id"):
                sub_id = getattr(self, attr, 0)
                if sub_id:
                    try:
                        self.bus.signal_unsubscribe(sub_id)
                    except Exception:
                        pass
                    setattr(self, attr, 0)
            if self._bus_closed_id:
                try:
                    self.bus.disconnect(self._bus_closed_id)
                except Exception:
                    pass
                self._bus_closed_id = 0
        else:
            self._props_sub_id = 0
            self._owner_sub_id = 0
            self._bus_closed_id = 0

    def _subscribe_dbus_signals(self) -> None:
        if self.bus is None or self.bus.is_closed():
            return
        self._unsubscribe_dbus_signals()
        self._bus_closed_id = self.bus.connect("closed", self._on_bus_closed)
        self._props_sub_id = self.bus.signal_subscribe(
            DISPLAY_BUS,
            PROPS_IFACE,
            "PropertiesChanged",
            DISPLAY_PATH,
            DISPLAY_BUS,
            Gio.DBusSignalFlags.NONE,
            self._on_display_props_changed,
        )
        self._owner_sub_id = self.bus.signal_subscribe(
            DBUS_BUS,
            DBUS_BUS,
            "NameOwnerChanged",
            DBUS_PATH,
            DISPLAY_BUS,
            Gio.DBusSignalFlags.NONE,
            self._on_display_owner_changed,
        )

    def _connect_bus(self, initial: bool = False, subscribe: bool = False) -> bool:
        if self.bus is not None and not self.bus.is_closed():
            if subscribe and not self._props_sub_id:
                self._subscribe_dbus_signals()
            return True

        self._unsubscribe_dbus_signals()
        self.bus = self._open_session_bus()
        if self.bus is None:
            self.display_config_available = False
            if not initial:
                log("[dbus] Session D-Bus unavailable; will retry.")
            return False

        self._dbus_reconnect_delay_ms = DBUS_RECONNECT_INITIAL_MS
        if not initial:
            self.dbus_reconnects += 1
            log(f"[dbus] Reconnected to session D-Bus (attempt #{self.dbus_reconnects}).")
        if subscribe:
            self._subscribe_dbus_signals()
        return True

    def _on_bus_closed(self, _conn, remote_peer_vanished: bool, error) -> None:
        reason = error.message if error is not None else ("peer vanished" if remote_peer_vanished else "closed")
        log(f"[dbus] Session D-Bus connection closed ({reason}); scheduling reconnect.")
        self._unsubscribe_dbus_signals()
        self.bus = None
        self.display_config_available = False
        self._schedule_dbus_reconnect()

    def _schedule_dbus_reconnect(self) -> None:
        if self.reconnect_timer_id:
            return
        delay = self._dbus_reconnect_delay_ms
        self._dbus_reconnect_delay_ms = min(DBUS_RECONNECT_MAX_MS, delay * 2)
        self.reconnect_timer_id = GLib.timeout_add(delay, self._dbus_reconnect_cb)

    def _dbus_reconnect_cb(self) -> bool:
        self.reconnect_timer_id = 0
        if self._connect_bus(initial=False, subscribe=True):
            self._resync_after_shell_reconnect()
            return GLib.SOURCE_REMOVE
        self._schedule_dbus_reconnect()
        return GLib.SOURCE_REMOVE

    def _on_display_owner_changed(self, _conn, _sender, _path, _iface, _sig, params) -> None:
        try:
            name, old_owner, new_owner = params.unpack()
        except Exception:
            return
        if name != DISPLAY_BUS:
            return
        if not new_owner:
            self.display_config_available = False
            log(
                f"[dbus] {DISPLAY_BUS} vanished (old_owner={old_owner}); "
                "waiting for GNOME Shell restart."
            )
            return

        log(
            f"[dbus] {DISPLAY_BUS} reappeared (new_owner={new_owner}); "
            "resubscribing and resyncing PowerSaveMode."
        )
        self.display_config_available = True
        self._resync_after_shell_reconnect()

    def _resync_after_shell_reconnect(self) -> None:
        if self.bus is None or self.bus.is_closed():
            return
        # Re-establish PropertiesChanged subscription so any bus/owner transition is bound cleanly.
        if self._props_sub_id:
            try:
                self.bus.signal_unsubscribe(self._props_sub_id)
            except Exception:
                pass
            self._props_sub_id = self.bus.signal_subscribe(
                DISPLAY_BUS,
                PROPS_IFACE,
                "PropertiesChanged",
                DISPLAY_PATH,
                DISPLAY_BUS,
                Gio.DBusSignalFlags.NONE,
                self._on_display_props_changed,
            )

        mode = self.get_power_save_mode()
        if mode is None:
            return
        self.display_config_available = True
        if mode != 0 and not self.deep_sleep_locked:
            self.enter_deep_sleep_lock(mode, immediate_arm=True)
        elif mode != 0 and mode != DEEP_SLEEP_MODE and self.deep_sleep_locked:
            log(f"[dbus] GNOME Shell restarted in shallow PowerSaveMode={mode}; upgrading to {DEEP_SLEEP_MODE}.")
            self.set_power_save_mode(DEEP_SLEEP_MODE)
        elif mode == 0 and self.deep_sleep_locked:
            if has_recent_external_physical_wake(
                self.sleep_started_us,
                bool(self.watched_devices),
                self.last_evdev_activity_us,
            ):
                log("[dbus] Physical wake stamp present after GNOME Shell restart; unlocking.")
                self.deep_sleep_locked = False
                self.wake_armed = False
                self.last_physical_input_us = GLib.get_monotonic_time()
                self._clear_all_timers()
            else:
                log("[dbus] GNOME Shell restarted while deep-sleep locked; re-asserting PowerSaveMode=3.")
                self.set_power_save_mode(DEEP_SLEEP_MODE)

    def _handle_bus_error(self, exc: Exception) -> None:
        if self.bus is not None and self.bus.is_closed():
            self._unsubscribe_dbus_signals()
            self.bus = None
            self.display_config_available = False
            if RUN_MODE == "daemon":
                self._schedule_dbus_reconnect()

    def get_power_save_mode(self) -> int | None:
        if self.bus is None or self.bus.is_closed():
            return None
        try:
            res = self.bus.call_sync(
                DISPLAY_BUS,
                DISPLAY_PATH,
                PROPS_IFACE,
                "Get",
                GLib.Variant("(ss)", (DISPLAY_BUS, "PowerSaveMode")),
                GLib.VariantType.new("(v)"),
                Gio.DBusCallFlags.NONE,
                2000,
                None,
            )
            mode = unpack_variant_int(res)
            self.display_config_available = mode is not None
            return mode
        except Exception as exc:
            self.display_config_available = False
            self._handle_bus_error(exc)
            return None

    def get_mutter_idle_ms(self) -> int | None:
        if self.bus is None or self.bus.is_closed():
            return None
        try:
            res = self.bus.call_sync(
                IDLE_MONITOR_BUS,
                IDLE_MONITOR_PATH,
                IDLE_MONITOR_BUS,
                "GetIdletime",
                None,
                GLib.VariantType.new("(t)"),
                Gio.DBusCallFlags.NONE,
                1500,
                None,
            )
            return unpack_variant_int(res)
        except Exception as exc:
            self._handle_bus_error(exc)
            return None

    def set_power_save_mode(self, mode: int) -> bool:
        if DRY_RUN:
            log(f"[dry-run] Would set PowerSaveMode={mode} ({POWER_SAVE_LABELS.get(mode, 'unknown')}).")
            return True
        if self.bus is None or self.bus.is_closed():
            return False
        try:
            self.bus.call_sync(
                DISPLAY_BUS,
                DISPLAY_PATH,
                PROPS_IFACE,
                "Set",
                GLib.Variant("(ssv)", (DISPLAY_BUS, "PowerSaveMode", GLib.Variant("i", mode))),
                None,
                Gio.DBusCallFlags.NONE,
                2000,
                None,
            )
            return True
        except Exception as exc:
            self._handle_bus_error(exc)
            log(f"[display-sleep] Warning: failed to set PowerSaveMode={mode}: {exc}")
            return False

    def deactivate_screensaver_async(self) -> None:
        if DRY_RUN or self.bus is None or self.bus.is_closed():
            return
        try:
            self.bus.call(
                "org.gnome.ScreenSaver",
                "/org/gnome/ScreenSaver",
                "org.gnome.ScreenSaver",
                "SetActive",
                GLib.Variant("(b)", (False,)),
                None,
                Gio.DBusCallFlags.NONE,
                1000,
                None,
                None,
            )
        except Exception:
            pass

    def reset_stale_display_sleep_ext(self) -> None:
        if DRY_RUN or self.bus is None or self.bus.is_closed():
            return
        now_us = GLib.get_monotonic_time()
        if (now_us - self.last_ext_reset_us) < 1_000_000:
            return
        self.last_ext_reset_us = now_us
        for method in ("DisableExtension", "EnableExtension"):
            try:
                self.bus.call_sync(
                    "org.gnome.Shell.Extensions",
                    "/org/gnome/Shell/Extensions",
                    "org.gnome.Shell.Extensions",
                    method,
                    GLib.Variant("(s)", (DISPLAY_SLEEP_EXT_UUID,)),
                    None,
                    Gio.DBusCallFlags.NONE,
                    1500,
                    None,
                )
            except Exception:
                return
        log(f"[display-wake] Cleared contested sleep lock on {DISPLAY_SLEEP_EXT_UUID}.")

    def _clear_timer(self, attr: str) -> None:
        tid = getattr(self, attr, 0)
        if tid:
            GLib.Source.remove(tid)
            setattr(self, attr, 0)

    def _clear_all_timers(self, include_lifecycle: bool = False) -> None:
        attrs = [
            "arm_timer_id",
            "recheck_timer_id",
            "enforce_timer_id",
            "wake_verify_timer_id",
            "deferred_sync_timer_id",
        ]
        if include_lifecycle:
            attrs.extend(["poll_timer_id", "reconnect_timer_id"])
        for attr in attrs:
            self._clear_timer(attr)

    def discover_physical_devices(self, check_readable: bool = True) -> list[dict[str, str]]:
        devices: list[dict[str, str]] = []
        pattern = os.path.join(SYS_INPUT_DIR, "event*")
        for sys_ev in sorted(glob.glob(pattern)):
            ev_name = os.path.basename(sys_ev)
            ok, dev_label = classify_physical_input(ev_name, check_readable=check_readable)
            if ok:
                devices.append({
                    "event": ev_name,
                    "path": os.path.join(DEV_INPUT_DIR, ev_name),
                    "name": dev_label,
                })
        return devices

    def sync_input_devices(self) -> None:
        pattern = os.path.join(SYS_INPUT_DIR, "event*")
        for sys_ev in sorted(glob.glob(pattern)):
            ev_name = os.path.basename(sys_ev)
            if ev_name in self.watched_devices:
                continue
            ok, dev_label = classify_physical_input(ev_name, check_readable=True)
            if not ok:
                continue
            dev_path = os.path.join(DEV_INPUT_DIR, ev_name)
            try:
                fd = os.open(dev_path, os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC)
            except OSError:
                continue
            cond = GLib.IOCondition.IN | GLib.IOCondition.ERR | GLib.IOCondition.HUP
            src_id = unix_fd_add_full(
                GLib.PRIORITY_HIGH,
                fd,
                cond,
                self._on_input_fd,
                ev_name,
            )
            self.watched_devices[ev_name] = (fd, src_id, dev_label)

    def drain_input_devices(self) -> None:
        for ev_name, (fd, _src_id, _label) in list(self.watched_devices.items()):
            try:
                while os.read(fd, 4080):
                    pass
            except BlockingIOError:
                pass
            except OSError:
                self._close_device(ev_name)

    def _close_device(self, ev_name: str) -> None:
        entry = self.watched_devices.pop(ev_name, None)
        if not entry:
            return
        fd, src_id, _label = entry
        if src_id:
            GLib.Source.remove(src_id)
        try:
            os.close(fd)
        except OSError:
            pass

    def _on_dev_dir_changed(self, _monitor, file_obj, _other, event_type) -> None:
        if event_type in (
            Gio.FileMonitorEvent.CREATED,
            Gio.FileMonitorEvent.CHANGES_DONE_HINT,
            Gio.FileMonitorEvent.ATTRIBUTE_CHANGED,
        ):
            base = file_obj.get_basename() if file_obj else ""
            if base.startswith("event"):
                self.sync_input_devices()
                self._clear_timer("deferred_sync_timer_id")
                self.deferred_sync_timer_id = GLib.timeout_add(150, self._deferred_sync_devices)

    def _deferred_sync_devices(self) -> bool:
        self.deferred_sync_timer_id = 0
        self.sync_input_devices()
        return GLib.SOURCE_REMOVE

    def _on_input_fd(self, fd: int, condition: GLib.IOCondition, ev_name: str) -> bool:
        if condition & (GLib.IOCondition.ERR | GLib.IOCondition.HUP):
            # Device disconnected (e.g. wireless mouse entering power-save):
            # close cleanly WITHOUT waking displays.
            self._close_device(ev_name)
            return GLib.SOURCE_REMOVE

        try:
            data = os.read(fd, 4080)
        except BlockingIOError:
            return GLib.SOURCE_CONTINUE
        except OSError as exc:
            if exc.errno in (errno.ENODEV, errno.EIO, errno.EBADF):
                self._close_device(ev_name)
                return GLib.SOURCE_REMOVE
            return GLib.SOURCE_CONTINUE

        if not data:
            self._close_device(ev_name)
            return GLib.SOURCE_REMOVE

        entry = self.watched_devices.get(ev_name)
        dev_label = entry[2] if entry else ev_name
        now_us = GLib.get_monotonic_time()
        size = EVENT_STRUCT.size
        usable = (len(data) // size) * size

        for offset in range(0, usable, size):
            _sec, _usec, ev_type, code, value = EVENT_STRUCT.unpack_from(data, offset)
            if ev_type == EV_KEY and value == 1:
                if (1 <= code <= 248) or (0x110 <= code <= 0x117) or code == BTN_TOUCH:
                    self.last_evdev_activity_us = now_us
                    self.last_physical_input_us = now_us
                    if self.deep_sleep_locked and self.wake_armed:
                        self.wake_displays(f"physical key/button press on {dev_label}")
                        return GLib.SOURCE_CONTINUE
            elif ev_type == EV_REL and value != 0:
                if code in SCROLL_CODES:
                    self.last_evdev_activity_us = now_us
                    self.last_physical_input_us = now_us
                    if self.deep_sleep_locked and self.wake_armed:
                        self.wake_displays(f"physical scroll on {dev_label}")
                        return GLib.SOURCE_CONTINUE
                elif code in (REL_X, REL_Y):
                    self.last_evdev_activity_us = now_us
                    if (now_us - self.last_motion_us) > MOTION_WINDOW_US:
                        self.motion_accum = 0
                    self.last_motion_us = now_us
                    self.motion_accum += abs(value)
                    if self.motion_accum >= MOTION_WAKE_COUNTS:
                        self.last_physical_input_us = now_us
                        if self.deep_sleep_locked and self.wake_armed:
                            self.wake_displays(
                                f"physical mouse movement ({self.motion_accum} counts) on {dev_label}"
                            )
                            return GLib.SOURCE_CONTINUE

        return GLib.SOURCE_CONTINUE

    def enter_deep_sleep_lock(self, current_mode: int, immediate_arm: bool = False) -> None:
        self._clear_all_timers()
        self.sync_input_devices()
        self.drain_input_devices()

        self.deep_sleep_locked = True
        self.sleep_started_us = GLib.get_monotonic_time()
        self.last_media_active_us = 0
        self.last_media_check_us = 0
        self._last_inhibit_reason = ""
        self.motion_accum = 0
        self.last_motion_us = 0

        if current_mode != DEEP_SLEEP_MODE:
            self.set_power_save_mode(DEEP_SLEEP_MODE)

        if immediate_arm:
            self.wake_armed = True
            log(
                f"[display-sleep] Attached to active deep sleep (PowerSaveMode={DEEP_SLEEP_MODE}); "
                f"watching {len(self.watched_devices)} physical mouse/keyboard device(s)."
            )
            return

        self.wake_armed = False
        self.arm_timer_id = GLib.timeout_add(WAKE_ARM_DELAY_MS, self._arm_wake_cb)

    def _arm_wake_cb(self) -> bool:
        self.arm_timer_id = 0
        if not self.deep_sleep_locked:
            return GLib.SOURCE_REMOVE
        self.drain_input_devices()
        self.motion_accum = 0
        self.wake_armed = True
        mode = self.get_power_save_mode()
        if mode is not None and mode != DEEP_SLEEP_MODE:
            self.set_power_save_mode(DEEP_SLEEP_MODE)
        log(
            f"[display-sleep] Locked displays in deep sleep (PowerSaveMode={DEEP_SLEEP_MODE}); "
            f"physical mouse/keyboard wake armed ({len(self.watched_devices)} device(s))."
        )
        return GLib.SOURCE_REMOVE

    def wake_displays(self, reason: str) -> None:
        self.deep_sleep_locked = False
        self.wake_armed = False
        self.motion_accum = 0
        self._clear_all_timers()
        now_us = GLib.get_monotonic_time()
        self.last_physical_wake_us = now_us
        self.last_physical_input_us = now_us
        self.last_media_active_us = 0
        self._last_inhibit_reason = ""
        write_wake_stamp()

        log(f"[display-wake] Waking displays due to {reason}.")
        self.set_power_save_mode(0)
        self.deactivate_screensaver_async()
        self.wake_verify_timer_id = GLib.timeout_add(WAKE_VERIFY_DELAY_MS, self._verify_awake_cb)

    def _verify_awake_cb(self) -> bool:
        self.wake_verify_timer_id = 0
        if self.deep_sleep_locked:
            return GLib.SOURCE_REMOVE
        mode = self.get_power_save_mode()
        if mode is not None and mode != 0:
            self.reset_stale_display_sleep_ext()
            write_wake_stamp()
            self.set_power_save_mode(0)
        return GLib.SOURCE_REMOVE

    def _on_display_props_changed(self, _conn, _sender, _path, _iface, _sig, params) -> None:
        try:
            iface_name, changed, _invalid = params.unpack()
        except Exception:
            return
        if iface_name != DISPLAY_BUS or "PowerSaveMode" not in changed:
            return
        mode = unpack_variant_int(changed["PowerSaveMode"])
        if mode is None:
            return
        self.display_config_available = True

        if mode != 0:
            if not self.deep_sleep_locked:
                if (
                    self.last_physical_wake_us
                    and (GLib.get_monotonic_time() - self.last_physical_wake_us) <= WAKE_CONTEST_WINDOW_US
                ):
                    self.reset_stale_display_sleep_ext()
                    write_wake_stamp()
                    self.set_power_save_mode(0)
                    return
                self.enter_deep_sleep_lock(mode, immediate_arm=False)
            elif mode != DEEP_SLEEP_MODE:
                # Keep displays in deep hardware DPMS Off rather than shallow standby.
                self.set_power_save_mode(DEEP_SLEEP_MODE)
            return

        # PowerSaveMode became 0 while deep_sleep_locked is True:
        if not self.deep_sleep_locked:
            return

        self._clear_timer("recheck_timer_id")
        self.recheck_timer_id = GLib.timeout_add(
            SPURIOUS_WAKE_RECHECK_MS,
            self._check_spurious_wake_cb,
        )

    def _check_spurious_wake_cb(self) -> bool:
        self.recheck_timer_id = 0
        if not self.deep_sleep_locked:
            return GLib.SOURCE_REMOVE

        if has_recent_external_physical_wake(
            self.sleep_started_us,
            bool(self.watched_devices),
            self.last_evdev_activity_us,
        ):
            log("[display-wake] Physical wake confirmed via extension wake stamp; unlocking.")
            self.deep_sleep_locked = False
            self.wake_armed = False
            self.last_physical_input_us = GLib.get_monotonic_time()
            self.last_media_active_us = 0
            self._last_inhibit_reason = ""
            self._clear_all_timers()
            return GLib.SOURCE_REMOVE

        log(
            "[display-sleep] Blocked spurious non-physical wake "
            "(no physical mouse/keyboard input); re-asserting PowerSaveMode=3."
        )
        self.set_power_save_mode(DEEP_SLEEP_MODE)
        self._clear_timer("enforce_timer_id")
        self.enforce_timer_id = GLib.timeout_add(
            SLEEP_ENFORCE_VERIFY_MS,
            self._verify_still_asleep_cb,
        )
        return GLib.SOURCE_REMOVE

    def _verify_still_asleep_cb(self) -> bool:
        self.enforce_timer_id = 0
        if not self.deep_sleep_locked:
            return GLib.SOURCE_REMOVE
        if has_recent_external_physical_wake(
            self.sleep_started_us,
            bool(self.watched_devices),
            self.last_evdev_activity_us,
        ):
            self.deep_sleep_locked = False
            self.wake_armed = False
            self.last_physical_input_us = GLib.get_monotonic_time()
            self.last_media_active_us = 0
            self._last_inhibit_reason = ""
            return GLib.SOURCE_REMOVE
        mode = self.get_power_save_mode()
        if mode is not None and mode != DEEP_SLEEP_MODE:
            self.set_power_save_mode(DEEP_SLEEP_MODE)
        return GLib.SOURCE_REMOVE

    @staticmethod
    def _find_matching_proc_pids() -> dict[int, str]:
        """Match running processes by /proc/<pid>/comm and executable basename only.

        Avoids full-cmdline matching (like `pgrep -f`) so unrelated daemons that
        mention player names inside CLI flags cannot cause permanent false positives.
        """
        if INHIBIT_PROCS_RE is None:
            return {}
        my_pid = os.getpid()
        parent_pid = os.getppid()
        matched: dict[int, str] = {}
        try:
            entries = os.listdir(PROC_DIR)
        except OSError:
            return {}

        for entry in entries:
            if not entry.isdigit():
                continue
            pid = int(entry)
            if PROC_DIR == "/proc" and (pid == my_pid or pid == parent_pid):
                continue
            comm = read_sysfs(os.path.join(PROC_DIR, str(pid), "comm"))
            exe_base = ""
            try:
                exe_path = os.readlink(os.path.join(PROC_DIR, str(pid), "exe"))
                if exe_path.endswith(" (deleted)"):
                    exe_path = exe_path[: -len(" (deleted)")]
                exe_base = os.path.basename(exe_path)
            except OSError:
                pass
            if (comm and INHIBIT_PROCS_RE.search(comm)) or (
                exe_base and INHIBIT_PROCS_RE.search(exe_base)
            ):
                matched[pid] = exe_base or comm
        return matched

    @staticmethod
    def _pid_matches_set(pid: int, target_pids: set[int]) -> bool:
        """Check whether pid or any of its live ancestors belongs to target_pids."""
        cur = pid
        seen: set[int] = set()
        for _ in range(12):
            if cur <= 1 or cur in seen:
                return False
            if cur in target_pids:
                return True
            seen.add(cur)
            ppid = 0
            try:
                with open(os.path.join(PROC_DIR, str(cur), "status"), "r", encoding="utf-8") as f:
                    for line in f:
                        if line.startswith("PPid:"):
                            ppid = int(line.split(":", 1)[1].strip())
                            break
            except (OSError, ValueError):
                return False
            cur = ppid
        return False

    def _list_mpris_players(self) -> list[dict[str, str]]:
        if self.bus is None or self.bus.is_closed():
            return []
        try:
            res = self.bus.call_sync(
                DBUS_BUS,
                DBUS_PATH,
                DBUS_BUS,
                "ListNames",
                None,
                GLib.VariantType.new("(as)"),
                Gio.DBusCallFlags.NONE,
                1000,
                None,
            )
            names = res.unpack()[0]
        except Exception as exc:
            self._handle_bus_error(exc)
            return []

        players: list[dict[str, str]] = []
        for name in sorted(names):
            if not name.startswith("org.mpris.MediaPlayer2."):
                continue
            status = "Unknown"
            try:
                prop = self.bus.call_sync(
                    name,
                    "/org/mpris/MediaPlayer2",
                    PROPS_IFACE,
                    "Get",
                    GLib.Variant("(ss)", ("org.mpris.MediaPlayer2.Player", "PlaybackStatus")),
                    GLib.VariantType.new("(v)"),
                    Gio.DBusCallFlags.NONE,
                    500,
                    None,
                )
                raw = unpack_variant(prop)
                if isinstance(raw, tuple) and raw:
                    raw = unpack_variant(raw[0])
                if isinstance(raw, str):
                    status = raw
            except Exception:
                continue
            players.append({
                "bus_name": name,
                "player": name.removeprefix("org.mpris.MediaPlayer2."),
                "status": status,
            })
        return players

    def _get_mpris_playing(self) -> str:
        """Return the bus name of an active MPRIS player (PlaybackStatus == Playing), or ''."""
        for p in self._list_mpris_players():
            if p["status"] == "Playing":
                return f"MPRIS {p['player']}"
        return ""

    def _record_pipewire_health(self, healthy: bool, error: str = "") -> None:
        if healthy:
            if not self._pipewire_healthy:
                log("[pipewire] PipeWire daemon connection restored.")
            self._pipewire_healthy = True
            self._last_pipewire_error = ""
        else:
            if self._pipewire_healthy:
                log(f"[pipewire] PipeWire unavailable ({error}); falling back to pactl until reconnect.")
            self._pipewire_healthy = False
            self._last_pipewire_error = error

    def _get_active_audio_stream_for_procs(self, matched_pids: dict[int, str]) -> str:
        """Check PipeWire (with pactl fallback) for an active, uncorked, unmuted
        audio output stream owned by a process matching --inhibit-procs."""
        if INHIBIT_PROCS_RE is None:
            return ""
        pid_set = set(matched_pids.keys())

        pw_ok = False
        if shutil.which("pw-dump"):
            try:
                res = subprocess.run(
                    ["pw-dump"],
                    capture_output=True,
                    text=True,
                    timeout=2.5,
                    check=False,
                )
                if res.returncode == 0 and res.stdout.strip():
                    objs = json.loads(res.stdout)
                    if not isinstance(objs, list):
                        raise ValueError("pw-dump returned non-list JSON")
                    pw_ok = True
                    self._record_pipewire_health(True)
                    for obj in objs:
                        if not isinstance(obj, dict):
                            continue
                        if obj.get("type") != "PipeWire:Interface:Node":
                            continue
                        info = obj.get("info") or {}
                        if info.get("state") != "running":
                            continue
                        props = info.get("props") or {}
                        if props.get("media.class") != "Stream/Output/Audio":
                            continue
                        corked = props.get("pulse.corked")
                        if corked is True or str(corked).lower() == "true":
                            continue
                        muted = False
                        for p in (info.get("params") or {}).get("Props") or []:
                            if isinstance(p, dict) and (p.get("mute") is True or p.get("softMute") is True):
                                muted = True
                                break
                        if muted:
                            continue

                        stream_pid_raw = props.get("application.process.id")
                        stream_pid = 0
                        try:
                            if stream_pid_raw is not None:
                                stream_pid = int(stream_pid_raw)
                        except (TypeError, ValueError):
                            stream_pid = 0

                        app_name = str(props.get("application.name") or "")
                        app_bin = str(props.get("application.process.binary") or "")
                        node_name = str(props.get("node.name") or "")

                        if (
                            (stream_pid and pid_set and self._pid_matches_set(stream_pid, pid_set))
                            or (app_bin and INHIBIT_PROCS_RE.search(app_bin))
                            or (app_name and INHIBIT_PROCS_RE.search(app_name))
                            or (node_name and INHIBIT_PROCS_RE.search(node_name))
                        ):
                            label = app_name or app_bin or node_name or matched_pids.get(stream_pid, "media")
                            return f"PipeWire audio stream ({label})"
                    return ""
                err_msg = (res.stderr or "").strip() or ("empty output" if res.returncode == 0 else f"exit {res.returncode}")
                self._record_pipewire_health(False, err_msg)
            except Exception as exc:
                self._record_pipewire_health(False, str(exc))

        if not pw_ok and shutil.which("pactl"):
            try:
                res = subprocess.run(
                    ["pactl", "list", "sink-inputs"],
                    capture_output=True,
                    text=True,
                    timeout=2.5,
                    check=False,
                )
                if res.returncode == 0 and res.stdout:
                    blocks = re.split(r"(?m)^Sink Input #\d+\s*$", res.stdout)
                    for block in blocks[1:]:
                        if re.search(r"^\s*Corked:\s*yes\b", block, re.MULTILINE | re.IGNORECASE):
                            continue
                        if re.search(r"^\s*Mute:\s*yes\b", block, re.MULTILINE | re.IGNORECASE):
                            continue
                        pid_m = re.search(r'application\.process\.id\s*=\s*"(\d+)"', block)
                        stream_pid = int(pid_m.group(1)) if pid_m else 0
                        app_m = re.search(r'application\.name\s*=\s*"([^"]*)"', block)
                        bin_m = re.search(r'application\.process\.binary\s*=\s*"([^"]*)"', block)
                        app_name = app_m.group(1) if app_m else ""
                        app_bin = bin_m.group(1) if bin_m else ""
                        if (
                            (stream_pid and pid_set and self._pid_matches_set(stream_pid, pid_set))
                            or (app_bin and INHIBIT_PROCS_RE.search(app_bin))
                            or (app_name and INHIBIT_PROCS_RE.search(app_name))
                        ):
                            label = app_name or app_bin or matched_pids.get(stream_pid, "media")
                            return f"PulseAudio stream ({label})"
            except Exception:
                pass

        return ""

    def _get_media_inhibition(
        self,
        mpris_players: list[dict[str, str]] | None = None,
        matched_procs: dict[int, str] | None = None,
    ) -> tuple[bool, str]:
        if INHIBIT_MODE == "none":
            return False, ""

        if INHIBIT_MODE == "process":
            matched = self._find_matching_proc_pids() if matched_procs is None else matched_procs
            if matched:
                first_name = next(iter(matched.values()))
                return True, f"process ({first_name})"
            return False, ""

        # INHIBIT_MODE == "active":
        # 1. Check MPRIS PlaybackStatus == "Playing" (browsers, VLC, Spotify, etc.)
        if mpris_players is not None:
            mpris_reason = next(
                (f"MPRIS {p['player']}" for p in mpris_players if p["status"] == "Playing"),
                "",
            )
        else:
            mpris_reason = self._get_mpris_playing()
        if mpris_reason:
            return True, mpris_reason

        # 2. Check active PipeWire/PulseAudio output streams for --inhibit-procs players
        #    (covers players without MPRIS such as Plex Desktop, Flatpak players, and stock mpv).
        matched = self._find_matching_proc_pids() if matched_procs is None else matched_procs
        stream_reason = self._get_active_audio_stream_for_procs(matched)
        if stream_reason:
            return True, stream_reason

        return False, ""

    def collect_diagnostics(self) -> dict:
        dbus_connected = self.bus is not None and not self.bus.is_closed()
        power_mode = self.get_power_save_mode() if dbus_connected else None
        mutter_idle_ms = self.get_mutter_idle_ms() if dbus_connected else None
        devices = self.discover_physical_devices(check_readable=True)
        mpris_players = self._list_mpris_players() if dbus_connected else []
        matched_procs = self._find_matching_proc_pids()
        inhibited, inhibit_reason = self._get_media_inhibition(
            mpris_players=mpris_players,
            matched_procs=matched_procs,
        )

        idle_threshold_ms = int(IDLE_MINUTES * 60 * 1000)
        would_sleep = False
        decision_reason = "below_idle_threshold"
        if not dbus_connected:
            would_sleep = False
            decision_reason = "dbus_unavailable"
        elif power_mode is not None and power_mode != 0:
            would_sleep = False
            decision_reason = "already_asleep"
        elif IDLE_MINUTES <= 0:
            would_sleep = False
            decision_reason = "auto_idle_disabled"
        elif inhibited:
            would_sleep = False
            decision_reason = f"inhibited:{inhibit_reason}"
        elif mutter_idle_ms is not None and mutter_idle_ms >= idle_threshold_ms:
            would_sleep = True
            decision_reason = "idle_threshold_exceeded"
        elif mutter_idle_ms is None:
            decision_reason = "mutter_idle_unavailable"

        return {
            "version": VERSION,
            "mode": RUN_MODE,
            "dry_run": DRY_RUN,
            "config": {
                "idle_minutes": IDLE_MINUTES,
                "idle_threshold_ms": idle_threshold_ms,
                "inhibit_mode": INHIBIT_MODE,
                "inhibit_procs": INHIBIT_PROCS,
                "poll_active_sec": ACTIVE_POLL_SEC,
            },
            "dbus": {
                "connected": dbus_connected,
                "display_config_available": self.display_config_available,
                "reconnects": self.dbus_reconnects,
            },
            "display": {
                "power_save_mode": power_mode,
                "power_save_label": POWER_SAVE_LABELS.get(power_mode, "unknown") if power_mode is not None else "unavailable",
                "mutter_idle_ms": mutter_idle_ms,
            },
            "input": {
                "physical_device_count": len(devices),
                "devices": devices,
            },
            "media": {
                "inhibited": inhibited,
                "inhibit_reason": inhibit_reason,
                "mpris_players": mpris_players,
                "matched_procs": [{"pid": pid, "name": name} for pid, name in sorted(matched_procs.items())],
                "pipewire_healthy": self._pipewire_healthy,
                "pipewire_error": self._last_pipewire_error,
            },
            "stamps": {
                "physical_wake": read_sysfs(get_wake_stamp_path()) or None,
                "idle_sleep": read_sysfs(get_idle_sleep_stamp_path()) or None,
                "sleep_state": read_sysfs(get_sleep_state_path()) or None,
            },
            "decision": {
                "would_sleep": would_sleep,
                "reason": decision_reason,
            },
        }

    def run_diagnostics(self) -> int:
        diag = self.collect_diagnostics()
        if JSON_OUT:
            print(json.dumps(diag, indent=2), flush=True)
            return 0

        header = "DRY-RUN" if RUN_MODE == "dry-run" else "STATUS"
        print(f"gnome-wayland-idle-watcher v{diag['version']} ({header})", flush=True)
        print(
            f"  D-Bus: connected={diag['dbus']['connected']} "
            f"display_config={diag['dbus']['display_config_available']}",
            flush=True,
        )
        print(
            f"  Display: PowerSaveMode={diag['display']['power_save_mode']} "
            f"({diag['display']['power_save_label']}), "
            f"MutterIdleMs={diag['display']['mutter_idle_ms']}",
            flush=True,
        )
        print(
            f"  Input: {diag['input']['physical_device_count']} physical device(s)",
            flush=True,
        )
        for dev in diag["input"]["devices"]:
            print(f"    - {dev['event']}: {dev['name']} ({dev['path']})", flush=True)
        print(
            f"  Media: mode={diag['config']['inhibit_mode']} "
            f"inhibited={diag['media']['inhibited']} "
            f"reason={diag['media']['inhibit_reason'] or 'none'} "
            f"pipewire_healthy={diag['media']['pipewire_healthy']}",
            flush=True,
        )
        print(
            f"  Decision: would_sleep={diag['decision']['would_sleep']} "
            f"({diag['decision']['reason']})",
            flush=True,
        )
        if RUN_MODE == "dry-run":
            if diag["decision"]["would_sleep"]:
                print(
                    f"[dry-run] Would enter deep sleep (PowerSaveMode={DEEP_SLEEP_MODE}); "
                    "no D-Bus or runtime state modified.",
                    flush=True,
                )
            else:
                print(
                    f"[dry-run] Would keep displays awake ({diag['decision']['reason']}); "
                    "no D-Bus or runtime state modified.",
                    flush=True,
                )
        return 0

    def _periodic_tick(self) -> bool:
        if self.bus is None or self.bus.is_closed():
            self._schedule_dbus_reconnect()
            return GLib.SOURCE_CONTINUE

        mode = self.get_power_save_mode()
        if mode is None:
            return GLib.SOURCE_CONTINUE

        if self.deep_sleep_locked:
            if mode != DEEP_SLEEP_MODE and self.recheck_timer_id == 0:
                if has_recent_external_physical_wake(
                    self.sleep_started_us,
                    bool(self.watched_devices),
                    self.last_evdev_activity_us,
                ):
                    self.deep_sleep_locked = False
                    self.wake_armed = False
                    self.last_physical_input_us = GLib.get_monotonic_time()
                    self.last_media_active_us = 0
                    self._last_inhibit_reason = ""
                else:
                    self.set_power_save_mode(DEEP_SLEEP_MODE)
            return GLib.SOURCE_CONTINUE

        if mode != 0:
            if (
                self.last_physical_wake_us
                and (GLib.get_monotonic_time() - self.last_physical_wake_us) <= WAKE_CONTEST_WINDOW_US
            ):
                self.reset_stale_display_sleep_ext()
                write_wake_stamp()
                self.set_power_save_mode(0)
                return GLib.SOURCE_CONTINUE
            self.enter_deep_sleep_lock(mode, immediate_arm=False)
            return GLib.SOURCE_CONTINUE

        # Automatic idle blanking after --idle-minutes of physical inactivity
        if BLANK_US > 0 and self.watched_devices:
            now_us = GLib.get_monotonic_time()
            phys_idle_us = now_us - self.last_physical_input_us
            if phys_idle_us >= BLANK_US:
                checked_now = False
                if (now_us - self.last_media_check_us) >= MEDIA_CHECK_INTERVAL_US:
                    self.last_media_check_us = now_us
                    checked_now = True
                    inhibited, reason = self._get_media_inhibition()
                    if inhibited:
                        self.last_media_active_us = now_us
                        if reason != self._last_inhibit_reason:
                            log(f"[display-sleep] Idle sleep deferred by active media ({reason}).")
                            self._last_inhibit_reason = reason
                    elif self._last_inhibit_reason:
                        log(
                            "[display-sleep] Active media playback ended; "
                            f"resuming {IDLE_MINUTES:g}-minute idle countdown."
                        )
                        self._last_inhibit_reason = ""

                effective_idle_us = now_us - max(
                    self.last_physical_input_us,
                    self.last_media_active_us,
                )
                if effective_idle_us >= BLANK_US and not self._last_inhibit_reason:
                    if not checked_now:
                        self.last_media_check_us = now_us
                        inhibited, reason = self._get_media_inhibition()
                        if inhibited:
                            self.last_media_active_us = now_us
                            self._last_inhibit_reason = reason
                            log(f"[display-sleep] Idle sleep deferred by active media ({reason}).")
                            return GLib.SOURCE_CONTINUE
                    log(
                        f"[display-sleep] Physical idle timeout reached "
                        f"({effective_idle_us // 1_000_000}s); entering deep sleep (PowerSaveMode=3)."
                    )
                    write_idle_sleep_stamp()
                    self.enter_deep_sleep_lock(0, immediate_arm=False)
            else:
                self._last_inhibit_reason = ""

        return GLib.SOURCE_CONTINUE

    def run(self) -> int:
        if RUN_MODE in ("status", "dry-run"):
            return self.run_diagnostics()

        self.sync_input_devices()

        if os.path.isdir(DEV_INPUT_DIR):
            dev_dir = Gio.File.new_for_path(DEV_INPUT_DIR)
            try:
                self.dir_monitor = dev_dir.monitor_directory(Gio.FileMonitorFlags.NONE, None)
                self.dir_monitor.connect("changed", self._on_dev_dir_changed)
            except Exception as exc:
                log(f"[display-wake] Warning: failed to monitor {DEV_INPUT_DIR}: {exc}")

        if self._connect_bus(initial=True, subscribe=True):
            initial_mode = self.get_power_save_mode()
            if initial_mode is not None and initial_mode != 0:
                self.enter_deep_sleep_lock(initial_mode, immediate_arm=True)
            else:
                log(
                    f"[display-wake] Watching {len(self.watched_devices)} physical "
                    f"mouse/keyboard device(s) for deep sleep protection "
                    f"(idle={IDLE_MINUTES:g}m, inhibit={INHIBIT_MODE}, dry_run={DRY_RUN})."
                )
        else:
            log("[dbus] Session D-Bus not ready at startup; scheduling reconnect.")
            self._schedule_dbus_reconnect()

        self.poll_timer_id = GLib.timeout_add(int(ACTIVE_POLL_SEC * 1000), self._periodic_tick)
        unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGTERM, self._on_quit_signal)
        unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGINT, self._on_quit_signal)
        self.loop.run()
        return 0

    def _on_quit_signal(self) -> bool:
        self._clear_all_timers(include_lifecycle=True)
        self._unsubscribe_dbus_signals()
        if self.dir_monitor is not None:
            try:
                self.dir_monitor.cancel()
            except Exception:
                pass
            self.dir_monitor = None
        for ev_name in list(self.watched_devices.keys()):
            self._close_device(ev_name)
        self.loop.quit()
        return GLib.SOURCE_REMOVE


if __name__ == "__main__":
    sys.exit(DeepSleepGuardian().run())
PY
