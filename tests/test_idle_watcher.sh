#!/usr/bin/env bash
set -euo pipefail

# Isolated integration & contract test suite for gnome-wayland-idle-watcher.
# Runs strictly in /tmp with a private dbus-daemon and mocked Mutter, MPRIS,
# PipeWire, PulseAudio, sysfs, and /proc fixtures. Never touches live desktop
# services, user session D-Bus, or /dev/input.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WATCHER="${REPO_ROOT}/gnome-idle-watcher.sh"

TMP_DIR="$(mktemp -d /tmp/giw-test-XXXXXX)"
PIDS=()

cleanup() {
    for pid in "${PIDS[@]:-}"; do
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
    done
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

PASS=0
FAIL=0

pass() {
    PASS=$((PASS + 1))
    echo "  [PASS] $1"
}

fail() {
    FAIL=$((FAIL + 1))
    echo "  [FAIL] $1" >&2
}

assert_eq() {
    local actual="$1"
    local expected="$2"
    local label="$3"
    if [[ "$actual" == "$expected" ]]; then
        return 0
    fi
    echo "    expected: $expected" >&2
    echo "    actual:   $actual" >&2
    fail "$label"
    return 1
}

# 1. Bash syntax & CLI argument validation tests
if bash -n "$WATCHER"; then
    pass "bash -n syntax check passes"
else
    fail "bash -n syntax check failed"
fi

if "$WATCHER" --help | grep -q -- "--status" && "$WATCHER" --help | grep -q -- "--dry-run"; then
    pass "--help documents --status and --dry-run"
else
    fail "--help missing --status or --dry-run"
fi

if [[ "$("$WATCHER" --version)" == "gnome-wayland-idle-watcher 1.5.0" ]]; then
    pass "--version reports 1.5.0"
else
    fail "--version mismatch"
fi

set +e
"$WATCHER" --unknown-flag >/dev/null 2>&1; rc_unk=$?
"$WATCHER" --idle-minutes >/dev/null 2>&1; rc_missing=$?
"$WATCHER" --inhibit-mode bogus >/dev/null 2>&1; rc_mode=$?
"$WATCHER" --idle-minutes -3 >/dev/null 2>&1; rc_neg=$?
"$WATCHER" --idle-minutes nan --status >/dev/null 2>&1; rc_nan=$?
"$WATCHER" --idle-minutes inf --status >/dev/null 2>&1; rc_inf=$?
"$WATCHER" --poll-active nan --status >/dev/null 2>&1; rc_pnan=$?
"$WATCHER" --poll-active inf --status >/dev/null 2>&1; rc_pinf=$?
set -e
if [[ "$rc_unk" -eq 2 && "$rc_missing" -eq 2 && "$rc_mode" -eq 2 && "$rc_neg" -eq 2 && \
      "$rc_nan" -eq 2 && "$rc_inf" -eq 2 && "$rc_pnan" -eq 2 && "$rc_pinf" -eq 2 ]]; then
    pass "invalid CLI flags/values (incl. nan/inf) exit 2 cleanly"
else
    fail "CLI validation returned unexpected exit codes: unk=$rc_unk missing=$rc_missing mode=$rc_mode neg=$rc_neg nan=$rc_nan inf=$rc_inf pnan=$rc_pnan pinf=$rc_pinf"
fi

# 2. Create isolated private D-Bus session in /tmp
DBUS_CONF="${TMP_DIR}/session.conf"
DBUS_SOCK="${TMP_DIR}/bus.sock"
cat > "$DBUS_CONF" <<EOF
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:path=${DBUS_SOCK}</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
EOF

DBUS_PID_FILE="${TMP_DIR}/dbus.pid"
dbus-daemon --config-file="$DBUS_CONF" --fork --print-pid > "$DBUS_PID_FILE"
DBUS_PID="$(cat "$DBUS_PID_FILE")"
PIDS+=("$DBUS_PID")
export DBUS_SESSION_BUS_ADDRESS="unix:path=${DBUS_SOCK}"
export XDG_RUNTIME_DIR="${TMP_DIR}/runtime"
mkdir -p "$XDG_RUNTIME_DIR"

# 3. Create mocked /sys/class/input, /dev/input, /proc, and mock pw-dump/pactl
MOCK_SYS="${TMP_DIR}/sys_input"
MOCK_DEV="${TMP_DIR}/dev_input"
MOCK_PROC="${TMP_DIR}/proc"
MOCK_BIN="${TMP_DIR}/bin"
mkdir -p "$MOCK_SYS" "$MOCK_DEV" "$MOCK_PROC" "$MOCK_BIN"

# Physical USB keyboard (event0)
KBD_REAL="${TMP_DIR}/sys_real/devices/pci0/usb1/input/event0"
mkdir -p "${KBD_REAL}/device/id" "${KBD_REAL}/device/capabilities"
echo "Keychron K2 Keyboard" > "${KBD_REAL}/device/name"
echo "usb-0000:00:14.0-1/input0" > "${KBD_REAL}/device/phys"
echo "0003" > "${KBD_REAL}/device/id/bustype"
echo "120013" > "${KBD_REAL}/device/capabilities/ev"
echo "0" > "${KBD_REAL}/device/capabilities/rel"
echo "1000000000007 ff9f207ac14057ff" > "${KBD_REAL}/device/capabilities/key"
ln -s "$KBD_REAL" "${MOCK_SYS}/event0"
mkfifo "${MOCK_DEV}/event0"

# Physical USB mouse (event1)
MOUSE_REAL="${TMP_DIR}/sys_real/devices/pci0/usb1/input/event1"
mkdir -p "${MOUSE_REAL}/device/id" "${MOUSE_REAL}/device/capabilities"
echo "Logitech G Pro Mouse" > "${MOUSE_REAL}/device/name"
echo "usb-0000:00:14.0-2/input0" > "${MOUSE_REAL}/device/phys"
echo "0003" > "${MOUSE_REAL}/device/id/bustype"
echo "17" > "${MOUSE_REAL}/device/capabilities/ev"
echo "103" > "${MOUSE_REAL}/device/capabilities/rel"
echo "70000 0 0 0 0" > "${MOUSE_REAL}/device/capabilities/key"
ln -s "$MOUSE_REAL" "${MOCK_SYS}/event1"
mkfifo "${MOCK_DEV}/event1"

# Ignored virtual device (event2)
VIRT_REAL="${TMP_DIR}/sys_real/devices/virtual/input/event2"
mkdir -p "${VIRT_REAL}/device/id" "${VIRT_REAL}/device/capabilities"
echo "Virtual Mouse" > "${VIRT_REAL}/device/name"
echo "virtual-0" > "${VIRT_REAL}/device/phys"
echo "0003" > "${VIRT_REAL}/device/id/bustype"
echo "17" > "${VIRT_REAL}/device/capabilities/ev"
echo "3" > "${VIRT_REAL}/device/capabilities/rel"
echo "0" > "${VIRT_REAL}/device/capabilities/key"
ln -s "$VIRT_REAL" "${MOCK_SYS}/event2"
touch "${MOCK_DEV}/event2"

# Ignored Power Button (event3)
PWR_REAL="${TMP_DIR}/sys_real/devices/LNXSYSTM/input/event3"
mkdir -p "${PWR_REAL}/device/id" "${PWR_REAL}/device/capabilities"
echo "Power Button" > "${PWR_REAL}/device/name"
echo "LNXPWRBN/button/input0" > "${PWR_REAL}/device/phys"
echo "0003" > "${PWR_REAL}/device/id/bustype"
echo "3" > "${PWR_REAL}/device/capabilities/ev"
echo "0" > "${PWR_REAL}/device/capabilities/rel"
echo "100000000000000" > "${PWR_REAL}/device/capabilities/key"
ln -s "$PWR_REAL" "${MOCK_SYS}/event3"
touch "${MOCK_DEV}/event3"

# Mock /proc with unrelated process and optional player process
mkdir -p "${MOCK_PROC}/1001"
echo "bash" > "${MOCK_PROC}/1001/comm"
printf "PPid:\t1\n" > "${MOCK_PROC}/1001/status"

export GIW_SYS_INPUT_DIR="$MOCK_SYS"
export GIW_DEV_INPUT_DIR="$MOCK_DEV"
export GIW_PROC_DIR="$MOCK_PROC"

# Mock pw-dump & pactl driven by state files in TMP_DIR
PW_MODE_FILE="${TMP_DIR}/pw_mode"
PACTL_MODE_FILE="${TMP_DIR}/pactl_mode"
echo "empty" > "$PW_MODE_FILE"
echo "empty" > "$PACTL_MODE_FILE"

cat > "${MOCK_BIN}/pw-dump" <<EOF
#!/usr/bin/env bash
mode="\$(cat "${PW_MODE_FILE}" 2>/dev/null || echo empty)"
case "\$mode" in
  empty)
    echo '[]'
    ;;
  playing_mpv)
    cat <<'JSON'
