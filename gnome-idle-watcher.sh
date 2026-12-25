#!/usr/bin/env bash
set -euo pipefail

IDLE_MINUTES="${IDLE_MINUTES:-5}"
INHIBIT_PROCS="${INHIBIT_PROCS:-plex|mpv|vlc}"
INHIBIT_MODE="${INHIBIT_MODE:-active}"
ACTIVE_POLL="${ACTIVE_POLL:-2}"
BLANK_POLL="${BLANK_POLL:-0.5}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --idle-minutes) IDLE_MINUTES="$2"; shift 2 ;;
        --inhibit-procs) INHIBIT_PROCS="$2"; shift 2 ;;
        --inhibit-mode) INHIBIT_MODE="$2"; shift 2 ;;
        --poll-active) ACTIVE_POLL="$2"; shift 2 ;;
        --poll-blanked) BLANK_POLL="$2"; shift 2 ;;
        -h|--help)
            cat <<EOF
Usage: $(basename "$0") [--idle-minutes 5] [--inhibit-procs "plex|mpv|vlc"] [--inhibit-mode active|process|none]

Event-driven GNOME Wayland deep DPMS sleep & physical-wake guardian.
- Puts monitors into deep hardware DPMS sleep (PowerSaveMode=3 / Off) after
  physical mouse/keyboard inactivity (default: 5 minutes).
- Media inhibition modes (--inhibit-mode):
  * active (default): Only defer idle sleep while media is actively playing —
    either via MPRIS (PlaybackStatus=Playing for browsers/players) or an active,
    uncorked, unmuted PipeWire/PulseAudio output stream owned by a process whose
    comm/executable matches --inhibit-procs (never full command-line args).
    Resumes a full --idle-minutes countdown once playback stops.
  * process: Defer idle sleep whenever a process whose comm/executable matches
    --inhibit-procs is running.
  * none: Always sleep displays on physical inactivity regardless of media apps.
- Upgrades external display sleep (such as Quick Settings "Sleep Displays")
  to deep sleep (PowerSaveMode=3) and locks monitors asleep against spurious
  non-physical wakes (wireless mouse sleep disconnects, DisplayPort HPD/ALSA
  jack events, virtual uinput/ydotool devices, UPower updates, and 1-5 count
  optical sensor jitter).
- Wakes displays immediately (<10ms) ONLY on genuine physical mouse or
  physical keyboard hardware input via /dev/input/event*.
EOF
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

export GIW_IDLE_MINUTES="$IDLE_MINUTES"
export GIW_INHIBIT_PROCS="$INHIBIT_PROCS"
export GIW_INHIBIT_MODE="$INHIBIT_MODE"
export GIW_ACTIVE_POLL="$ACTIVE_POLL"

exec /usr/bin/python3 - <<'PY'
import errno
import glob
import json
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

IDLE_MINUTES = float(os.environ.get("GIW_IDLE_MINUTES", "5"))
INHIBIT_PROCS = os.environ.get("GIW_INHIBIT_PROCS", "plex|mpv|vlc")
INHIBIT_MODE = os.environ.get("GIW_INHIBIT_MODE", "active").strip().lower()
if INHIBIT_MODE not in ("active", "process", "none"):
    sys.stderr.write(f"Unknown --inhibit-mode '{INHIBIT_MODE}'; expected active, process, or none.\n")
    sys.exit(1)
INHIBIT_PROCS_RE = re.compile(INHIBIT_PROCS, re.IGNORECASE) if INHIBIT_PROCS else None
ACTIVE_POLL_SEC = max(1.0, float(os.environ.get("GIW_ACTIVE_POLL", "2")))

BLANK_US = int(IDLE_MINUTES * 60 * 1_000_000)
MEDIA_CHECK_INTERVAL_US = 5_000_000
DEEP_SLEEP_MODE = 3

WAKE_ARM_DELAY_MS = 350
SPURIOUS_WAKE_RECHECK_MS = 120
SLEEP_ENFORCE_VERIFY_MS = 420
WAKE_VERIFY_DELAY_MS = 280
PHYSICAL_WAKE_GRACE_US = 2_500_000
WAKE_CONTEST_WINDOW_US = 600_000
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

DISPLAY_BUS = "org.gnome.Mutter.DisplayConfig"
DISPLAY_PATH = "/org/gnome/Mutter/DisplayConfig"
PROPS_IFACE = "org.freedesktop.DBus.Properties"


def log(msg: str) -> None:
    print(msg, flush=True)


def get_wake_stamp_path() -> str:
    runtime_dir = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    return os.path.join(runtime_dir, "yuup-display-physical-wake")


def get_idle_sleep_stamp_path() -> str:
    runtime_dir = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    return os.path.join(runtime_dir, "yuup-display-idle-sleep")


