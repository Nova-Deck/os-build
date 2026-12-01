#!/usr/bin/env bash
# Offline check for the gamepad stick/trigger calibration userspace
# (rootfs/overlay/usr/lib/novadeck/novadeck_gamepad.py, the gamepad-calibration CLI, and the
# udev/systemd re-apply wiring).
#
#   tests/test-gamepad-calibration.sh
#
# WHY THIS EXISTS. The kernel (patch 0742) validates every write, but a refused write half-way
# through a multi-axis save would leave the pad mixed between two calibrations, so the module
# validates the whole candidate first with the kernel's own rules; those rules are mirrored here
# and drift silently. The state file's keying is the other sharp edge: a card moved to another
# unit, or to another board whose driver counts in different raw units, must never get values
# written that were measured elsewhere. Both are pure decision logic, driven here against a
# fabricated /sys/class/input tree.
#
# NOT covered here: the kernel's own validation and scaling (HW, and the helper's comments), and
# udev actually firing the unit (HW: a driver rebind re-applies).
#
# Runs on the host with no root and no device.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB_DIR="$ROOT/rootfs/overlay/usr/lib/novadeck"

[[ -f $LIB_DIR/novadeck_gamepad.py ]] || { echo "novadeck_gamepad.py missing: $LIB_DIR" >&2; exit 1; }

TMP=$(mktemp -d); trap 'chmod -R u+w "$TMP"; rm -rf "$TMP"' EXIT
export PYTHONPYCACHEPREFIX="$TMP/pycache"

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); }
fail() { FAIL=$((FAIL+1)); echo "FAIL: $1" >&2; }

run_py() { python3 - "$@" <<PYEOF
import json, os, sys
sys.path.insert(0, "$LIB_DIR")
import novadeck_gamepad as gp
TMP = "$TMP"
def rd(path):
    return open(path).read().strip()
def state():
    return json.load(open(os.environ["NOVADECK_GAMEPAD_STATE"]))

$PY_BODY
PYEOF
}

# --- fabricated sysfs: an rsinput pad registering two input devices (one parent), a keyboard
# without calibration, and the pad's group as the kernel lays it out.
SYS="$TMP/sys"
PAD="$SYS/devices/platform/serial0-0"
mkdir -p "$SYS/class/input" "$PAD/calibration" "$PAD/of_node" "$SYS/devices/gpio-keys"
printf 'gamepad,rsinput\0vendor,other\0' > "$PAD/of_node/compatible"
echo "left_x left_y right_x right_y left_trigger right_trigger" > "$PAD/calibration/axes"
echo "3 -5 12 0 1801 1770" > "$PAD/calibration/raw"
for a in left_x left_y right_x right_y; do echo "-1408 0 1408 64" > "$PAD/calibration/$a"; done
for a in left_trigger right_trigger; do echo "1552 0 64" > "$PAD/calibration/$a"; done
: > "$PAD/calibration/reset"
for n in 3 4; do mkdir -p "$SYS/class/input/input$n"; ln -s "$PAD" "$SYS/class/input/input$n/device"; done
echo "rsinput Gamepad" > "$SYS/class/input/input3/name"
echo "rsinput Gamepad Touch" > "$SYS/class/input/input4/name"
mkdir -p "$SYS/class/input/input12"; ln -s "$SYS/devices/gpio-keys" "$SYS/class/input/input12/device"
echo "gpio-keys" > "$SYS/class/input/input12/name"
printf 'SERIAL-A\0' > "$TMP/serial"

export NOVADECK_GAMEPAD_SYSFS_GLOB="$SYS/class/input/input*"
export NOVADECK_GAMEPAD_STATE="$TMP/state/gamepad-calibration.json"
export NOVADECK_GAMEPAD_SERIAL="$TMP/serial"

# ---------- discovery: one entry per parent, keyed by the first compatible ----------
PY_BODY='
pads = gp.devices()
assert len(pads) == 1, pads
p = pads[0]
assert p["id"] == "gamepad,rsinput", p
assert p["input"] == "input3" and p["name"] == "rsinput Gamepad", p
assert p["axes"] == list(gp.AXES), p
assert gp.read_raw(p) == {"left_x": 3, "left_y": -5, "right_x": 12, "right_y": 0,
                          "left_trigger": 1801, "right_trigger": 1770}
