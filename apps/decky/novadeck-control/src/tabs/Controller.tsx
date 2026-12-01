import { Field, Navigation, PanelSection, PanelSectionRow } from "@decky/ui";
import { useEffect, useRef, useState } from "react";
import { gamepadSave, getGamepadStatus } from "../backend";
import { ButtonRow, SliderEdit } from "../components/widgets";
import { DEADZONE_MAX_PCT, deadzonePct, withDeadzonePct } from "../lib/gamepadMath";
import { GAMEPAD_CALIBRATION_ROUTE } from "../pages/GamepadCalibration";
import type { AxisName, AxisRange, GamepadDevice, GamepadStatus } from "../types";

/* The QAM half of the gamepad calibration: the pad's state, a deadzone per stick, and the way to
   the calibration page (the wizard needs a full page to draw on; the QAM is 300px wide).

   Only reversible controls live here, as the QAM is open over a running game: a deadzone is a
   slider you move back. Reset, which deletes this unit's calibration, is on the page.

   A deadzone slider saves both of its stick's axes 600 ms after it rests, in the pad's raw units,
   as a percent of each axis' shorter side. It writes from the CURRENT range, which is the saved
   calibration once there is one, the driver default before. */

const SAVE_DELAY_MS = 600;
const STICKS: Record<string, [AxisName, AxisName]> = { Left: ["left_x", "left_y"], Right: ["right_x", "right_y"] };

function calibrated(device: GamepadDevice): boolean {
  return device.axes.every((axis) => device.saved[axis] !== undefined);
}

export function Controller() {
  const [status, setStatus] = useState<GamepadStatus | null>(null);
  const [pct, setPct] = useState<Record<string, number>>({});
  const [message, setMessage] = useState<string | null>(null);
  const timers = useRef<Record<string, number>>({});

  const load = async () => {
    try {
      const next = await getGamepadStatus();
      setStatus(next);
      const pad = next.devices?.[0];
      if (!pad) return;
      const shown: Record<string, number> = {};
      for (const [stick, [ax]] of Object.entries(STICKS)) {
        const r = pad.current[ax];
        if (r) shown[stick] = deadzonePct(ax, r);
      }
      setPct(shown);
    } catch (error) {
      setStatus({ error: String(error) });
    }
  };
  useEffect(() => {
    void load();
    return () => Object.values(timers.current).forEach((t) => window.clearTimeout(t));
  }, []);

  const device = status?.devices?.[0];

  const saveDeadzone = (stick: string, value: number) => {
    setPct((current) => ({ ...current, [stick]: value }));
    window.clearTimeout(timers.current[stick]);
    timers.current[stick] = window.setTimeout(async () => {
      if (!device) return;
      const axes: Partial<Record<AxisName, AxisRange>> = {};
      for (const axis of STICKS[stick]) {
        const r = device.current[axis];
        if (r) axes[axis] = withDeadzonePct(axis, r, value);
      }
      const result = await gamepadSave({ device: device.id, axes });
      setMessage(result.error ? `Could not save the deadzone: ${result.error}` : null);
      await load();
    }, SAVE_DELAY_MS);
  };

  const openPage = () => {
    Navigation.CloseSideMenus();
    Navigation.Navigate(GAMEPAD_CALIBRATION_ROUTE);
  };

  if (!device) {
    return (
      <PanelSection title="Gamepad">
        <PanelSectionRow>
          <Field label={status?.error ?? (status ? "No calibratable gamepad on this device." : "Loading…")} />
        </PanelSectionRow>
      </PanelSection>
    );
  }

  return (
    <PanelSection title="Gamepad">
      <PanelSectionRow>
        <Field label={calibrated(device) ? "Gamepad calibrated" : "Gamepad not calibrated"}
          description="Saved for this unit and re-applied at every boot." />
      </PanelSectionRow>
      <ButtonRow
        label="Calibrate…"
        description="Opens the calibration page: center, then each stick and trigger, then a test."
        onClick={openPage}
      />
      {Object.keys(STICKS)
        .filter((stick) => device.sticks.includes(STICKS[stick][0]))
        .map((stick) => (
          <SliderEdit
            key={stick}
            label={`${stick} stick deadzone (%)`}
            value={pct[stick] ?? 0}
            min={0}
            max={DEADZONE_MAX_PCT}
            step={1}
            onChange={(value) => saveDeadzone(stick, value)}
          />
        ))}
      {message && (
        <PanelSectionRow>
          <Field label={message} />
        </PanelSectionRow>
      )}
    </PanelSection>
  );
}
