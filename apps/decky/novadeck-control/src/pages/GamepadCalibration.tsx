import { ConfirmModal, DialogButton, Focusable, showModal } from "@decky/ui";
import { useCallback, useEffect, useState } from "react";
import { gamepadReset, getGamepadStatus } from "../backend";
import { PadView } from "../components/PadView";
import { itemDone, itemName, useCalibrationWizard } from "../hooks/useCalibrationWizard";
import type { Run, Step } from "../hooks/useCalibrationWizard";
import { pageStyles } from "../pageStyles";
import type { GamepadDevice, GamepadStatus } from "../types";

/* The calibration page, opened from the Controller tab (Calibrate…): a full Steam page, because
   the wizard needs room to draw a stick's ring and a trigger's bar at a size you can aim at.

   Idle, it shows the pad and its state, Start, and Reset (behind a confirmation: it deletes this
   unit's saved calibration). Running, it is the wizard of useCalibrationWizard, driven by the
   pad's own A / B / Y while Steam is held off the pad; the touchscreen still reaches Steam, and
   leaving the page that way cancels the run. */

export const GAMEPAD_CALIBRATION_ROUTE = "/novadeck-control/gamepad-calibration";

function calibrated(device: GamepadDevice): boolean {
  return device.axes.every((axis) => device.saved[axis] !== undefined);
}

function instruction(step: Step, run: Run | null, item: number): { title: string; text: string; hint: string } {
  if (!run) return { title: "", text: "", hint: "" };
  const sticks = run.device.sticks.length > 0;
  const triggers = run.device.triggers.length > 0;
  const what = sticks && triggers ? "the sticks and triggers" : sticks ? "both sticks" : "both triggers";
  if (step === "center") return { title: "1/3 Center", text: `Let go of ${what}, then press A.`, hint: "A Start · B Cancel" };
  if (step === "sampling") return { title: "1/3 Center", text: "Keep them still…", hint: "B Cancel" };
  if (step === "closing") return { title: "", text: "Cancelling…", hint: "" };
  if (step === "reverting") return { title: "1/3 Center", text: "Undoing the test values…", hint: "" };
  if (step === "range" || step === "writing") {
    const part = run.items[item];
    const name = itemName(part);
    const next = item + 1 < run.items.length ? itemName(run.items[item + 1]).toLowerCase() : "test";
    const text = itemDone(run, part)
      ? `${name} done. Press A for the ${next}.`
      : part === "left" || part === "right"
        ? `Rotate the ${name.toLowerCase()} slowly around its edge until the ring is full, then press A.`
        : `Press the ${name.toLowerCase()} all the way and release it, then press A.`;
    return { title: `2/3 ${name} (${item + 1}/${run.items.length})`, text, hint: step === "writing" ? "Writing…" : "A Next · B Cancel" };
  }
  const checks: string[] = [];
  if (sticks) checks.push("Move the sticks: the dots should reach the ring and rest in the middle when you let go.");
  if (triggers) checks.push("Press the triggers: the bars should fill all the way and empty when you let go.");
  return { title: "3/3 Test", text: checks.join(" "), hint: step === "saving" ? "Saving…" : "A Save · Y Retry · B Cancel" };
}

/** The test step says what the code measured: rest noise wider than an axis' deadzone drifts. */
function noiseWarning(run: Run | null): string {
  if (!run) return "";
  const noisy = run.axes.filter((axis) => {
    const r = run.candidate[axis];
    const noise = run.noise[axis];
    return r && noise !== undefined && noise > r[r.length - 1];
  });
  if (!noisy.length) return "";
  return `At rest these moved more than their deadzone: ${noisy.map((a) => a.replace("_", " ")).join(", ")}.` +
    " If they drift, raise the stick deadzone in the Controller tab after saving.";
}

export function GamepadCalibrationPage() {
  const [status, setStatus] = useState<GamepadStatus | null>(null);
  const wizard = useCalibrationWizard();
  const device = status?.devices?.[0];

  const refresh = useCallback(async () => {
    try {
      setStatus(await getGamepadStatus());
    } catch (error) {
      setStatus({ error: String(error) });
    }
  }, []);
  useEffect(() => {
    void refresh();
  }, [refresh]);
  // A run that ended (saved, cancelled, failed) changed what is saved and current.
  useEffect(() => {
    if (wizard.step === "idle") void refresh();
  }, [wizard.step, refresh]);

  const reset = () =>
    showModal(
      <ConfirmModal
        strTitle="Reset calibration"
        strDescription="Removes this unit's saved calibration and puts the sticks and triggers back to their driver defaults."
        strOKButtonText="Reset"
        onOK={async () => {
          await gamepadReset();
          await refresh();
        }}
      />,
    );

  const running = wizard.step !== "idle";
  const { title, text, hint } = instruction(wizard.step, wizard.run, wizard.item);

  return (
    <div className="novadeck-calibration-page">
      <style>{pageStyles}</style>
      <h2>Calibrate Gamepad</h2>
      {!device && <p>{status?.error ?? (status ? "No calibratable gamepad on this device." : "Loading…")}</p>}
      {device && !running && (
        <>
          <p>
            {device.name || device.id}: {calibrated(device) ? "calibrated for this unit." : "not calibrated (driver defaults)."}
          </p>
          <p className="novadeck-calibration-note">
            While it runs, the gamepad drives only this page: A, B and Y answer it, and Steam sees nothing from the
            sticks and buttons until it ends.
          </p>
          <Focusable className="novadeck-calibration-actions" flow-children="row">
            <DialogButton onClick={() => void wizard.start(device)}>Start</DialogButton>
            <DialogButton onClick={reset}>Reset calibration</DialogButton>
          </Focusable>
        </>
      )}
      {running && wizard.run && (
        <>
          <h3>{title}</h3>
          <p>{text}</p>
          <PadView run={wizard.run} step={wizard.step} item={wizard.item} />
          {wizard.step === "test" && noiseWarning(wizard.run) && (
            <p className="novadeck-calibration-note">{noiseWarning(wizard.run)}</p>
          )}
          <p className="novadeck-calibration-hint">{hint}</p>
        </>
      )}
      {wizard.status && <p className="novadeck-calibration-status">{wizard.status}</p>}
    </div>
  );
}
