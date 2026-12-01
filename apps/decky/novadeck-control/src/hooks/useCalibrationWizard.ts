import { useCallback, useEffect, useRef, useState } from "react";
import { gamepadGrab, gamepadPreview, gamepadRelease, gamepadRevert, gamepadSample, gamepadSave } from "../backend";
import { isTrigger, mapStick, rawByAxis, stickCandidate, triggerCandidate, VALUE_LIMIT } from "../lib/gamepadMath";
import type { AxisName, AxisRange, GamepadButton, GamepadDevice } from "../types";

/* The calibration wizard, for the sticks and the analog triggers of one pad together:

     1. Center: let go; the rest is averaged over SAMPLE_MS.
     2. Range, one part at a time (left stick, right stick, left trigger, right trigger, those the
        pad has): rotate the stick around its edge until its ring is full, or press the trigger
        all the way. Only the part on screen records; A moves on once it is done.
     3. Test: the candidate is written with Preview; the page draws the pad's output from it.
        A saves, Y retries, B cancels (Revert).

   It RECORDS, it does not tune: each axis keeps the deadzone it had (the Controller tab's slider
   owns that). The rest noise measured in step 1 is only reported, on the test step, when it is
   larger than an axis' deadzone.

   Input: while it runs the backend holds the pad away from Steam (gamepad.py) and this polls
   gamepadSample() every POLL_MS for the raw sample and the released face buttons. The poll is
   also the backend's watchdog: stop polling and the pad is Steam's again within ~3 s. */

const POLL_MS = 33;
const SAMPLE_MS = 2000;
export const SECTORS = 24;
/** A sector of the ring counts as covered past this share of the current range. */
const COVER_RADIUS = 0.6;
export const STICK_AXES: Record<string, [AxisName, AxisName]> = {
  left: ["left_x", "left_y"],
  right: ["right_x", "right_y"],
};

/** "reverting" (Y on the test step) and "closing" (a cancel on its way out) are transitional:
 *  set synchronously before their first await, so a button queued behind them does nothing. */
export type Step = "idle" | "center" | "sampling" | "range" | "writing" | "test" | "saving" | "reverting" | "closing";
export type Item = "left" | "right" | "left_trigger" | "right_trigger";

export const itemAxes = (item: Item): AxisName[] => (item in STICK_AXES ? STICK_AXES[item] : [item as AxisName]);
export const itemName = (item: Item): string =>
  ({ left: "Left stick", right: "Right stick", left_trigger: "Left trigger", right_trigger: "Right trigger" })[item];

export interface Run {
  device: GamepadDevice;
  axes: AxisName[];
  items: Item[];
  current: Partial<Record<AxisName, AxisRange>>;
  raw: Partial<Record<AxisName, number>>;
  sampleStart: number;
  sum: Partial<Record<AxisName, number>>;
  count: number;
  low: Partial<Record<AxisName, number>>;
  high: Partial<Record<AxisName, number>>;
  rest: Partial<Record<AxisName, number>>;
  noise: Partial<Record<AxisName, number>>;
  covered: Record<string, boolean[]>;
  candidate: Partial<Record<AxisName, AxisRange>>;
  previewed: boolean;
}

function newRun(device: GamepadDevice): Run {
  const axes = [...device.sticks, ...device.triggers];
  const items: Item[] = [];
  if (axes.includes("left_x")) items.push("left");
  if (axes.includes("right_x")) items.push("right");
  if (axes.includes("left_trigger")) items.push("left_trigger");
  if (axes.includes("right_trigger")) items.push("right_trigger");
  return {
    device, axes, items, current: device.current, raw: {}, sampleStart: 0, sum: {}, count: 0,
    low: {}, high: {}, rest: {}, noise: {}, covered: {}, candidate: {}, previewed: false,
  };
}

function axisCandidate(run: Run, axis: AxisName): AxisRange | null {
  const cur = run.current[axis];
  const rest = run.rest[axis];
  if (!cur || rest === undefined) return null;
  if (isTrigger(axis)) {
    const extreme = (cur[1] > cur[0] ? run.high[axis] : run.low[axis]) ?? rest;
    return triggerCandidate(rest, extreme, cur);
  }
  return stickCandidate(rest, run.low[axis] ?? rest, run.high[axis] ?? rest, cur);
}

export function itemDone(run: Run, item: Item): boolean {
  if (!itemAxes(item).every((axis) => axisCandidate(run, axis) !== null)) return false;
  return item in STICK_AXES ? (run.covered[item] ?? []).every(Boolean) : true;
}