[
  {
    "id": 42,
    "type": "PipeWire:Interface:Node",
    "info": {
      "state": "running",
      "props": {
        "media.class": "Stream/Output/Audio",
        "application.name": "mpv",
        "application.process.binary": "mpv",
        "application.process.id": "2002",
        "pulse.corked": false
      },
      "params": {"Props": [{"mute": false}]}
    }
  }
]
JSON
    ;;
  corked_and_muted)
    cat <<'JSON'
[
  {
    "id": 43,
    "type": "PipeWire:Interface:Node",
    "info": {
      "state": "running",
      "props": {
        "media.class": "Stream/Output/Audio",
        "application.name": "mpv",
        "pulse.corked": true
      },
      "params": {"Props": [{"mute": false}]}
    }
  },
  {
    "id": 44,
    "type": "PipeWire:Interface:Node",
    "info": {
      "state": "running",
      "props": {
        "media.class": "Stream/Output/Audio",
        "application.name": "vlc",
        "pulse.corked": false
      },
      "params": {"Props": [{"mute": true}]}
    }
  }
]
JSON
    ;;
  fail)
    echo "pw-dump: pipewire daemon disconnected" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${MOCK_BIN}/pw-dump"

cat > "${MOCK_BIN}/pactl" <<EOF
#!/usr/bin/env bash
mode="\$(cat "${PACTL_MODE_FILE}" 2>/dev/null || echo empty)"
case "\$mode" in
  empty)
    exit 0
    ;;
  playing_vlc)
    cat <<'TXT'