assert gp.device_serial() == "SERIAL-A"
print("ok")
'
[[ $(run_py) == ok ]] && ok || fail "discovery"

# ---------- validation mirrors joypad_cal_valid() ----------
PY_BODY='
v = gp.validate
assert v("left_x", [-1000, 0, 1000, 64]) is None
assert v("left_x", [-1000, 0, 1000, 0]) is None
assert v("left_x", [-1000, 0, 1000, -1])               # negative deadzone
assert v("left_x", [0, 0, 1000, 10])                   # min == center
assert v("left_x", [-1000, 0, 0, 10])                  # center == max
assert v("left_x", [-100, 0, 1000, 100])               # deadzone == shorter side
assert v("left_x", [-101, 0, 1000, 100]) is None       # asymmetric, shorter side 101
assert v("left_x", [-1000, 0, 1000])                   # three values for a stick
assert v("left_x", [-1000, 0, 1000, 1.5])              # not an int
assert v("left_x", [-1000, 0, True, 1])                # bool is not an int here
assert v("left_trigger", [1552, 0, 64]) is None        # falls when pressed
assert v("left_trigger", [2900, 4000, 40]) is None     # rises when pressed (Air X)
assert v("left_trigger", [100, 100, 0])                # rest == full
assert v("left_trigger", [1552, 0, 1552])              # deadzone == span
assert v("left_trigger", [1552, 0, 64, 1])             # four values for a trigger
assert v("left_z", [0, 1, 0])                          # unknown axis
assert v("left_x", [-2**31, 0, 2**31 - 1, 0])         # kernel int maths would overflow
assert v("left_x", [-1000, 0, 2**32 + 1000, 64])      # %d would truncate to 1000
assert v("left_x", [-gp.VALUE_LIMIT, 0, gp.VALUE_LIMIT, 0]) is None
print("ok")
'
[[ $(run_py) == ok ]] && ok || fail "validation"

# ---------- status: current from sysfs, nothing saved yet ----------
PY_BODY='
s = gp.status()
assert s["serial"] == "SERIAL-A"
d = s["devices"][0]
assert d["sticks"] == list(gp.STICKS) and d["triggers"] == list(gp.TRIGGERS)
assert d["current"]["left_x"] == [-1408, 0, 1408, 64], d["current"]
assert d["current"]["right_trigger"] == [1552, 0, 64]
assert d["saved"] == {}
assert d["path"].endswith("serial0-0/calibration")
print("ok")
'
[[ $(run_py) == ok ]] && ok || fail "status"

# ---------- preview writes, persists nothing ----------
PY_BODY='
r = gp.preview({"axes": {"left_x": [-1200, 20, 1180, 70]}})
assert r == {"device": "gamepad,rsinput", "applied": {"left_x": [-1200, 20, 1180, 70]}}, r
assert rd(TMP + "/sys/devices/platform/serial0-0/calibration/left_x") == "-1200 20 1180 70"
assert not os.path.exists(os.environ["NOVADECK_GAMEPAD_STATE"])
print("ok")
'
[[ $(run_py) == ok ]] && ok || fail "preview persists nothing"

# ---------- save writes and merges into this unit + pad entry ----------
PY_BODY='
gp.save({"device": "gamepad,rsinput", "axes": {"left_x": [-1300, 10, 1290, 70], "left_y": [-1310, -4, 1320, 70]}})
r = gp.save({"axes": {"left_trigger": [1790, 10, 60]}})
assert set(r["saved"]) == {"left_x", "left_y", "left_trigger"}, r
st = state()
assert st["SERIAL-A"]["gamepad,rsinput"]["left_x"] == [-1300, 10, 1290, 70], st
assert st["SERIAL-A"]["gamepad,rsinput"]["left_trigger"] == [1790, 10, 60]
assert rd(TMP + "/sys/devices/platform/serial0-0/calibration/left_trigger") == "1790 10 60"
assert gp.status()["devices"][0]["saved"]["left_y"] == [-1310, -4, 1320, 70]
print("ok")
'
[[ $(run_py) == ok ]] && ok || fail "save merges per unit and pad"

