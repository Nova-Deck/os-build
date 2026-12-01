"""Gamepad stick and trigger calibration: discover, validate, apply, persist, re-apply.

WHAT THE KERNEL GIVES. Every MCU pad driver (rsinput, retroid, mangmi, mangmi-pocket-max,
singleadc-joypad) calibrates through the shared helper of kernel patch 0742, which puts a sysfs
group on the input device's parent:

  /sys/class/input/inputN/device/calibration/
    axes            "left_x left_y right_x right_y left_trigger right_trigger" (what it has)
    raw             the latest raw sample of each of those axes, same order (0444)
    left_x ...      "min center max deadzone"        (sticks, 0644, root)
    left_trigger    "rest full deadzone"             (triggers, 0644, root)
    reset           write anything: every axis back to the driver default (incl. the rest
                    point the driver sampled at start-up)

The output range is fixed (sticks +-32767, triggers 0..32767), so writing a calibration is
invisible to open clients. Values are in THAT DEVICE'S raw units; nothing here converts between
boards. A written axis is "custom": the driver's start-up rest sampling no longer moves it.

WHAT THIS MODULE ADDS. Validation mirroring the kernel's joypad_cal_valid() (a bad candidate is
refused before the write, which would return EINVAL), a per-unit state file, and re-apply.

CALIBRATION IS PER UNIT. /var/lib/novadeck/gamepad-calibration.json is
{serial: {compatible: {axis: [values]}}}: keyed by the SoC serial (a card moved to another unit
applies nothing there) and the pad's DT compatible (a card moved between boards never writes
one driver's raw units into another).

Testability: every root is overridable through NOVADECK_GAMEPAD_* (see the _env defaults), so
tests/test-gamepad-calibration.sh drives this module against a fabricated sysfs tree.
"""

import glob
import json
import os
import sys

STICKS = ("left_x", "left_y", "right_x", "right_y")
TRIGGERS = ("left_trigger", "right_trigger")
AXES = STICKS + TRIGGERS
# The kernel parses with %d and subtracts in int: keeping every value within +-2^30 means no
# difference it computes can overflow. Real raw spans stay under 2^15.
VALUE_LIMIT = 1 << 30


def _env(name, default):
    return os.environ.get(name, default)


def input_glob():
    return _env("NOVADECK_GAMEPAD_SYSFS_GLOB", "/sys/class/input/input*")


def state_file():
    return _env("NOVADECK_GAMEPAD_STATE", "/var/lib/novadeck/gamepad-calibration.json")


def serial_file():
    # qcom socinfo, as the panel calibration: the SM8750 DT has no /serial-number node.
    return _env("NOVADECK_GAMEPAD_SERIAL", "/sys/devices/soc0/serial_number")


def device_serial():
    """The SoC serial, NUL-stripped; 'unknown' when the SoC reports none (entries still work,
    they only lose the move-the-card-between-units protection)."""
    try:
        with open(serial_file(), "rb") as f:
            serial = f.read().replace(b"\x00", b"").decode("ascii", "replace").strip()
            return serial or "unknown"
    except OSError:
        return "unknown"


def _read(path):
    with open(path) as f:
        return f.read().strip()


def _compatible(parent):
    """The pad's first DT compatible, else its driver's name: the state file's device key."""
    try:
        with open(os.path.join(parent, "of_node", "compatible"), "rb") as f:
            first = f.read().split(b"\x00")[0].decode("ascii", "replace").strip()
            if first:
                return first
    except OSError:
        pass
    driver = os.path.join(parent, "driver")
    return os.path.basename(os.path.realpath(driver)) if os.path.exists(driver) else "unknown"


def devices():
    """-> [{id, name, input, path, axes}] for every calibratable pad, one entry per parent
    device even if it registers several input devices."""
    found, seen = [], set()
    for inp in sorted(glob.glob(input_glob()), key=_input_order):
        cal = os.path.join(inp, "device", "calibration")
        real = os.path.realpath(cal)
        if real in seen:
            continue
        try:
            axes = _read(os.path.join(cal, "axes")).split()
        except OSError:  # no group, or the pad unbound since the glob
            continue
        seen.add(real)
        try:
            name = _read(os.path.join(inp, "name"))
        except OSError:
            name = ""
        found.append({
            "id": _compatible(os.path.join(inp, "device")),
            "name": name,
            "input": os.path.basename(inp),
            "path": real,
            "axes": [a for a in axes if a in AXES],
        })
    return found


def _input_order(path):
    tail = os.path.basename(path)[len("input"):]
    return (0, int(tail)) if tail.isdigit() else (1, tail)


def read_axis(dev, axis):
    return [int(v) for v in _read(os.path.join(dev["path"], axis)).split()]


def read_raw(dev):
    """{axis: raw} from the device's raw attribute (same order as axes)."""
    values = [int(v) for v in _read(os.path.join(dev["path"], "raw")).split()]
    return dict(zip(dev["axes"], values))


def validate(axis, values):
    """None if the kernel would accept `values` for `axis`, else the reason (joypad_cal_valid)."""
    if axis not in AXES:
        return "unknown axis %r" % axis
    want = 3 if axis in TRIGGERS else 4
    if not isinstance(values, (list, tuple)) or len(values) != want or \
            not all(isinstance(v, int) and not isinstance(v, bool) for v in values):
        return "%s takes %d integers" % (axis, want)
    if any(abs(v) > VALUE_LIMIT for v in values):
        return "%s: values beyond +-%d" % (axis, VALUE_LIMIT)
    deadzone = values[-1]
    if deadzone < 0:
        return "%s: negative deadzone" % axis
    if axis in TRIGGERS:
        rest, full, _ = values
        if rest == full or deadzone >= abs(full - rest):
            return "%s: needs rest != full and deadzone < |full - rest|" % axis
        return None
    lo, center, hi, _ = values
    if not lo < center < hi or deadzone >= min(center - lo, hi - center):
        return "%s: needs min < center < max and deadzone < the shorter side" % axis
    return None


