#!/usr/bin/env bash
# Offline check for powerd's CPU-scheduler decision logic (rootfs/overlay/usr/bin/novadeck-powerd).
#
#   tests/test-cpu-scheduler.sh
#
# WHY THIS EXISTS. Both paths covered here failed SILENTLY in the field on 2026-08-27, and
# neither failure produced a log line or a nonzero exit anywhere:
#
#   1. scheduler_live is powerd's BELIEF about what is loaded, and nothing re-derived it. When
#      sched_ext ejected scx_lavd on its own (`disabled (runtime error)`), powerd kept reporting
#      ActiveCpuScheduler=lavd for a system that was back on stock EEVDF, and apply_scheduler()'s
#      "already there" guard compared against that stale belief and did nothing.
#
#   2. The per-game `scheduler` tweak is re-read from a fresh /proc walk every 3s, and that walk
#      answers "no game" for any tick where the tagged set comes back empty. Absent means "no
#      opinion", which falls back to the persisted choice — so with the documented setup of
#      persisted "none" + a per-game "lavd" tweak, ONE missed tick stops scx.service and the next
#      one starts it again, cycling the system CPU scheduler under a running game. Nothing
#      upstream damps that: apply_scheduler() clears the unit's rate limit on every start.
#
# Both are decision logic over in-memory state, so they test cleanly with the unit calls stubbed.
#
# NOT covered here: whether scx_lavd actually attaches, and the D-Bus surface itself — those need
# a device and a bus. The property handler is a thin read of scheduler_live, which IS checked here.
#
# Runs on the host with no root and no device.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
POWERD="$ROOT/rootfs/overlay/usr/bin/novadeck-powerd"

[[ -f $POWERD ]] || { echo "novadeck-powerd missing: $POWERD" >&2; exit 1; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# Loading novadeck-powerd as a module writes a __pycache__ into rootfs/overlay/usr/bin, which the
# assembler copies into the rootfs verbatim. Keep the bytecode in the sandbox. See test-perf.sh.
export PYTHONPYCACHEPREFIX="$TMP/pycache"

python3 - "$POWERD" "$ROOT" <<'PYEOF'
import importlib.machinery
import importlib.util
import os
import sys

powerd_path, root = sys.argv[1], sys.argv[2]

# novadeck-powerd does `sys.path.insert(0, "/usr/lib/novadeck"); import novadeck_perf` at module
# scope. That path does not exist on the host, so point at the repo's copy first.
sys.path.insert(0, os.path.join(root, "rootfs/overlay/usr/lib/novadeck"))
spec = importlib.util.spec_from_loader(
    "powerd", importlib.machinery.SourceFileLoader("powerd", powerd_path))
pd = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pd)

results = []
def check(name, got, want):
    results.append(("PASS" if got == want else f"FAIL (got {got!r}, want {want!r})", name))


class FakeProc:
    returncode = 0
    stdout = ""


# __init__ globs sysfs and writes pwm1, so build the object without it. What stays real is
# exactly what this suite is about: reconcile_scheduler_live, apply_scheduler's guard, and
# apply_scheduler_tweak's override bookkeeping.
def fresh(unit_active=False, cpu_scheduler="none", scheduler_live="none"):
    obj = pd.NovadeckPower.__new__(pd.NovadeckPower)
    obj.cpu_scheduler = cpu_scheduler
    obj.scheduler_live = scheduler_live
    obj.scheduler_override = None
    obj.scheduler_drop_seen = False
    obj.connection = None
    obj.unit_active = unit_active
    obj.calls = []
    obj.available_cpu_schedulers = lambda: ["none", "lavd"]
    obj.scx_unit_active = lambda: obj.unit_active
    obj.reset_scx_failure = lambda: None

    def systemctl(*args, **kwargs):
        obj.calls.append(args[0])
        if args[0] == "start":
            obj.unit_active = True
        elif args[0] == "stop":
            obj.unit_active = False
        return FakeProc()

    obj.systemctl = systemctl
    return obj