# ---------- one bad axis refuses the whole candidate before any write ----------
PY_BODY='
before = rd(TMP + "/sys/devices/platform/serial0-0/calibration/right_x")
for req, why in [({"axes": {"right_x": [-900, 0, 900, 50], "right_y": [0, 0, 900, 50]}}, "min < center"),
                 ({"axes": {"right_x": [-900, 0, 900, 50]}, "device": "nope"}, "no calibratable pad"),
                 ({"axes": {}}, "request needs"),
                 ([1, 2], "request needs")]:
    try:
        gp.save(req)
        print("no-error", req); break
    except RuntimeError as e:
        assert why in str(e), (why, e)
else:
    assert rd(TMP + "/sys/devices/platform/serial0-0/calibration/right_x") == before
    assert "right_x" not in state()["SERIAL-A"]["gamepad,rsinput"]
    print("ok")
'
[[ $(run_py) == ok ]] && ok || fail "invalid candidate refused before writing"

# ---------- a write the kernel refuses surfaces as an error ----------
chmod 444 "$PAD/calibration/right_y"
PY_BODY='
try:
    gp.preview({"axes": {"right_y": [-900, 0, 900, 50]}})
    print("no-error")
except RuntimeError as e:
    assert "right_y rejected the write" in str(e), e
    print("ok")
'
[[ $(run_py) == ok ]] && ok || fail "a refused sysfs write is an error"
chmod 644 "$PAD/calibration/right_y"

# ---------- apply: this unit's values for this pad, nothing else ----------
PY_BODY='
cal = TMP + "/sys/devices/platform/serial0-0/calibration/"
json.dump({"SERIAL-A": {"gamepad,rsinput": {"right_x": [-1000, 5, 1000, 64],
                                            "right_y": [5, 0, 1000, 64],      # invalid now: skipped
                                            "left_z": [1, 2, 3]}},            # unknown: skipped
           "SERIAL-A-other": {"gamepad,rsinput": {"left_x": [-1, 0, 1, 0]}},
           "SERIAL-B": {"gamepad,rsinput": {"right_x": [-7, 0, 7, 0]}}},
          open(os.environ["NOVADECK_GAMEPAD_STATE"], "w"))
open(cal + "right_y", "w").write("-1408 0 1408 64")
assert gp.apply_saved("input12") == {}                       # the keyboard: not this pad
assert gp.apply_saved("input4") == {"gamepad,rsinput": {"right_x": [-1000, 5, 1000, 64]}}
assert rd(cal + "right_x") == "-1000 5 1000 64"
assert rd(cal + "right_y") == "-1408 0 1408 64"
open(TMP + "/serial", "wb").write(b"SERIAL-C\x00")           # the card moved to another unit
open(cal + "right_x", "w").write("-1408 0 1408 64")
assert gp.apply_saved() == {}
assert rd(cal + "right_x") == "-1408 0 1408 64"
open(TMP + "/serial", "wb").write(b"SERIAL-A\x00")
open(cal + "../of_node/compatible", "wb").write(b"retroid,retroid-pocket-gamepad\x00")  # another board
assert gp.apply_saved() == {}
open(cal + "../of_node/compatible", "wb").write(b"gamepad,rsinput\x00vendor,other\x00")
print("ok")
'
[[ $(run_py) == ok ]] && ok || fail "apply is per unit and per pad"

# ---------- a saved axis the kernel refuses is skipped; the rest still lands ----------
chmod 444 "$PAD/calibration/left_x"
PY_BODY='
cal = TMP + "/sys/devices/platform/serial0-0/calibration/"
st = state()
st["SERIAL-A"]["gamepad,rsinput"]["left_x"] = [-1200, 0, 1200, 64]
json.dump(st, open(os.environ["NOVADECK_GAMEPAD_STATE"], "w"))
open(cal + "right_x", "w").write("-1408 0 1408 64")
assert gp.apply_saved() == {"gamepad,rsinput": {"right_x": [-1000, 5, 1000, 64]}}
assert rd(cal + "right_x") == "-1000 5 1000 64"
del st["SERIAL-A"]["gamepad,rsinput"]["left_x"]
json.dump(st, open(os.environ["NOVADECK_GAMEPAD_STATE"], "w"))
print("ok")
'
[[ $(run_py 2>/dev/null) == ok ]] && ok || fail "apply skips a kernel-refused axis and keeps going"
chmod 644 "$PAD/calibration/left_x"