Sink Input #77
	State: RUNNING
	Corked: no
	Mute: no
	Properties:
		application.name = "VLC media player"
		application.process.binary = "vlc"
		application.process.id = "3003"
TXT
    ;;
esac
EOF
chmod +x "${MOCK_BIN}/pactl"

export PATH="${MOCK_BIN}:${PATH}"

# 4. Write mock D-Bus services (DisplayConfig, IdleMonitor, MPRIS)
MOCK_DBUS_PY="${TMP_DIR}/mock_dbus_services.py"
cat > "$MOCK_DBUS_PY" <<'PY'
import json
import os
import signal
import sys
import gi

gi.require_version("Gio", "2.0")
gi.require_version("GLib", "2.0")
from gi.repository import Gio, GLib

ROLE = sys.argv[1]  # display | idle | mpris
STATE_FILE = sys.argv[2]

DISPLAY_XML = """
<node>
  <interface name="org.freedesktop.DBus.Properties">
    <method name="Get">
      <arg type="s" name="iface" direction="in"/>
      <arg type="s" name="prop" direction="in"/>
      <arg type="v" name="value" direction="out"/>
    </method>
    <method name="Set">
      <arg type="s" name="iface" direction="in"/>
      <arg type="s" name="prop" direction="in"/>
      <arg type="v" name="value" direction="in"/>
    </method>
    <signal name="PropertiesChanged">
      <arg type="s" name="iface"/>
      <arg type="a{sv}" name="changed"/>
      <arg type="as" name="invalidated"/>
    </signal>
  </interface>
</node>
"""

IDLE_XML = """
<node>
  <interface name="org.gnome.Mutter.IdleMonitor">
    <method name="GetIdletime">
      <arg type="t" name="idletime" direction="out"/>
    </method>
  </interface>
</node>
"""