# ------------------------------------------------- reconcile_scheduler_live (the stale belief) ---
# The exact field failure: we think lavd is loaded, the kernel ejected it and scx_lavd exited, so
# the unit is gone. ActiveCpuScheduler must stop claiming lavd.
o = fresh(unit_active=False, scheduler_live="lavd")
check("ejected scheduler is noticed", o.reconcile_scheduler_live(), True)
check("  ...and scheduler_live drops to none", o.scheduler_live, "none")

# A live unit must NOT be reconciled away — scx_lavd re-attaches in-process across most
# ejections, so the unit surviving is the normal case and there is nothing to correct.
o = fresh(unit_active=True, scheduler_live="lavd")
check("live unit is left alone", o.reconcile_scheduler_live(), False)
check("  ...and scheduler_live stays lavd", o.scheduler_live, "lavd")

# The other direction: somebody started the unit by hand. Adopt it rather than lying the other way.
o = fresh(unit_active=True, scheduler_live="none")
check("hand-started unit is adopted", o.reconcile_scheduler_live(), True)
check("  ...and scheduler_live becomes lavd", o.scheduler_live, "lavd")

# No scx on the image at all: there is nothing to reconcile against and no second choice to
# report. Must not touch scheduler_live or shell out.
o = fresh(unit_active=False, scheduler_live="none")
o.available_cpu_schedulers = lambda: ["none"]
o.scx_unit_active = lambda: (_ for _ in ()).throw(AssertionError("must not probe the unit"))
check("no scx installed: nothing to reconcile", o.reconcile_scheduler_live(), False)

# ------------------------------------------------------------- apply_scheduler's guard is honest ---
# The guard is the only thing between a caller and a redundant unit cycle, so it has to compare
# against reality. Belief says lavd, the unit is dead: asking for lavd must actually start it.
o = fresh(unit_active=False, scheduler_live="lavd")
o.apply_scheduler("lavd")
check("apply past a stale belief restarts the unit", o.calls, ["start"])
check("  ...and scheduler_live ends up lavd", o.scheduler_live, "lavd")

# Genuinely already there: no unit call at all.
o = fresh(unit_active=True, scheduler_live="lavd")
o.apply_scheduler("lavd")
check("apply when truly live is a no-op", o.calls, [])

# ------------------------------------------------------- apply_scheduler_tweak (the churn guard) ---
# Persisted "none" + a per-game "lavd" tweak is the documented opt-in shape, and the one that
# churns. A tweak arriving is applied on the tick it is seen.
o = fresh(unit_active=False, cpu_scheduler="none")
o.apply_scheduler_tweak({"scheduler": "lavd"})
check("arriving tweak starts scx at once", o.calls, ["start"])
check("  ...and is recorded as the override", o.scheduler_override, "lavd")

# THE REGRESSION. One tick with the tweak missing is a missed /proc walk, not a game exit. It must
# not touch the unit.
o.apply_scheduler_tweak({})
check("one absent tick does NOT cycle the scheduler", o.calls, ["start"])
check("  ...and the override is still held", o.scheduler_override, "lavd")

# The game really did exit: the second consecutive absence is believed.
o.apply_scheduler_tweak({})
check("two absent ticks revert to the persisted choice", o.calls, ["start", "stop"])
check("  ...and the override is dropped", o.scheduler_override, None)

# A flicker — present, absent, present — must produce NO unit traffic beyond the initial start.
# This is the whole point: the scheduler swap costs a visible hitch under a running game.
o = fresh(unit_active=False, cpu_scheduler="none")
o.apply_scheduler_tweak({"scheduler": "lavd"})
o.apply_scheduler_tweak({})
o.apply_scheduler_tweak({"scheduler": "lavd"})
check("flicker causes no extra unit traffic", o.calls, ["start"])
check("  ...and the override survives it", o.scheduler_override, "lavd")

