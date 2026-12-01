"""The Controller tab's and the calibration page's gamepad access.

Two halves:

CALIBRATION goes through /usr/lib/novadeck/gamepad-calibration as a subprocess, for the reasons
panel.py gives (the tool owns the rootfs python, Decky's bundled interpreter must not leak into
it, PyInstaller's LD_LIBRARY_PATH must not reach it). The backend runs as root, so the tool's
sysfs writes work with no daemon in between.

THE WIZARD'S INPUT is read here, in process, because it is polled ~30 times a second:

  - the raw sample is the pad's calibration/raw (kernel patch 0742), a plain sysfs read;
  - the face buttons come from the event node Steam reads for this pad, held with EVIOCGRAB for
    as long as the wizard runs. Without the grab, rotating a stick around its gate or pulling a
    trigger drives Steam's own navigation (focus, tabs, scrolling) under the page. With it Steam
    sees nothing from the pad, and A / B / Y reach the wizard through sample().

  Which node: the pad driver's own, when nothing else holds it (rsinput, retroid: Steam reads
  them directly). When InputPlumber has already grabbed it (EBUSY: Pocket Max, Air Y Pro), Steam
  reads InputPlumber's virtual gamepad instead, so every virtual gamepad node is grabbed, except
  Valve's own (vendor 28de: Steam Input's per-game virtual pad would repeat each press).

  The grab can never outlive the page. It is released by release(), by plugin unload, by the
  reader thread when sample() has not been called for WATCHDOG_S (a frozen or closed page), and by
  the kernel when this process dies (a grab belongs to the open file).

Buttons count on RELEASE, and only after a press seen while grabbed: the A press that opened the
wizard is released after the grab starts and must not start the first step.
"""

import errno
import fcntl
import json
import os
import re
import select
import struct
import subprocess
import threading
import time

from .power import _clean_env

TOOL = "/usr/lib/novadeck/gamepad-calibration"
TIMEOUT = 15

# _IOW('E', 0x90, int)
EVIOCGRAB = 0x40044590
# _IOR('E', 0x18, len): the key state bitmap, KEY_MAX (0x2ff) bits.
KEY_BYTES = 0x2FF // 8 + 1
EVIOCGKEY = (2 << 30) | (KEY_BYTES << 16) | (ord("E") << 8) | 0x18
# How long to wait for the face buttons to be let go before grabbing.
KEYS_UP_S = 1.5
EV_KEY = 0x01
# struct input_event on a 64-bit kernel: struct timeval (two longs), type, code, value.
EVENT = struct.Struct("@llHHi")
BTN_SOUTH, BTN_EAST, BTN_NORTH, BTN_WEST = 0x130, 0x131, 0x133, 0x134
# Y retries; BTN_WEST too, for a keymap that puts the Y legend on the west code.
BUTTONS = {BTN_SOUTH: "a", BTN_EAST: "b", BTN_NORTH: "y", BTN_WEST: "y"}
# Guide. A face button pressed with it is a chord, not a press: InputPlumber sends the QAM button
# to an Xbox target as Guide+A, so without this the QAM button would answer A.
BTN_MODE = 0x13C
VALVE_VENDOR = "28de"
INPUT_NAME = re.compile(r"input[0-9]+")
WATCHDOG_S = 3.0
POLL_S = 0.25


def _env(name, default):
    return os.environ.get(name, default)


def _sys_input():
    return _env("NOVADECK_GAMEPAD_SYS_INPUT", "/sys/class/input")


def _dev_input():
    return _env("NOVADECK_GAMEPAD_DEV_INPUT", "/dev/input")


# --- calibration, over the CLI ------------------------------------------------------------------

def _run(*args):
    try:
        proc = subprocess.run(
            [TOOL, *args],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=TIMEOUT,
            env=_clean_env(),
        )
        result = json.loads(proc.stdout)
    except (OSError, subprocess.TimeoutExpired, ValueError) as e:
        return {"error": str(e)}
    if proc.returncode != 0 and "error" not in result:
        result["error"] = "gamepad-calibration exited %d" % proc.returncode
    return result


def gamepad_status():
    return _run("status")


def gamepad_preview(request):
    return _run("preview", json.dumps(request))


def gamepad_save(request):
    return _run("save", json.dumps(request))


def gamepad_revert():
    return _run("revert")


def gamepad_reset():
    return _run("reset")


def has_gamepad():
    """Whether any input device carries a calibration group: the Controller tab's gate."""
    try:
        names = os.listdir(_sys_input())
    except OSError:
        return False
    return any(os.path.exists(os.path.join(_sys_input(), n, "device", "calibration", "axes")) for n in names)