MPRIS_XML = """
<node>
  <interface name="org.freedesktop.DBus.Properties">
    <method name="Get">
      <arg type="s" name="iface" direction="in"/>
      <arg type="s" name="prop" direction="in"/>
      <arg type="v" name="value" direction="out"/>
    </method>
  </interface>
</node>
"""


def load_state():
    with open(STATE_FILE, "r", encoding="utf-8") as f:
        return json.load(f)


def save_state(data):
    tmp = STATE_FILE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f)
    os.replace(tmp, STATE_FILE)


loop = GLib.MainLoop()


def on_method_call(conn, _sender, _obj_path, _iface, method, params, inv):
    st = load_state()
    if ROLE == "display":
        if method == "Get":
            inv.return_value(GLib.Variant("(v)", (GLib.Variant("i", int(st["power_save_mode"])),)))
            return
        if method == "Set":
            _i, _p, val = params.unpack()
            mode = int(val)
            st["power_save_mode"] = mode
            st["set_calls"] = st.get("set_calls", 0) + 1
            save_state(st)
            inv.return_value(None)
            conn.emit_signal(
                None,
                "/org/gnome/Mutter/DisplayConfig",
                "org.freedesktop.DBus.Properties",
                "PropertiesChanged",
                GLib.Variant(
                    "(sa{sv}as)",
                    (
                        "org.gnome.Mutter.DisplayConfig",
                        {"PowerSaveMode": GLib.Variant("i", mode)},
                        [],
                    ),
                ),
            )
            return
    elif ROLE == "idle":
        if method == "GetIdletime":
            inv.return_value(GLib.Variant("(t)", (int(st["idle_ms"]),)))
            return
    elif ROLE == "mpris":
        if method == "Get":
            inv.return_value(GLib.Variant("(v)", (GLib.Variant("s", str(st["mpris_status"])),)))
            return


def on_bus_acquired(conn, _name):
    if ROLE == "display":
        node = Gio.DBusNodeInfo.new_for_xml(DISPLAY_XML)
        conn.register_object("/org/gnome/Mutter/DisplayConfig", node.interfaces[0], on_method_call, None, None)
    elif ROLE == "idle":
        node = Gio.DBusNodeInfo.new_for_xml(IDLE_XML)
        conn.register_object("/org/gnome/Mutter/IdleMonitor/Core", node.interfaces[0], on_method_call, None, None)
    elif ROLE == "mpris":
        node = Gio.DBusNodeInfo.new_for_xml(MPRIS_XML)
        conn.register_object("/org/mpris/MediaPlayer2", node.interfaces[0], on_method_call, None, None)


def on_name_acquired(_conn, _name):
    ready_path = os.environ.get("READY_FILE")
    if ready_path:
        with open(ready_path, "w", encoding="utf-8") as f:
            f.write("ready\n")


BUS_NAMES = {
    "display": "org.gnome.Mutter.DisplayConfig",
    "idle": "org.gnome.Mutter.IdleMonitor",
    "mpris": "org.mpris.MediaPlayer2.mockvlc",
}

Gio.bus_own_name(
    Gio.BusType.SESSION,
    BUS_NAMES[ROLE],
    Gio.BusNameOwnerFlags.NONE,
    on_bus_acquired,
    on_name_acquired,
    None,
)

signal.signal(signal.SIGTERM, lambda *_: loop.quit())
signal.signal(signal.SIGINT, lambda *_: loop.quit())
loop.run()
PY

STATE_JSON="${TMP_DIR}/dbus_state.json"
echo '{"power_save_mode": 0, "set_calls": 0, "idle_ms": 420000, "mpris_status": "Paused"}' > "$STATE_JSON"

LAST_SVC_PID=""
start_service() {
    local role="$1"
    local ready="${TMP_DIR}/ready_${role}"
    rm -f "$ready"
    READY_FILE="$ready" python3 "$MOCK_DBUS_PY" "$role" "$STATE_JSON" >/dev/null 2>&1 &
    local pid=$!
    PIDS+=("$pid")
    for _ in $(seq 1 60); do
        [[ -f "$ready" ]] && break
        sleep 0.05
    done
    [[ -f "$ready" ]] || { fail "mock D-Bus service ${role} failed to start"; exit 1; }
    LAST_SVC_PID="$pid"
}

