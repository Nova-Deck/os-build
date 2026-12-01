import { definePlugin, routerHook } from "@decky/api";
import { Content } from "./Content";
import { GAMEPAD_CALIBRATION_ROUTE, GamepadCalibrationPage } from "./pages/GamepadCalibration";

export default definePlugin(() => {
  // The calibration page is a full Steam page (the wizard does not fit the QAM), opened from the
  // Controller tab. Registered for the plugin's lifetime, removed when Decky unloads it.
  routerHook.addRoute(GAMEPAD_CALIBRATION_ROUTE, GamepadCalibrationPage);
  return {
  name: "NovaDeck Control",
  content: <Content />,
  icon: (
    <svg
      xmlns="http://www.w3.org/2000/svg"
      width="24"
      height="24"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="2"
      strokeLinecap="round"
      strokeLinejoin="round"
    >
      <line x1="4" y1="21" x2="4" y2="14" />
      <line x1="4" y1="10" x2="4" y2="3" />
      <line x1="12" y1="21" x2="12" y2="12" />
      <line x1="12" y1="8" x2="12" y2="3" />
      <line x1="20" y1="21" x2="20" y2="16" />
      <line x1="20" y1="12" x2="20" y2="3" />
      <line x1="1" y1="14" x2="7" y2="14" />
      <line x1="9" y1="8" x2="15" y2="8" />
      <line x1="17" y1="16" x2="23" y2="16" />
    </svg>
  ),
  alwaysRender: true,
  onDismount() {
    routerHook.removeRoute(GAMEPAD_CALIBRATION_ROUTE);
  },
  };
});