# --- which event nodes Steam reads --------------------------------------------------------------

def _event_names(input_dir):
    try:
        return sorted(e for e in os.listdir(input_dir) if e.startswith("event"))
    except OSError:
        return []


def _read(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return ""


def _has_key(input_dir, code):
    """capabilities/key is a bitmap in hex longs, most significant first."""
    words = _read(os.path.join(input_dir, "capabilities", "key")).split()
    index = len(words) - 1 - code // 64
    if index < 0:
        return False
    try:
        return bool(int(words[index], 16) >> (code % 64) & 1)
    except ValueError:
        return False


def pad_nodes(input_name):
    """The pad driver's own event nodes (`input_name` checked by PadGrab.start)."""
    return [os.path.join(_dev_input(), e) for e in _event_names(os.path.join(_sys_input(), input_name))]


def virtual_gamepad_nodes():
    """Event nodes of virtual gamepads (uinput: InputPlumber's targets), Valve's excluded."""
    nodes = []
    try:
        names = sorted(os.listdir(_sys_input()))
    except OSError:
        return nodes
    for name in names:
        if not name.startswith("input"):
            continue
        input_dir = os.path.join(_sys_input(), name)
        if "/devices/virtual/" not in os.path.realpath(input_dir):
            continue
        if _read(os.path.join(input_dir, "id", "vendor")).lower() == VALVE_VENDOR:
            continue
        if not _has_key(input_dir, BTN_SOUTH):
            continue
        nodes += [os.path.join(_dev_input(), e) for e in _event_names(input_dir)]
    return nodes


def _grab_fd(fd):
    fcntl.ioctl(fd, EVIOCGRAB, 1)


def _buttons_down(fd):
    """Whether a face button is held on `fd` (EVIOCGKEY); False when the node cannot say."""
    try:
        state = fcntl.ioctl(fd, EVIOCGKEY, bytes(KEY_BYTES))
    except OSError:
        return False
    return any(state[code // 8] >> (code % 8) & 1 for code in BUTTONS)


# --- the grab -----------------------------------------------------------------------------------

class PadGrab:
    """One wizard's hold on the pad: grabbed nodes, a reader thread, the released buttons.

    start() and release() are serialised (`_life`): Decky runs them on different worker threads,
    and an unserialised release() could drop the thread a concurrent start() just installed.
    `on_expire` runs on the reader thread when the watchdog lets go."""

    def __init__(self, grab=_grab_fd, buttons_down=_buttons_down, watchdog_s=WATCHDOG_S, on_expire=None):
        self._grab = grab
        self._buttons_down = buttons_down
        self._watchdog_s = watchdog_s
        self._on_expire = on_expire
        self._life = threading.Lock()
        self._lock = threading.Lock()
        self._thread = None
        self._stop = threading.Event()
        self._released = []
        self._last_poll = 0.0
        self._raw_path = None
        self.nodes = []

    def active(self):
        thread = self._thread
        return thread is not None and thread.is_alive()

    def start(self, input_name):
        """Grab the nodes Steam reads for the pad behind `input_name` (an inputN of status()).
        -> {"grabbed": [nodes]} or {"error"}; nothing stays grabbed on an error."""
        if not isinstance(input_name, str) or not INPUT_NAME.fullmatch(input_name):
            return {"error": "not an input device: %r" % (input_name,)}
        raw_path = os.path.join(_sys_input(), input_name, "device", "calibration", "raw")
        if not os.path.isfile(raw_path):
            return {"error": "%s has no calibration" % input_name}
        with self._life:
            self._release_locked()
            fds, nodes, outcome = self._open_and_grab(pad_nodes(input_name))
            if outcome == "busy":
                fds, nodes, outcome = self._open_and_grab(virtual_gamepad_nodes())
            if outcome == "held":
                return {"error": "Let go of the buttons, then start again."}
            if not fds:
                return {"error": "no gamepad input node could be held for the calibration"}
            self.nodes = nodes
            self._raw_path = raw_path
            with self._lock:
                self._released = []
                self._last_poll = time.monotonic()
            self._stop = threading.Event()
            self._thread = threading.Thread(target=self._run, args=(fds, self._stop), daemon=True)
            self._thread.start()
            return {"grabbed": nodes}

    def _open_and_grab(self, candidates):
        """-> (fds, nodes, outcome); outcome "busy" when some node is already grabbed by someone
        else (nothing is kept open then), "held" when a face button stayed down, else None.

        The grab waits (up to KEYS_UP_S) for the face buttons to be let go, and does not grab if
        they are still down then: Steam saw the press, and a release the grab swallowed would
        leave that button held in Steam once the wizard ends."""
        opened = []
        for node in candidates:
            try:
                opened.append((node, os.open(node, os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC)))
            except OSError:
                continue
        deadline = time.monotonic() + KEYS_UP_S
        while any(self._buttons_down(fd) for _, fd in opened):
            if time.monotonic() >= deadline:
                for _, fd in opened:
                    os.close(fd)
                return [], [], "held"
            time.sleep(0.02)
        fds, nodes, busy = [], [], False
        for node, fd in opened:
            try:
                self._grab(fd)
            except OSError as e:
                os.close(fd)
                busy = busy or e.errno == errno.EBUSY
                continue
            fds.append(fd)
            nodes.append(node)
        if busy:
            for fd in fds:
                os.close(fd)
            return [], [], "busy"
        return fds, nodes, None

    def sample(self):
        """The poll: refreshes the watchdog. -> {"raw": [ints] | None, "released": [...],
        "grabbed": bool}. `raw` is the pad's own calibration/raw, never a caller's path."""
        with self._lock:
            self._last_poll = time.monotonic()
            released, self._released = self._released, []
        raw = None
        raw_path = self._raw_path
        if raw_path:
            try:
                raw = [int(v) for v in _read(raw_path).split()] or None
            except ValueError:
                raw = None
        return {"raw": raw, "released": released, "grabbed": self.active()}

    def release(self):
        with self._life:
            self._release_locked()

    def _release_locked(self):
        if self._thread is not None:
            self._stop.set()
            self._thread.join(timeout=2 * POLL_S + 1)
            self._thread = None
        self.nodes = []
        self._raw_path = None

    def _run(self, fds, stop):
        pressed = set()
        expired = False
        try:
            while not stop.is_set():
                with self._lock:
                    idle = time.monotonic() - self._last_poll
                if idle > self._watchdog_s:
                    expired = True
                    return
                try:
                    ready, _, _ = select.select(fds, [], [], POLL_S)
                except (OSError, ValueError):
                    return
                for fd in ready:
                    if not self._read_events(fd, pressed):
                        return
        finally:
            for fd in fds:  # closing ungrabs
                try:
                    os.close(fd)
                except OSError:
                    pass
            if expired and self._on_expire is not None:
                self._on_expire()

    def _read_events(self, fd, pressed):
        """False when the node went away (pad unbound)."""
        try:
            data = os.read(fd, EVENT.size * 64)
        except BlockingIOError:
            return True
        except OSError:
            return False
        if not data:
            return False
        for offset in range(0, len(data) - EVENT.size + 1, EVENT.size):
            _, _, etype, code, value = EVENT.unpack_from(data, offset)
            if etype != EV_KEY:
                continue
            guide = (fd, BTN_MODE)
            if code == BTN_MODE:
                if value == 1:  # the face buttons already down join the chord
                    pressed.difference_update({k for k in pressed if k[0] == fd})
                    pressed.add(guide)
                elif value == 0:
                    pressed.discard(guide)
                continue
            if code not in BUTTONS:
                continue
            key = (fd, code)
            if value == 1:
                if guide not in pressed:
                    pressed.add(key)
            elif value == 0 and key in pressed:
                pressed.discard(key)
                with self._lock:
                    self._released.append(BUTTONS[code])
        return True


class Session:
    """The plugin's one calibration session: the grab, and whether the kernel holds an unsaved
    preview. Every CLI write is serialised, so a revert never interleaves with a save.

    An unsaved preview is reverted when the session ends without the page's own cancel: plugin
    unload (shutdown) and the grab's watchdog (a frozen or vanished page). A preview that failed
    part-way may have written some axes, so it counts as previewed too; a revert is harmless."""

    def __init__(self, grab_factory=PadGrab, cli=None):
        self._writes = threading.Lock()
        self._previewed = False
        # The CLI calls, injectable for the tests.
        self._cli = cli or {
            "preview": gamepad_preview,
            "save": gamepad_save,
            "revert": gamepad_revert,
            "reset": gamepad_reset,
        }
        self.grab = grab_factory(on_expire=self.revert_if_previewed)

    def preview(self, request):
        with self._writes:
            self._previewed = True
            return self._cli["preview"](request)

    def save(self, request):
        return self._write("save", request)

    def revert(self):
        return self._write("revert")

    def reset(self):
        return self._write("reset")

    def _write(self, name, *args):
        """save, revert and reset all leave the kernel on a known state: saved or defaults."""
        with self._writes:
            result = self._cli[name](*args)
            if "error" not in result:
                self._previewed = False
            return result

    def revert_if_previewed(self):
        if self._previewed:
            self.revert()

    def shutdown(self):
        self.grab.release()
        self.revert_if_previewed()