start_service display; DISPLAY_PID="$LAST_SVC_PID"
start_service idle; IDLE_PID="$LAST_SVC_PID"
start_service mpris; MPRIS_PID="$LAST_SVC_PID"

# Keep FIFOs open R/W so nonblocking O_RDONLY open in watcher never hits immediate EOF
exec 3<>"${MOCK_DEV}/event0"
exec 4<>"${MOCK_DEV}/event1"

# 5. Test --status --json with mocked DisplayConfig + IdleMonitor + evdev + MPRIS + PipeWire
STATUS_OUT="$("$WATCHER" --status --json)"
python3 - "$STATUS_OUT" <<'PY' && pass "--status --json reports DisplayConfig, IdleMonitor, physical devices, and media" || fail "--status --json assertions failed"
import json, sys
d = json.loads(sys.argv[1])
assert d["version"] == "1.5.0", d
assert d["dbus"]["connected"] is True, d
assert d["dbus"]["display_config_available"] is True, d
assert d["display"]["power_save_mode"] == 0, d
assert d["display"]["power_save_label"] == "on", d
assert d["display"]["mutter_idle_ms"] == 420000, d
assert d["input"]["physical_device_count"] == 2, d["input"]
ev_names = [x["event"] for x in d["input"]["devices"]]
assert ev_names == ["event0", "event1"], ev_names
assert d["media"]["inhibited"] is False, d["media"]
assert len(d["media"]["mpris_players"]) == 1 and d["media"]["mpris_players"][0]["status"] == "Paused", d["media"]
assert d["decision"]["would_sleep"] is True, d["decision"]
PY

# 6. Test --dry-run --json (no media playing -> would_sleep=True, ZERO PowerSaveMode Set calls or stamps!)
DRY_OUT="$("$WATCHER" --dry-run --json)"
python3 - "$DRY_OUT" "$STATE_JSON" "$XDG_RUNTIME_DIR" <<'PY' && pass "--dry-run --json computes would_sleep=true with zero mutations" || fail "--dry-run no-mutation check failed"
import json, os, sys
d = json.loads(sys.argv[1])
st = json.load(open(sys.argv[2]))
assert d["dry_run"] is True
assert d["decision"]["would_sleep"] is True
assert st["set_calls"] == 0, f"dry-run mutated D-Bus: {st}"
assert st["power_save_mode"] == 0
assert os.listdir(sys.argv[3]) == [], f"dry-run wrote runtime files: {os.listdir(sys.argv[3])}"
PY

# 7. Test MPRIS Playing inhibition
echo '{"power_save_mode": 0, "set_calls": 0, "idle_ms": 420000, "mpris_status": "Playing"}' > "$STATE_JSON"
MPRIS_OUT="$("$WATCHER" --dry-run --json)"
python3 - "$MPRIS_OUT" <<'PY' && pass "MPRIS Playing defers idle sleep in active mode" || fail "MPRIS Playing inhibition failed"
import json, sys
d = json.loads(sys.argv[1])
assert d["media"]["inhibited"] is True, d["media"]
assert "MPRIS mockvlc" in d["media"]["inhibit_reason"], d["media"]
assert d["decision"]["would_sleep"] is False, d["decision"]
PY

# 8. Test --inhibit-mode none overrides MPRIS Playing
NONE_OUT="$("$WATCHER" --dry-run --json --inhibit-mode none)"
python3 - "$NONE_OUT" <<'PY' && pass "--inhibit-mode none ignores MPRIS playback" || fail "--inhibit-mode none failed"
import json, sys
d = json.loads(sys.argv[1])
assert d["media"]["inhibited"] is False, d["media"]
assert d["decision"]["would_sleep"] is True, d["decision"]
PY