# Only the DROP is debounced. A tweak changing to a different scheduler is a real decision and is
# applied on the tick it is seen.
o = fresh(unit_active=True, cpu_scheduler="none", scheduler_live="lavd")
o.scheduler_override = "lavd"
o.apply_scheduler_tweak({"scheduler": "none"})
check("changed tweak is applied immediately", o.calls, ["stop"])
check("  ...and the override follows it", o.scheduler_override, "none")

# A device whose persisted choice IS lavd never churns on a flicker, because the fallback target
# equals the override. Guards the claim that only persisted-none is exposed.
o = fresh(unit_active=True, cpu_scheduler="lavd", scheduler_live="lavd")
o.apply_scheduler_tweak({"scheduler": "lavd"})
o.apply_scheduler_tweak({})
o.apply_scheduler_tweak({})
check("persisted lavd never cycles on a flicker", o.calls, [])

# A tweak naming a scheduler the image does not ship is no opinion, not a crash — and it must go
# through the same debounce rather than cycling the unit on arrival.
o = fresh(unit_active=False, cpu_scheduler="none")
o.apply_scheduler_tweak({"scheduler": "bogus"})
check("unknown scheduler name is ignored", o.calls, [])
check("  ...and sets no override", o.scheduler_override, None)

# ------------------------------------------------- scx_unit_active (asks without loading) ---
# perf_tick asks every 3 s. `systemctl is-active` LOADS an unloaded unit, and an inactive
# scx.service is unloaded, so the old probe made systemd load + garbage-collect it every tick:
# 14 identical PropertiesChanged on its default dependencies per tick, ~280 a minute on the system
# bus. The probe must only ever LOOK: GetUnit, then read ActiveState, never LoadUnit.
import types
import gi
gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib


class FakeBus:
    def __init__(self, loaded, state="inactive", fail=None):
        self.loaded, self.state, self.fail, self.calls = loaded, state, fail, []

    def call_sync(self, name, path, iface, method, params, reply_type, flags, timeout, cancellable):
        self.calls.append(method)
        if self.fail:
            raise Gio.DBusError.new_for_dbus_error(self.fail, "boom")
        if method == "GetUnit":
            if not self.loaded:
                raise Gio.DBusError.new_for_dbus_error(
                    "org.freedesktop.systemd1.NoSuchUnit", "Unit scx.service not loaded.")
            return GLib.Variant("(o)", ("/org/freedesktop/systemd1/unit/scx_2eservice",))
        if method == "Get":
            return GLib.Variant("(v)", (GLib.Variant("s", self.state),))
        raise AssertionError(f"unexpected systemd call {method}")


def probe(bus):
    pd.GLib = GLib
    pd.Gio = types.SimpleNamespace(
        bus_get_sync=lambda *a: bus, BusType=Gio.BusType,
        DBusCallFlags=Gio.DBusCallFlags, DBusError=Gio.DBusError)
    obj = pd.NovadeckPower.__new__(pd.NovadeckPower)
    return obj.scx_unit_active()


b = FakeBus(loaded=False)
check("unloaded unit reads inactive", probe(b), False)
check("  ...asked with GetUnit only, nothing loaded", b.calls, ["GetUnit"])
b = FakeBus(loaded=True, state="active")
check("loaded active unit reads active", probe(b), True)
check("  ...GetUnit then ActiveState", b.calls, ["GetUnit", "Get"])
b = FakeBus(loaded=True, state="inactive")
check("loaded inactive unit reads inactive", probe(b), False)
b = FakeBus(loaded=True, state="activating")
check("activating is not active (same as is-active)", probe(b), False)
b = FakeBus(loaded=True, fail="org.freedesktop.DBus.Error.NoReply")
check("a failed query reads inactive, never raises", probe(b), False)

# ----------------------------------------------------------------------------------- report ---
failed = [n for s, n in results if s != "PASS"]
for status, name in results:
    print(f"{status} {name}")
print(f"\ntest-cpu-scheduler: {len(results) - len(failed)} passed, {len(failed)} failed")
sys.exit(1 if failed else 0)
PYEOF