/** Where a stick sits in the CURRENT range, -1..1 per axis (y down). */
export function stickPos(run: Run, item: Item, ranges: Partial<Record<AxisName, AxisRange>>): [number, number] {
  const [ax, ay] = STICK_AXES[item];
  const rx = ranges[ax];
  const ry = ranges[ay];
  const x = rx && run.raw[ax] !== undefined ? mapStick(rx, run.raw[ax]!) : 0;
  const y = ry && run.raw[ay] !== undefined ? mapStick(ry, run.raw[ay]!) : 0;
  return [x, y];
}

export function useCalibrationWizard() {
  const [step, setStep] = useState<Step>("idle");
  const [item, setItem] = useState(0);
  const [status, setStatus] = useState("");
  const [, setTick] = useState(0);
  const run = useRef<Run | null>(null);
  const stepRef = useRef<Step>("idle");
  const itemRef = useRef(0);
  const timer = useRef<number | null>(null);
  const mounted = useRef(true);
  const starting = useRef(false);

  // Read through a function: the step changes across every await below, which TypeScript's
  // narrowing of a plain `stepRef.current` comparison does not know.
  const running = () => stepRef.current !== "idle" && stepRef.current !== "closing";
  const go = (next: Step) => {
    stepRef.current = next;
    setStep(next);
  };

  const stopLoop = () => {
    if (timer.current !== null) window.clearTimeout(timer.current);
    timer.current = null;
  };

  const finish = useCallback(async (message: string) => {
    stopLoop();
    go("idle");
    run.current = null;
    setStatus(message);
    try {
      await gamepadRelease();
    } catch (error) {
      // the backend's watchdog lets go on its own
    }
  }, []);

  /** Cleared only once the revert landed; a failed revert is also undone by the backend when the
   *  grab ends (gamepad.py Session). */
  const revertIfPreviewed = async () => {
    const r = run.current;
    if (!r?.previewed) return;
    const result = await gamepadRevert();
    if (!result.error) r.previewed = false;
  };

  const cancel = useCallback(async (message = "Calibration cancelled: nothing was changed.") => {
    if (!running()) return;
    go("closing");
    stopLoop();
    try {
      await revertIfPreviewed();
    } catch (error) {
      // the backend reverts an unsaved preview itself when the grab ends
    } finally {
      await finish(message);
    }
  }, [finish]);

  const beginSampling = (r: Run) => {
    r.sampleStart = Date.now();
    r.count = 0;
    for (const axis of r.axes) {
      r.sum[axis] = 0;
      r.low[axis] = VALUE_LIMIT;
      r.high[axis] = -VALUE_LIMIT;
    }
    go("sampling");
  };

  const beginRange = (r: Run) => {
    for (const axis of r.axes) {
      r.low[axis] = r.rest[axis];
      r.high[axis] = r.rest[axis];
    }
    for (const stick of Object.keys(STICK_AXES)) r.covered[stick] = new Array(SECTORS).fill(false);
    itemRef.current = 0;
    setItem(0);
    go("range");
  };

  const sample = (r: Run) => {
    r.count += 1;
    for (const axis of r.axes) {
      const v = r.raw[axis]!;
      r.sum[axis]! += v;
      r.low[axis] = Math.min(r.low[axis]!, v);
      r.high[axis] = Math.max(r.high[axis]!, v);
    }
    if (Date.now() - r.sampleStart < SAMPLE_MS || r.count === 0) return;
    for (const axis of r.axes) {
      const rest = Math.round(r.sum[axis]! / r.count);
      r.rest[axis] = rest;
      r.noise[axis] = Math.max(rest - r.low[axis]!, r.high[axis]! - rest);
    }
    beginRange(r);
  };

  const trackRange = (r: Run) => {
    const current = r.items[itemRef.current];
    for (const axis of itemAxes(current)) {
      r.low[axis] = Math.min(r.low[axis]!, r.raw[axis]!);
      r.high[axis] = Math.max(r.high[axis]!, r.raw[axis]!);
    }
    if (!(current in STICK_AXES)) return;
    const [x, y] = stickPos(r, current, r.current);
    if (Math.hypot(x, y) < COVER_RADIUS) return;
    const angle = (Math.atan2(y, x) + 2 * Math.PI) % (2 * Math.PI);
    r.covered[current][Math.floor((angle / (2 * Math.PI)) * SECTORS) % SECTORS] = true;
  };

  const writePreview = async (r: Run) => {
    const candidate: Partial<Record<AxisName, AxisRange>> = {};
    const short: string[] = [];
    for (const axis of r.axes) {
      const c = axisCandidate(r, axis);
      if (c) candidate[axis] = c;
      else short.push(axis.replace("_", " "));
    }
    if (short.length) {
      setStatus(`Not far enough: ${short.join(", ")}. Keep going, then press A.`);
      return;
    }
    r.candidate = candidate;
    go("writing");
    // A preview that fails can still have written some axes: count it as previewed either way.
    r.previewed = true;
    let error: string | undefined;
    try {
      error = (await gamepadPreview({ device: r.device.id, axes: candidate })).error;
    } catch (e) {
      error = String(e);
    }
    if (stepRef.current !== "writing") {
      // Cancelled while the write was in flight: it may have landed after the cancel's revert.
      await gamepadRevert().catch(() => undefined);
      return;
    }
    if (error) {
      await revertIfPreviewed().catch(() => undefined);
      if (stepRef.current !== "writing") return; // cancelled during the revert
      setStatus(`Could not write it: ${error}`);
      go("range");
      return;
    }
    r.previewed = true;
    setStatus("");
    go("test");
  };

  // B is ignored while this runs (onRelease): a cancel racing the save would say "nothing was
  // changed" about a calibration that was just saved.
  const save = async (r: Run) => {
    go("saving");
    let error: string | undefined;
    try {
      error = (await gamepadSave({ device: r.device.id, axes: r.candidate })).error;
    } catch (e) {
      error = String(e);
    }
    if (stepRef.current !== "saving") return;
    if (error) {
      setStatus(`Could not save it: ${error}`);
      go("test");
      return;
    }
    r.previewed = false;
    await finish("Calibration saved for this unit. It is re-applied at every boot.");
  };

  const retry = async (r: Run) => {
    go("reverting");
    await revertIfPreviewed().catch(() => undefined);
    if (stepRef.current !== "reverting") return;
    r.candidate = {};
    setStatus("");
    go("center");
  };

  const onRelease = (r: Run, button: GamepadButton) => {
    const s = stepRef.current;
    if (button === "b") {
      if (s !== "saving") void cancel();
      return;
    }
    if (s === "center" && button === "a") beginSampling(r);
    else if (s === "range" && button === "a") {
      const current = r.items[itemRef.current];
      if (!itemDone(r, current)) {
        setStatus(`Not far enough yet: keep going with the ${itemName(current).toLowerCase()}.`);
      } else if (itemRef.current + 1 < r.items.length) {
        setStatus("");
        itemRef.current += 1;
        setItem(itemRef.current);
      } else {
        void writePreview(r);
      }
    } else if (s === "test" && button === "a") void save(r);
    else if (s === "test" && button === "y") void retry(r);
  };

  const poll = useCallback(async () => {
    timer.current = null;
    const r = run.current;
    if (!r || !running()) return;
    try {
      const result = await gamepadSample();
      if (run.current !== r || !running()) return;
      if (!result.grabbed) {
        await cancel("The gamepad was released before the calibration finished: nothing was changed.");
        return;
      }
      const raw = rawByAxis(result.raw, r.device.axes);
      if (raw) {
        r.raw = raw;
        if (stepRef.current === "sampling") sample(r);
        else if (stepRef.current === "range") trackRange(r);
      }
      for (const button of result.released) {
        if (!running()) break;
        onRelease(r, button);
      }
      setTick((t) => t + 1);
    } catch (error) {
      // one missed poll; the next one catches up (the backend's watchdog allows ~3 s)
    }
    if (run.current === r && running()) timer.current = window.setTimeout(poll, POLL_MS);
  }, [cancel]);

  // `starting` refuses a second Start while the grab is in flight (it can take ~1.5 s waiting for
  // the buttons to be let go); `mounted` lets go of a grab that landed after the page closed.
  const start = useCallback(async (device: GamepadDevice) => {
    if (stepRef.current !== "idle" || starting.current) return;
    starting.current = true;
    let result;
    try {
      result = await gamepadGrab(device.input);
    } catch (error) {
      result = { error: String(error) };
    } finally {
      starting.current = false;
    }
    if (!mounted.current) {
      if (!result.error) await gamepadRelease().catch(() => undefined);
      return;
    }
    if (result.error) {
      setStatus(`Could not start: ${result.error}`);
      return;
    }
    run.current = newRun(device);
    setStatus("");
    go("center");
    timer.current = window.setTimeout(poll, POLL_MS);
  }, [poll]);

  // Leaving the page by any route (Back by touch, the Steam button once released, a toast)
  // cancels: what was previewed is reverted and the pad goes back to Steam.
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      void cancel();
    };
  }, [cancel]);

  return { step, item, status, run: run.current, start, cancel };
}