# 9. Test PipeWire active stream inhibition (MPRIS paused, PipeWire mpv running/uncorked/unmuted)
echo '{"power_save_mode": 0, "set_calls": 0, "idle_ms": 420000, "mpris_status": "Paused"}' > "$STATE_JSON"
echo "playing_mpv" > "$PW_MODE_FILE"
PW_OUT="$("$WATCHER" --dry-run --json)"
python3 - "$PW_OUT" <<'PY' && pass "PipeWire running uncorked unmuted mpv stream inhibits idle sleep" || fail "PipeWire active stream inhibition failed"
import json, sys
d = json.loads(sys.argv[1])
assert d["media"]["inhibited"] is True, d["media"]
assert "PipeWire audio stream (mpv)" in d["media"]["inhibit_reason"], d["media"]
assert d["media"]["pipewire_healthy"] is True, d["media"]
assert d["decision"]["would_sleep"] is False, d["decision"]
PY

# 10. Test corked & muted PipeWire streams do NOT inhibit
echo "corked_and_muted" > "$PW_MODE_FILE"
CORKED_OUT="$("$WATCHER" --dry-run --json)"
python3 - "$CORKED_OUT" <<'PY' && pass "Corked and muted PipeWire streams do NOT inhibit sleep" || fail "Corked/muted rejection failed"
import json, sys
d = json.loads(sys.argv[1])
assert d["media"]["inhibited"] is False, d["media"]
assert d["decision"]["would_sleep"] is True, d["decision"]
PY

# 11. Test PipeWire failure/restart fallback to pactl
echo "fail" > "$PW_MODE_FILE"
echo "playing_vlc" > "$PACTL_MODE_FILE"
FALLBACK_OUT="$("$WATCHER" --dry-run --json)"
python3 - "$FALLBACK_OUT" <<'PY' && pass "PipeWire failure falls back cleanly to pactl sink-inputs" || fail "PipeWire->pactl fallback failed"
import json, sys
d = json.loads(sys.argv[1])
assert d["media"]["pipewire_healthy"] is False, d["media"]
assert d["media"]["inhibited"] is True, d["media"]
assert "PulseAudio stream" in d["media"]["inhibit_reason"], d["media"]
assert d["decision"]["would_sleep"] is False, d["decision"]
PY
echo "empty" > "$PW_MODE_FILE"
echo "empty" > "$PACTL_MODE_FILE"

# 12. Test --inhibit-mode process using mocked /proc/<pid>/comm
mkdir -p "${MOCK_PROC}/99901"
echo "plex" > "${MOCK_PROC}/99901/comm"
printf "PPid:\t1\n" > "${MOCK_PROC}/99901/status"
PROC_OUT="$("$WATCHER" --dry-run --json --inhibit-mode process)"
python3 - "$PROC_OUT" <<'PY' && pass "--inhibit-mode process matches mocked /proc/<pid>/comm" || fail "--inhibit-mode process failed"
import json, sys
d = json.loads(sys.argv[1])
assert d["media"]["inhibited"] is True, d["media"]
assert "process (plex)" in d["media"]["inhibit_reason"], d["media"]
assert d["decision"]["would_sleep"] is False, d["decision"]
PY
rm -rf "${MOCK_PROC}/99901"

# 13. Test degraded --status --json when D-Bus is unreachable
DEGRADED_OUT="$(DBUS_SESSION_BUS_ADDRESS="unix:path=${TMP_DIR}/nonexistent.sock" "$WATCHER" --status --json)"
python3 - "$DEGRADED_OUT" <<'PY' && pass "--status --json handles unreachable D-Bus gracefully (decision.reason=dbus_unavailable)" || fail "degraded --status failed"
import json, sys
d = json.loads(sys.argv[1])
assert d["dbus"]["connected"] is False, d
assert d["display"]["power_save_mode"] is None, d
assert d["display"]["power_save_label"] == "unavailable", d
assert d["decision"]["reason"] == "dbus_unavailable", d["decision"]
PY