# ---------- revert: reset, then the saved values back ----------
PY_BODY='
cal = TMP + "/sys/devices/platform/serial0-0/calibration/"
open(cal + "reset", "w").write("")
gp.preview({"axes": {"right_x": [-500, 0, 500, 10]}})
r = gp.revert()
assert r == {"applied": {"gamepad,rsinput": {"right_x": [-1000, 5, 1000, 64]}}}, r
assert rd(cal + "reset") == "1"
assert rd(cal + "right_x") == "-1000 5 1000 64"
print("ok")
'
[[ $(run_py) == ok ]] && ok || fail "revert"

# ---------- reset: defaults, this unit's pad entry deleted, others kept ----------
PY_BODY='
cal = TMP + "/sys/devices/platform/serial0-0/calibration/"
open(cal + "reset", "w").write("")
assert gp.reset() == {"reset": ["gamepad,rsinput"]}
assert rd(cal + "reset") == "1"
st = state()
assert "SERIAL-A" not in st, st
assert st["SERIAL-B"]["gamepad,rsinput"]["right_x"] == [-7, 0, 7, 0]
assert gp.reset() == {"reset": []}
print("ok")
'
[[ $(run_py) == ok ]] && ok || fail "reset"

# ---------- a hand-edited state file never breaks the boot re-apply or a save ----------
PY_BODY='
json.dump({"SERIAL-A": "junk", "SERIAL-B": {"gamepad,rsinput": [1, 2]}}, open(os.environ["NOVADECK_GAMEPAD_STATE"], "w"))
assert gp.apply_saved() == {}
open(TMP + "/serial", "wb").write(b"SERIAL-B\x00")
assert gp.apply_saved() == {}
assert gp.status()["devices"][0]["saved"] == {}
gp.save({"axes": {"left_x": [-1300, 0, 1300, 64]}})
assert state()["SERIAL-B"] == {"gamepad,rsinput": {"left_x": [-1300, 0, 1300, 64]}}, state()
open(TMP + "/state/gamepad-calibration.json", "w").write("{truncated")
assert gp.apply_saved() == {} and gp.reset() == {"reset": []}
open(TMP + "/serial", "wb").write(b"SERIAL-A\x00")
print("ok")
'
[[ $(run_py) == ok ]] && ok || fail "a corrupt state file degrades to nothing saved"

# ---------- a single-stick pad: absent axes are refused; two pads need a device ----------
PAD2="$SYS/devices/platform/joypad"
mkdir -p "$PAD2/calibration" "$SYS/class/input/input7"
ln -s "$PAD2" "$SYS/class/input/input7/device"
echo "Air Y Joypad" > "$SYS/class/input/input7/name"
echo "left_x left_y" > "$PAD2/calibration/axes"
echo "2000 2010" > "$PAD2/calibration/raw"
echo "800 2000 3200 40" > "$PAD2/calibration/left_x"; echo "800 2000 3200 40" > "$PAD2/calibration/left_y"
mkdir -p "$SYS/bus/platform/drivers/mangmi-joypad"; ln -s "$SYS/bus/platform/drivers/mangmi-joypad" "$PAD2/driver"
PY_BODY='
pads = {p["id"]: p for p in gp.devices()}
assert set(pads) == {"gamepad,rsinput", "mangmi-joypad"}, pads   # no of_node: the driver name
assert pads["mangmi-joypad"]["axes"] == ["left_x", "left_y"]
try:
    gp.save({"axes": {"left_x": [800, 2000, 3200, 40]}})
    print("no-error"); raise SystemExit
except RuntimeError as e:
    assert "2 calibratable pads" in str(e), e
try:
    gp.save({"device": "mangmi-joypad", "axes": {"right_x": [800, 2000, 3200, 40]}})
    print("no-error"); raise SystemExit
except RuntimeError as e:
    assert "has no right_x" in str(e), e
print("ok")
'
[[ $(run_py) == ok ]] && ok || fail "single-stick pad and pad selection"
rm -rf "$SYS/class/input/input7"

# ---------- the CLI wrapper emits JSON and the right exit codes ----------
CLI="$LIB_DIR/gamepad-calibration"
out=$("$CLI" status) && echo "$out" | python3 -c 'import json,sys; s=json.load(sys.stdin); assert s["devices"][0]["id"] == "gamepad,rsinput"' \
  && ok || fail "CLI status"