def _write_axis(dev, axis, values):
    try:
        with open(os.path.join(dev["path"], axis), "w") as f:
            f.write(" ".join(str(v) for v in values))
    except OSError as e:
        raise RuntimeError("%s: %s rejected the write: %s" % (dev["id"], axis, e.strerror or e)) from e


def _reset(dev):
    with open(os.path.join(dev["path"], "reset"), "w") as f:
        f.write("1")


def load_state():
    try:
        with open(state_file()) as f:
            state = json.load(f)
            return state if isinstance(state, dict) else {}
    except (OSError, ValueError):
        return {}


def save_state(state):
    path = state_file()
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(state, f, indent=1, sort_keys=True)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())  # a handheld is powered off hard; never come back to an empty file
    os.replace(tmp, path)


def _unit_entry(state, serial):
    """This unit's {pad id: {axis: values}}; a hand-edited non-object reads as empty."""
    entry = state.get(serial)
    return entry if isinstance(entry, dict) else {}


def _saved_for(state, serial, dev):
    entry = _unit_entry(state, serial).get(dev["id"])
    if not isinstance(entry, dict):
        return {}
    return {a: v for a, v in entry.items() if a in dev["axes"] and validate(a, v) is None}


def _describe(dev, saved):
    return {
        "id": dev["id"],
        "name": dev["name"],
        "input": dev["input"],
        "path": dev["path"],
        "axes": dev["axes"],
        "sticks": [a for a in STICKS if a in dev["axes"]],
        "triggers": [a for a in TRIGGERS if a in dev["axes"]],
        "current": {a: read_axis(dev, a) for a in dev["axes"]},
        "saved": saved,
    }


def status():
    serial = device_serial()
    state = load_state()
    return {
        "serial": serial,
        "devices": [_describe(d, _saved_for(state, serial, d)) for d in devices()],
    }


def _resolve(request):
    """request {"device": id (optional with one pad), "axes": {axis: values}} -> (dev, axes),
    every axis validated against the kernel's rules and the device's axes."""
    if not isinstance(request, dict) or not isinstance(request.get("axes"), dict) or not request["axes"]:
        raise RuntimeError('request needs {"axes": {axis: values}}')
    pads = devices()
    wanted = request.get("device")
    if wanted is None:
        if len(pads) != 1:
            raise RuntimeError("%d calibratable pads: name one with \"device\"" % len(pads))
        dev = pads[0]
    else:
        dev = next((d for d in pads if d["id"] == wanted), None)
        if dev is None:
            raise RuntimeError("no calibratable pad %r" % wanted)
    axes = {}
    for axis, values in request["axes"].items():
        if axis not in dev["axes"]:
            raise RuntimeError("%s has no %s" % (dev["id"], axis))
        reason = validate(axis, values)
        if reason:
            raise RuntimeError(reason)
        axes[axis] = list(values)
    return dev, axes


def preview(request):
    """Write the candidate to the kernel, persist nothing (the wizard's live test)."""
    dev, axes = _resolve(request)
    for axis, values in axes.items():
        _write_axis(dev, axis, values)
    return {"device": dev["id"], "applied": axes}


def save(request):
    """Write the candidate and merge it into this unit's saved entry for the pad."""
    dev, axes = _resolve(request)
    for axis, values in axes.items():
        _write_axis(dev, axis, values)
    serial = device_serial()
    state = load_state()
    unit = state[serial] = _unit_entry(state, serial)
    unit[dev["id"]] = {**_saved_for(state, serial, dev), **axes}
    save_state(state)
    return {"device": dev["id"], "saved": _saved_for(state, serial, dev)}


def apply_saved(input_name=None):
    """Write this unit's saved values to every pad (or only the one behind `input_name`, the
    udev instance). Another unit's or another board's entries are never written; an entry
    that fails validation or that the kernel refuses is skipped, not fatal (reported on
    stderr). -> {id: {axis: values}} written."""
    serial = device_serial()
    state = load_state()
    applied = {}
    for dev in devices():
        if input_name and not _owns_input(dev, input_name):
            continue
        written = {}
        for axis, values in _saved_for(state, serial, dev).items():
            try:
                _write_axis(dev, axis, values)
            except RuntimeError as e:
                print("novadeck_gamepad: skipped: %s" % e, file=sys.stderr)
                continue
            written[axis] = values
        if written:
            applied[dev["id"]] = written
    return applied


def _owns_input(dev, input_name):
    cal = os.path.join(os.path.dirname(input_glob()), input_name, "device", "calibration")
    return os.path.realpath(cal) == dev["path"]


def revert():
    """Drop an unsaved preview: every pad back to its defaults, then this unit's saved values."""
    for dev in devices():
        _reset(dev)
    return {"applied": apply_saved()}


def reset():
    """Every pad back to its driver defaults; this unit's saved entries for them are deleted."""
    serial = device_serial()
    state = load_state()
    entry = _unit_entry(state, serial)
    dropped = []
    for dev in devices():
        _reset(dev)
        if entry.pop(dev["id"], None) is not None:
            dropped.append(dev["id"])
    if dropped:
        if not entry:
            state.pop(serial, None)
        save_state(state)
    return {"reset": dropped}