# 14. Test --watch --dry-run flag-order commutativity (runs daemon loop in dry-run mode without mutating state)
echo '{"power_save_mode": 0, "set_calls": 0, "idle_ms": 420000, "mpris_status": "Paused"}' > "$STATE_JSON"
WD_LOG="${TMP_DIR}/watch_dry.log"
"$WATCHER" --watch --dry-run --idle-minutes 5 --poll-active 0.3 > "$WD_LOG" 2>&1 &
WD_PID=$!
PIDS+=("$WD_PID")
wd_ok=0
for _ in $(seq 1 40); do
    if grep -q "dry_run=True" "$WD_LOG"; then
        wd_ok=1
        break
    fi
    sleep 0.05
done
kill -TERM "$WD_PID" 2>/dev/null || true
wait "$WD_PID" 2>/dev/null || true
if [[ "$wd_ok" -eq 1 ]] && python3 -c "import json; st=json.load(open('${STATE_JSON}')); exit(0 if st['set_calls']==0 else 1)"; then
    pass "--watch --dry-run is commutative (enters dry-run watch without mutations)"
else
    cat "$WD_LOG" >&2
    fail "--watch --dry-run commutativity check failed"
fi

# 15. Test live D-Bus NameOwnerChanged reconnect after GNOME Shell DisplayConfig restart (including shallow standby upgrade while already locked)
DAEMON_LOG="${TMP_DIR}/daemon.log"
"$WATCHER" --idle-minutes 5 --poll-active 0.3 > "$DAEMON_LOG" 2>&1 &
WATCHER_PID=$!
PIDS+=("$WATCHER_PID")

# Wait for watcher startup log
for _ in $(seq 1 40); do
    grep -q "Watching 2 physical" "$DAEMON_LOG" && break
    sleep 0.05
done

# Simulate GNOME Shell DisplayConfig crash/vanish
kill "$DISPLAY_PID" 2>/dev/null || true
wait "$DISPLAY_PID" 2>/dev/null || true

for _ in $(seq 1 40); do
    grep -q "org.gnome.Mutter.DisplayConfig vanished" "$DAEMON_LOG" && break
    sleep 0.05
done

# Restart DisplayConfig with PowerSaveMode=1 -> watcher attaches & upgrades to 3 (now deep_sleep_locked=True)
echo '{"power_save_mode": 1, "set_calls": 0, "idle_ms": 1000, "mpris_status": "Paused"}' > "$STATE_JSON"
start_service display; DISPLAY_PID="$LAST_SVC_PID"

reappeared=0
for _ in $(seq 1 60); do
    if grep -q "org.gnome.Mutter.DisplayConfig reappeared" "$DAEMON_LOG" && \
       python3 -c "import json; st=json.load(open('${STATE_JSON}')); exit(0 if st['power_save_mode']==3 else 1)"; then
        reappeared=1
        break
    fi
    sleep 0.05
done

# Second restart while ALREADY deep_sleep_locked=True returning in shallow standby (mode=2) -> must upgrade to 3!
kill "$DISPLAY_PID" 2>/dev/null || true
wait "$DISPLAY_PID" 2>/dev/null || true
sleep 0.1
echo '{"power_save_mode": 2, "set_calls": 0, "idle_ms": 1000, "mpris_status": "Paused"}' > "$STATE_JSON"
start_service display; DISPLAY_PID="$LAST_SVC_PID"

upgraded_locked=0
for _ in $(seq 1 60); do
    if grep -q "shallow PowerSaveMode=2; upgrading to 3" "$DAEMON_LOG" && \
       python3 -c "import json; st=json.load(open('${STATE_JSON}')); exit(0 if st['power_save_mode']==3 else 1)"; then
        upgraded_locked=1
        break
    fi
    sleep 0.05
done

kill -TERM "$WATCHER_PID" 2>/dev/null || true
wait "$WATCHER_PID" 2>/dev/null || true

if [[ "$reappeared" -eq 1 && "$upgraded_locked" -eq 1 ]]; then
    pass "D-Bus NameOwnerChanged resyncs & upgrades shallow standby across GNOME Shell restarts (unlocked and locked)"
else
    cat "$DAEMON_LOG" >&2
    fail "D-Bus reconnect / shallow-standby resync after DisplayConfig restart failed"
fi

echo ""
echo "gnome-wayland-idle-watcher test results: ${PASS} passed, ${FAIL} failed."
[[ "$FAIL" -eq 0 ]]
