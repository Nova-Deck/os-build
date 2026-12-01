import { isTrigger, mapTrigger } from "../lib/gamepadMath";
import { itemAxes, itemDone, SECTORS, STICK_AXES, stickPos } from "../hooks/useCalibrationWizard";
import type { Item, Run, Step } from "../hooks/useCalibrationWizard";
import type { AxisName, AxisRange } from "../types";

/* What the calibration page draws: a ring per stick, a bar per trigger.

   Range step: only the part being recorded is shown, large; its ring fills sector by sector as
   the stick sweeps past COVER_RADIUS, and its outline turns green once it is done. The dot is
   drawn through the CURRENT range, which is what the stick reaches today.
   Test step: every part, drawn through the CANDIDATE, which is what the pad reports now that it
   is written: a dot that does not reach the ring, or a bar that does not fill, is the test
   failing. */

const RING = 86;
const DONE = "#5fd38a";
const LINE = "rgba(255,255,255,0.35)";
const ACTIVE = "rgba(255,255,255,0.85)";
const DOT = "#5aa9ff";


function Stick({ run, item, ranges, recording }: {
  run: Run;
  item: Item;
  ranges: Partial<Record<AxisName, AxisRange>>;
  recording: boolean;
}) {
  const [x, y] = stickPos(run, item, ranges);
  const done = recording && itemDone(run, item);
  const covered = run.covered[item] ?? [];
  const size = RING * 2 + 24;
  const c = size / 2;
  const sectors = recording
    ? covered.map((on, i) => {
        const a0 = (i / SECTORS) * 2 * Math.PI;
        const a1 = ((i + 1) / SECTORS) * 2 * Math.PI;
        const p = (a: number) => `${c + RING * Math.cos(a)} ${c + RING * Math.sin(a)}`;
        return on ? <path key={i} d={`M ${p(a0)} A ${RING} ${RING} 0 0 1 ${p(a1)}`} stroke={DONE} strokeWidth={8} fill="none" /> : null;
      })
    : null;
  return (
    <svg width={size} height={size}>
      <circle cx={c} cy={c} r={RING} stroke={done ? DONE : recording ? ACTIVE : LINE} strokeWidth={2} fill="none" />
      {sectors}
      <line x1={c - 8} y1={c} x2={c + 8} y2={c} stroke={LINE} />
      <line x1={c} y1={c - 8} x2={c} y2={c + 8} stroke={LINE} />
      <circle cx={c + x * RING} cy={c + y * RING} r={9} fill={DOT} />
    </svg>
  );
}

function Trigger({ run, axis, ranges, recording }: {
  run: Run;
  axis: AxisName;
  ranges: Partial<Record<AxisName, AxisRange>>;
  recording: boolean;
}) {
  const r = ranges[axis];
  const raw = run.raw[axis];
  const value = r && raw !== undefined ? mapTrigger(r, raw) : 0;
  const done = recording && itemDone(run, axis as Item);
  return (
    <svg width={48} height={RING * 2 + 24}>
      <rect x={12} y={12} width={24} height={RING * 2} stroke={done ? DONE : recording ? ACTIVE : LINE} strokeWidth={2} fill="none" />
      <rect x={14} y={12 + RING * 2 * (1 - value)} width={20} height={RING * 2 * value} fill={DOT} />
    </svg>
  );
}

function Part({ run, item, ranges, recording }: {
  run: Run;
  item: Item;
  ranges: Partial<Record<AxisName, AxisRange>>;
  recording: boolean;
}) {
  const axes = itemAxes(item);
  return item in STICK_AXES || !isTrigger(axes[0])
    ? <Stick run={run} item={item} ranges={ranges} recording={recording} />
    : <Trigger run={run} axis={axes[0]} ranges={ranges} recording={recording} />;
}

export function PadView({ run, step, item }: { run: Run; step: Step; item: number }) {
  if (step === "range" || step === "writing") {
    const current = run.items[item];
    return (
      <div className="novadeck-pad-view">
        <Part run={run} item={current} ranges={run.current} recording />
      </div>
    );
  }
  if (step === "test" || step === "saving") {
    return (
      <div className="novadeck-pad-view">
        {run.items.map((part) => (
          <Part key={part} run={run} item={part} ranges={run.candidate} recording={false} />
        ))}
      </div>
    );
  }
  return (
    <div className="novadeck-pad-view">
      {run.items.map((part) => (
        <Part key={part} run={run} item={part} ranges={run.current} recording={false} />
      ))}
    </div>
  );
}
