import type { AxisName, AxisRange } from "../types";

/* Stick and trigger calibration arithmetic for the calibration page.

   Ranges are the kernel helper's (kernel patch 0742), in the pad's raw units: a stick axis is
   [min, center, max, deadzone], a trigger [rest, full, deadzone] with `full` on either side of
   `rest`. mapStick()/mapTrigger() are the kernel's joypad_cal_apply(), so the live test, drawn
   from calibration/raw, shows exactly what the pad reports once the candidate is written.
   valid() is joypad_cal_valid(), as novadeck_gamepad.validate() is: the kernel refuses anything
   else with EINVAL. */

export const STICKS: AxisName[] = ["left_x", "left_y", "right_x", "right_y"];
export const TRIGGERS: AxisName[] = ["left_trigger", "right_trigger"];
/** novadeck_gamepad.VALUE_LIMIT: the kernel's int maths cannot overflow inside it. */
export const VALUE_LIMIT = 1 << 30;
/** The deadzone slider's range, in percent of an axis' shorter side. */
export const DEADZONE_MAX_PCT = 15;
/** A recorded edge is pulled in by this much, so a stick reaches full output without being
 *  forced against its gate, and a trigger without being squeezed to the last count. */
export const EDGE_PULL = 0.97;
/** A side (or trigger pull) shorter than this share of the current range was not really moved. */
export const MIN_TRAVEL = 0.5;

export const isTrigger = (axis: AxisName): boolean => TRIGGERS.includes(axis);

/** The axis values from calibration/raw, in `axes` order; null when they do not match up. */
export function rawByAxis(raw: number[] | null, axes: AxisName[]): Partial<Record<AxisName, number>> | null {
  if (!raw || raw.length !== axes.length) return null;
  const out: Partial<Record<AxisName, number>> = {};
  axes.forEach((axis, i) => {
    out[axis] = raw[i];
  });
  return out;
}

const shorterSide = (r: AxisRange): number => Math.min(r[1] - r[0], r[2] - r[1]);
const span = (axis: AxisName, r: AxisRange): number => (isTrigger(axis) ? Math.abs(r[1] - r[0]) : shorterSide(r));

/** Whether the kernel accepts `values` for `axis`. */
export function valid(axis: AxisName, values: AxisRange): boolean {
  const want = isTrigger(axis) ? 3 : 4;
  if (values.length !== want) return false;
  if (!values.every((v) => Number.isInteger(v) && Math.abs(v) <= VALUE_LIMIT)) return false;
  const deadzone = values[values.length - 1];
  if (deadzone < 0) return false;
  if (isTrigger(axis)) return values[0] !== values[1] && deadzone < Math.abs(values[1] - values[0]);
  return values[0] < values[1] && values[1] < values[2] && deadzone < shorterSide(values);
}

function scale(travel: number, deadzone: number, side: number): number {
  if (travel <= deadzone) return 0;
  if (travel >= side) return 1;
  return (travel - deadzone) / (side - deadzone);
}

/** A stick axis' output for `raw`, -1..1 (the kernel's -32767..32767). */
export function mapStick(r: AxisRange, raw: number): number {
  const d = raw - r[1];
  return d < 0 ? -scale(-d, r[3], r[1] - r[0]) : scale(d, r[3], r[2] - r[1]);
}

/** A trigger's output for `raw`, 0..1 (the kernel's 0..32767). */
export function mapTrigger(r: AxisRange, raw: number): number {
  const d = r[1] > r[0] ? raw - r[0] : r[0] - raw;
  return scale(d, r[2], Math.abs(r[1] - r[0]));
}

/** The deadzone as the slider shows it: percent of the shorter side (of the trigger's pull). */
export function deadzonePct(axis: AxisName, r: AxisRange): number {
  const side = span(axis, r);
  return side > 0 ? Math.round((100 * r[r.length - 1]) / side) : 0;
}

/** `r` with its deadzone set to `pct` percent of the shorter side, kept valid. */
export function withDeadzonePct(axis: AxisName, r: AxisRange, pct: number): AxisRange {
  const side = span(axis, r);
  const clamped = Math.min(Math.max(pct, 0), DEADZONE_MAX_PCT);
  const deadzone = Math.min(Math.max(Math.round((side * clamped) / 100), 0), Math.max(side - 1, 0));
  return [...r.slice(0, -1), deadzone];
}

/** A stick axis from the wizard: the averaged rest and the extremes reached; `current` is the
 *  range in use, whose deadzone is kept and whose span is the travel check. null when a side was
 *  not moved far enough. */
export function stickCandidate(center: number, lo: number, hi: number, current: AxisRange): AxisRange | null {
  const lowSide = center - lo;
  const highSide = hi - center;
  if (lowSide < (current[1] - current[0]) * MIN_TRAVEL || highSide < (current[2] - current[1]) * MIN_TRAVEL) return null;
  const r: AxisRange = [center - Math.trunc(lowSide * EDGE_PULL), center, center + Math.trunc(highSide * EDGE_PULL), 0];
  r[3] = Math.min(current[3], Math.max(shorterSide(r) - 1, 0));
  return valid("left_x", r) ? r : null;
}

/** A trigger from the wizard: the averaged rest and the furthest raw reached in the direction of
 *  `current`'s full press. null when it was not pulled far enough. */
export function triggerCandidate(rest: number, extreme: number, current: AxisRange): AxisRange | null {
  const direction = current[1] > current[0] ? 1 : -1;
  const pull = (extreme - rest) * direction;
  if (pull < Math.abs(current[1] - current[0]) * MIN_TRAVEL) return null;
  const r: AxisRange = [rest, rest + direction * Math.trunc(pull * EDGE_PULL), 0];
  r[2] = Math.min(current[2], Math.max(Math.abs(r[1] - r[0]) - 1, 0));
  return valid("left_trigger", r) ? r : null;
}