out=$("$CLI" set right_x -- -1100 0 1100 64 --preview 2>&1); [[ $? -eq 1 ]] && ok || fail "CLI set refuses a non-integer"
out=$("$CLI" set right_x -1100 0 1100 64 --preview) && [[ $(cat "$PAD/calibration/right_x") == "-1100 0 1100 64" && ! -e $NOVADECK_GAMEPAD_STATE.tmp ]] \
  && ok || fail "CLI set --preview writes"
out=$("$CLI" set right_trigger 0x700 0 64 --device gamepad,rsinput) \
  && python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); assert s["SERIAL-A"]["gamepad,rsinput"]["right_trigger"] == [1792, 0, 64]' "$NOVADECK_GAMEPAD_STATE" \
  && ok || fail "CLI set saves (hex accepted)"
out=$("$CLI" apply input3) && [[ $out == *'"right_trigger": [1792, 0, 64]'* ]] && ok || fail "CLI apply inputN"
out=$("$CLI" set left_x 1 2 3 4 2>/dev/null); [[ $? -eq 1 && $out == *'"error"'* ]] && ok || fail "CLI set refuses an invalid range"
out=$("$CLI" bogus 2>/dev/null); [[ $? -eq 1 && $out == *'"error"'* ]] && ok || fail "CLI unknown command errors"
out=$("$CLI" preview '{"device": "gamepad,rsinput", "axes": {"left_x": [-1200, 4, 1190, 64], "left_trigger": [1550, 10, 64]}}') \
  && [[ $(cat "$PAD/calibration/left_x") == "-1200 4 1190 64" && $(cat "$PAD/calibration/left_trigger") == "1550 10 64" ]] \
  && ok || fail "CLI preview JSON writes the whole candidate"
before=$(cat "$NOVADECK_GAMEPAD_STATE")
out=$("$CLI" save '{"device": "gamepad,rsinput", "axes": {"left_y": [-1200, 0, 1200, 64], "right_y": [5, 0, 1, 64]}}' 2>/dev/null)
[[ $? -eq 1 && $out == *'"error"'* && $(cat "$NOVADECK_GAMEPAD_STATE") == "$before" && $(cat "$PAD/calibration/left_y") != "-1200 0 1200 64" ]] \
  && ok || fail "CLI save JSON refuses a candidate with one bad axis before any write"
out=$("$CLI" save 'not json' 2>/dev/null); [[ $? -eq 1 && $out == *'not JSON'* ]] && ok || fail "CLI save refuses a non-JSON request"

# ---------- the Decky backend: which nodes it holds, and what a held node reports ----------
PLUGIN_PY="$ROOT/apps/decky/novadeck-control/py_modules"
VSYS="$TMP/vsys"; VDEV="$TMP/vdev"
mkdir -p "$VSYS/class/input" "$VDEV" "$VSYS/devices/platform/pad/input/input3/event3" \
  "$VSYS/devices/platform/pad/input/input3/device/calibration"