def write_idle_sleep_stamp() -> None:
    try:
        now_us = GLib.get_monotonic_time()
        path = get_idle_sleep_stamp_path()
        tmp = f"{path}.tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(f"{now_us} idle\n")
        os.replace(tmp, path)
    except OSError as exc:
        log(f"[display-sleep] Warning: failed to write idle sleep stamp: {exc}")


def write_wake_stamp() -> None:
    try:
        now_us = GLib.get_monotonic_time()
        path = get_wake_stamp_path()
        tmp = f"{path}.tmp"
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


def classify_physical_input(event_name: str) -> tuple[bool, str]:
    sys_class = f"/sys/class/input/{event_name}"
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

    bus_hex = read_sysfs(os.path.join(dev_dir, "id/bustype"))
    try:
        bus_id = int(bus_hex, 16)
    except ValueError:
        return False, ""

    if bus_id not in PHYSICAL_BUS_TYPES:
        return False, ""

    try:
        ev_mask = parse_bitmask(read_sysfs(os.path.join(dev_dir, "capabilities/ev")))
        rel_mask = parse_bitmask(read_sysfs(os.path.join(dev_dir, "capabilities/rel")))
        key_mask = parse_bitmask(read_sysfs(os.path.join(dev_dir, "capabilities/key")))
    except ValueError:
        return False, ""

    is_pointer = bool((ev_mask & (1 << EV_REL)) and ((rel_mask & 0x3) == 0x3))
    is_touchpad = bool((ev_mask & (1 << EV_KEY)) and (key_mask & (1 << BTN_TOUCH)))
    qwerty_bits = ((1 << 42) - 1) << 16  # KEY_Q .. KEY_SPACE/KEY_CAPSLOCK range
    is_keyboard = bool((ev_mask & (1 << EV_KEY)) and (key_mask & qwerty_bits))

    if not (is_pointer or is_touchpad or is_keyboard):
        return False, ""

    dev_path = f"/dev/input/{event_name}"
    if not os.access(dev_path, os.R_OK):
        return False, ""

    return True, name