echo "3 -5 12 0 1801 1770" > "$VSYS/devices/platform/pad/input/input3/device/calibration/raw"
mk_virtual() {  # name vendor keybitmap
  local d="$VSYS/devices/virtual/input/$1"
  mkdir -p "$d/id" "$d/capabilities" "$d/event-$1"
  echo "$2" > "$d/id/vendor"; echo "$3" > "$d/capabilities/key"
  ln -s "$d" "$VSYS/class/input/$1"; mkfifo "$VDEV/event-$1"
}
ln -s "$VSYS/devices/platform/pad/input/input3" "$VSYS/class/input/input3"; mkfifo "$VDEV/event3"
# BTN_SOUTH is bit 304: the fifth long from the end, bit 48.
mk_virtual input20 045e "7cdb000000000000 0 0 0 0"
mk_virtual input21 28de "7cdb000000000000 0 0 0 0"   # Valve's per-game virtual pad
mk_virtual input22 1234 "0 0 0 0 0 0 0 7"             # a virtual keyboard, no BTN_SOUTH
out=$(NOVADECK_GAMEPAD_SYS_INPUT="$VSYS/class/input" NOVADECK_GAMEPAD_DEV_INPUT="$VDEV" \
  PYTHONPATH="$PLUGIN_PY" python3 - "$TMP" <<'PY' 2>&1
import errno, os, struct, sys, threading, time
from novadeck_control import gamepad as g
tmp = sys.argv[1]
def check(name, cond):
    print(("ok " if cond else "FAIL ") + name)
dev = os.environ["NOVADECK_GAMEPAD_DEV_INPUT"]
check("the pad's own node", g.pad_nodes("input3") == [dev + "/event3"])
check("virtual gamepads only, Valve's excluded", g.virtual_gamepad_nodes() == [dev + "/event-input20"])
check("an input name that is not inputN is refused", "error" in g.PadGrab(grab=lambda fd: None).start("../input3"))
check("an inputN without a calibration group is refused", "error" in g.PadGrab(grab=lambda fd: None).start("input20"))

def writer(node):  # open the write end so the backend's O_RDONLY|O_NONBLOCK open finds a peer
    return os.open(node, os.O_RDWR | os.O_NONBLOCK)
def ev(code, value):
    return struct.pack("@llHHi", 0, 0, g.EV_KEY, code, value)

# rsinput/retroid: nothing holds the pad's node, so the backend holds it.
w = writer(dev + "/event3")
grab = g.PadGrab(grab=lambda fd: None, buttons_down=lambda fd: False, watchdog_s=0.6)
res = grab.start("input3")
check("grabs the pad's own node when it is free", res == {"grabbed": [dev + "/event3"]})
os.write(w, ev(g.BTN_SOUTH, 0))                      # the release of the press that opened it
os.write(w, ev(g.BTN_EAST, 1) + ev(g.BTN_EAST, 0))   # a whole B
os.write(w, ev(g.BTN_WEST, 1) + ev(g.BTN_WEST, 0))   # Y on the west code
time.sleep(0.4)
s = grab.sample()
check("raw read from the pad's own calibration/raw", s["raw"] == [3, -5, 12, 0, 1801, 1770])
check("a release counts only after its press was seen", s["released"] == ["b", "y"])
check("released buttons are handed over once", grab.sample()["released"] == [])
# InputPlumber's QAM button on an Xbox target: Guide down, A down, Guide up, A up. Not an A.
os.write(w, ev(g.BTN_MODE, 1) + ev(g.BTN_SOUTH, 1) + ev(g.BTN_MODE, 0) + ev(g.BTN_SOUTH, 0))
os.write(w, ev(g.BTN_EAST, 1) + ev(g.BTN_MODE, 1) + ev(g.BTN_EAST, 0) + ev(g.BTN_MODE, 0))  # B, then Guide
os.write(w, ev(g.BTN_SOUTH, 1) + ev(g.BTN_SOUTH, 0))  # a plain A still counts
time.sleep(0.4)
check("a face button chorded with Guide is not a press", grab.sample()["released"] == ["a"])
time.sleep(1.2)                                    # no sample() for longer than the watchdog
check("the watchdog lets go when the page stops polling", not grab.sample()["grabbed"])
grab.release(); os.close(w)

# Pocket Max / Air Y Pro: InputPlumber holds the pad's node (EBUSY), so its virtual pad is held.
held = []
def grab_fd(fd):
    if os.readlink("/proc/self/fd/%d" % fd).endswith("/event3"):
        raise OSError(errno.EBUSY, "busy")
    held.append(os.readlink("/proc/self/fd/%d" % fd))
w3, w20 = writer(dev + "/event3"), writer(dev + "/event-input20")
grab = g.PadGrab(grab=grab_fd, buttons_down=lambda fd: False)
res = grab.start("input3")
check("falls back to InputPlumber's virtual pad on EBUSY", res == {"grabbed": [dev + "/event-input20"]} and held == [dev + "/event-input20"])
grab.release()
check("release() stops holding", not grab.sample()["grabbed"])

# Nothing can be held: an error, and nothing left open.
grab = g.PadGrab(grab=lambda fd: (_ for _ in ()).throw(OSError(errno.EBUSY, "busy")), buttons_down=lambda fd: False)
before = len(os.listdir("/proc/self/fd"))
res = grab.start("input3")
check("no holdable node is an error, nothing stays open", "error" in res and len(os.listdir("/proc/self/fd")) == before)

# A busy pad node is not left open behind the fallback.
before = len(os.listdir("/proc/self/fd"))
grab = g.PadGrab(grab=grab_fd, buttons_down=lambda fd: False)
grab.start("input3"); grab.release()
check("nothing stays open after a busy fallback is released", len(os.listdir("/proc/self/fd")) == before)

# A face button that stays down past KEYS_UP_S: no grab (its release would be lost to Steam).
g.KEYS_UP_S, saved = 0.1, g.KEYS_UP_S
grab = g.PadGrab(grab=lambda fd: None, buttons_down=lambda fd: True)
res = grab.start("input3")
check("a button held past the wait refuses the grab", "error" in res and not grab.active() and len(os.listdir("/proc/self/fd")) == before)
g.KEYS_UP_S = saved

# The session: an unsaved preview is reverted when the grab's watchdog lets go and on shutdown;
# a save or a revert clears it.
calls = []
cli = {n: (lambda n: lambda *a: calls.append(n) or {})(n) for n in ("preview", "save", "revert", "reset")}
sess = g.Session(grab_factory=lambda on_expire: g.PadGrab(grab=lambda fd: None, buttons_down=lambda fd: False,
                                                           watchdog_s=0.3, on_expire=on_expire), cli=cli)
sess.grab.start("input3"); sess.preview({"axes": {}})
time.sleep(1.0)
check("the watchdog reverts an unsaved preview", calls == ["preview", "revert"] and not sess.grab.active())
calls.clear(); sess.preview({"axes": {}}); sess.save({"axes": {}}); sess.shutdown()
check("a saved preview is not reverted on shutdown", calls == ["preview", "save"])
calls.clear(); sess.preview({"axes": {}}); sess.shutdown()
check("shutdown reverts an unsaved preview", calls == ["preview", "revert"])
cli["revert"] = lambda *a: calls.append("revert") or {"error": "x"}
calls.clear(); sess.preview({"axes": {}}); sess.revert(); sess.shutdown()
check("a failed revert keeps the preview pending", calls == ["preview", "revert", "revert"])

# The grab waits for a held face button to be let go (Steam saw its press).
calls = {"n": 0}
def down(fd):
    calls["n"] += 1
    return calls["n"] < 4
t0 = time.monotonic()
grab = g.PadGrab(grab=lambda fd: None, buttons_down=down)
grab.start("input3")
check("waits for the face buttons to be up before grabbing", calls["n"] >= 4 and time.monotonic() - t0 < g.KEYS_UP_S)
grab.release(); os.close(w3); os.close(w20)

os.makedirs(os.environ["NOVADECK_GAMEPAD_SYS_INPUT"] + "/input3/device/calibration", exist_ok=True)
open(os.environ["NOVADECK_GAMEPAD_SYS_INPUT"] + "/input3/device/calibration/axes", "w").write("left_x\n")
check("has_gamepad sees a calibration group", g.has_gamepad())
PY
)
while IFS= read -r line; do
  case $line in
    "ok "*) ok ;;
    "FAIL "*) fail "backend: ${line#FAIL }" ;;
    *) [[ -n $line ]] && fail "backend: $line" ;;
  esac
done <<< "$out"
[[ $out == *"ok has_gamepad"* ]] || fail "backend harness did not finish: $(tail -3 <<< "$out")"

# ---------- the systemd and udev wiring agree ----------
OV="$ROOT/rootfs/overlay"
APPLY="$OV/usr/lib/systemd/system/novadeck-gamepad-calibration@.service"
RULE="$OV/usr/lib/udev/rules.d/70-novadeck-gamepad-calibration.rules"
[[ -x $CLI ]] && ok || fail "gamepad-calibration is not executable"
grep -q 'ENV{SYSTEMD_WANTS}+="novadeck-gamepad-calibration@%k.service"' "$RULE" && grep -q 'TAG+="systemd"' "$RULE" \
  && grep -q 'TEST=="device/calibration/axes"' "$RULE" \
  && ok || fail "the udev rule must tag calibratable input devices for systemd and want the apply unit per inputN"
grep -qx 'ExecStart=/usr/lib/novadeck/gamepad-calibration apply %i' "$APPLY" \
  && grep -qx 'ConditionPathExists=/var/lib/novadeck/gamepad-calibration.json' "$APPLY" \
  && ok || fail "the apply unit must re-apply only its own input device, and only when a calibration was saved"
! grep -q '^\[Install\]' "$APPLY" && ok || fail "the apply unit has an [Install] section: udev starts it per pad, never a boot target"
if command -v udevadm >/dev/null && udevadm verify --help >/dev/null 2>&1; then
  udevadm verify --no-style "$RULE" >/dev/null 2>&1 && ok || fail "udevadm verify: $(udevadm verify --no-style "$RULE" 2>&1 | tail -2)"
fi

echo
echo "gamepad-calibration: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