class DeepSleepGuardian:
    def __init__(self) -> None:
        self.bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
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

        # event_name -> (fd, source_id, human_name)
        self.watched_devices: dict[str, tuple[int, int, str]] = {}
        self.dir_monitor = None

    def get_power_save_mode(self) -> int | None:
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
            return int(res.unpack()[0])
        except Exception:
            return None

    def set_power_save_mode(self, mode: int) -> bool:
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
            log(f"[display-sleep] Warning: failed to set PowerSaveMode={mode}: {exc}")
            return False

    def deactivate_screensaver_async(self) -> None:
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

    def _clear_all_timers(self) -> None:
        for attr in (
            "arm_timer_id",
            "recheck_timer_id",
            "enforce_timer_id",
            "wake_verify_timer_id",
        ):
            self._clear_timer(attr)

    def sync_input_devices(self) -> None:
        for sys_ev in sorted(glob.glob("/sys/class/input/event*")):
            ev_name = os.path.basename(sys_ev)
            if ev_name in self.watched_devices:
                continue
            ok, dev_label = classify_physical_input(ev_name)
            if not ok:
                continue
            dev_path = f"/dev/input/{ev_name}"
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
                GLib.timeout_add(150, self._deferred_sync_devices)

    def _deferred_sync_devices(self) -> bool:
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
        if mode != DEEP_SLEEP_MODE:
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
        iface_name, changed, _invalid = params.unpack()
        if iface_name != DISPLAY_BUS or "PowerSaveMode" not in changed:
            return
        mode = int(changed["PowerSaveMode"])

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
        if mode != DEEP_SLEEP_MODE:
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
            entries = os.listdir("/proc")
        except OSError:
            return {}

        for entry in entries:
            if not entry.isdigit():
                continue
            pid = int(entry)
            if pid == my_pid or pid == parent_pid:
                continue
            comm = read_sysfs(f"/proc/{pid}/comm")
            exe_base = ""
            try:
                exe_path = os.readlink(f"/proc/{pid}/exe")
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
                with open(f"/proc/{cur}/status", "r", encoding="utf-8") as f:
                    for line in f:
                        if line.startswith("PPid:"):
                            ppid = int(line.split(":", 1)[1].strip())
                            break
            except (OSError, ValueError):
                return False
            cur = ppid
        return False

    def _get_mpris_playing(self) -> str:
        """Return the bus name of an active MPRIS player (PlaybackStatus == Playing), or ''."""
        try:
            res = self.bus.call_sync(
                "org.freedesktop.DBus",
                "/org/freedesktop/DBus",
                "org.freedesktop.DBus",
                "ListNames",
                None,
                GLib.VariantType.new("(as)"),
                Gio.DBusCallFlags.NONE,
                1000,
                None,
            )
            names = res.unpack()[0]
        except Exception:
            return ""

        for name in names:
            if not name.startswith("org.mpris.MediaPlayer2."):
                continue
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
                status = prop.unpack()[0]
                if isinstance(status, str) and status == "Playing":
                    return f"MPRIS {name.removeprefix('org.mpris.MediaPlayer2.')}"
            except Exception:
                continue
        return ""

    def _get_active_audio_stream_for_procs(self, matched_pids: dict[int, str]) -> str:
        """Check PipeWire (with pactl fallback) for an active, uncorked, unmuted
        audio output stream owned by a process matching --inhibit-procs."""
        if not matched_pids or INHIBIT_PROCS_RE is None:
            return ""
        pid_set = set(matched_pids.keys())

        if shutil.which("pw-dump"):
            try:
                res = subprocess.run(
                    ["pw-dump"],
                    capture_output=True,
                    text=True,
                    timeout=2.5,
                    check=False,
                )
                if res.returncode == 0 and res.stdout:
                    objs = json.loads(res.stdout)
                    for obj in objs:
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
                            (stream_pid and self._pid_matches_set(stream_pid, pid_set))
                            or (app_bin and INHIBIT_PROCS_RE.search(app_bin))
                            or (app_name and INHIBIT_PROCS_RE.search(app_name))
                            or (node_name and INHIBIT_PROCS_RE.search(node_name))
                        ):
                            label = app_name or app_bin or node_name or matched_pids.get(stream_pid, "media")
                            return f"PipeWire audio stream ({label})"
                    return ""
            except Exception:
                pass

        if shutil.which("pactl"):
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
                            (stream_pid and self._pid_matches_set(stream_pid, pid_set))
                            or (app_bin and INHIBIT_PROCS_RE.search(app_bin))
                            or (app_name and INHIBIT_PROCS_RE.search(app_name))
                        ):
                            label = app_name or app_bin or matched_pids.get(stream_pid, "media")
                            return f"PulseAudio stream ({label})"
            except Exception:
                pass

        return ""

    def _get_media_inhibition(self) -> tuple[bool, str]:
        if INHIBIT_MODE == "none":
            return False, ""

        if INHIBIT_MODE == "process":
            matched = self._find_matching_proc_pids()
            if matched:
                first_name = next(iter(matched.values()))
                return True, f"process ({first_name})"
            return False, ""

        # INHIBIT_MODE == "active":
        # 1. Check MPRIS PlaybackStatus == "Playing" (browsers, VLC, Spotify, etc.)
        mpris_reason = self._get_mpris_playing()
        if mpris_reason:
            return True, mpris_reason

        # 2. Check active PipeWire/PulseAudio output streams for --inhibit-procs players
        #    (covers players without MPRIS such as Plex Desktop and stock mpv).
        matched = self._find_matching_proc_pids()
        if matched:
            stream_reason = self._get_active_audio_stream_for_procs(matched)
            if stream_reason:
                return True, stream_reason

        return False, ""

    def _periodic_tick(self) -> bool:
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

    def run(self) -> None:
        self.sync_input_devices()

        dev_dir = Gio.File.new_for_path("/dev/input")
        self.dir_monitor = dev_dir.monitor_directory(Gio.FileMonitorFlags.NONE, None)
        self.dir_monitor.connect("changed", self._on_dev_dir_changed)

        self.bus.signal_subscribe(
            DISPLAY_BUS,
            PROPS_IFACE,
            "PropertiesChanged",
            DISPLAY_PATH,
            DISPLAY_BUS,
            Gio.DBusSignalFlags.NONE,
            self._on_display_props_changed,
        )

        initial_mode = self.get_power_save_mode()
        if initial_mode is not None and initial_mode != 0:
            self.enter_deep_sleep_lock(initial_mode, immediate_arm=True)
        else:
            log(
                f"[display-wake] Watching {len(self.watched_devices)} physical "
                f"mouse/keyboard device(s) for deep sleep protection "
                f"(idle={IDLE_MINUTES:g}m, inhibit={INHIBIT_MODE})."
            )

        GLib.timeout_add(int(ACTIVE_POLL_SEC * 1000), self._periodic_tick)
        unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGTERM, self._on_quit_signal)
        unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGINT, self._on_quit_signal)
        self.loop.run()

    def _on_quit_signal(self) -> bool:
        self._clear_all_timers()
        for ev_name in list(self.watched_devices.keys()):
            self._close_device(ev_name)
        self.loop.quit()
        return GLib.SOURCE_REMOVE


if __name__ == "__main__":
    DeepSleepGuardian().run()
PY
