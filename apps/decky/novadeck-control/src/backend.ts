import { call } from "@decky/api";
import type {
  Config,
  GamepadGrabResult,
  GamepadRequest,
  GamepadSample,
  GamepadStatus,
  GamepadWriteResult,
  InstalledGame,
  PanelCalibrateResult,
  PanelSaveResult,
  PanelStatus,
  PanelValueResult,
  PowerStatus,
  Tweaks,
} from "./types";

export const getConfig = () => call<[], Config>("get_config");
export const getInstalledGames = () => call<[], InstalledGame[]>("get_installed_games");
export const saveTweaks = (data: Tweaks) => call<[Tweaks], Tweaks>("save_tweaks", data);
export const getPowerStatus = () => call<[], PowerStatus>("get_power_status");
export const setCpuScheduler = (scheduler: string) => call<[string], PowerStatus>("set_cpu_scheduler", scheduler);
export const setFanCurve = (pwms: number[]) => call<[number[]], PowerStatus>("set_fan_curve", pwms);
export const resetFanCurve = (every: boolean) => call<[boolean], PowerStatus>("reset_fan_curve", every);
export const getPanelStatus = () => call<[], PanelStatus>("get_panel_status");
/** Blocks for the whole calibration run — ~1.5-3 s. Leaves the value live, unsaved. */
export const calibratePanel = () => call<[], PanelCalibrateResult>("calibrate_panel");
export const setPanel = (rate: number, value: number) => call<[number, number], PanelValueResult>("set_panel", rate, value);
export const savePanel = (rate: number) => call<[number], PanelSaveResult>("save_panel", rate);
export const revertPanel = (rate: number) => call<[number], PanelValueResult>("revert_panel", rate);
export const getGamepadStatus = () => call<[], GamepadStatus>("get_gamepad_status");
/** Writes the whole candidate to the kernel, persists nothing. */
export const gamepadPreview = (request: GamepadRequest) => call<[GamepadRequest], GamepadWriteResult>("gamepad_preview", request);
/** Writes the candidate and merges it into this unit's saved entry. */
export const gamepadSave = (request: GamepadRequest) => call<[GamepadRequest], GamepadWriteResult>("gamepad_save", request);
/** Drops unsaved writes: driver defaults, then this unit's saved values. */
export const gamepadRevert = () => call<[], GamepadWriteResult>("gamepad_revert");
/** Driver defaults; this unit's saved entry deleted. */
export const gamepadReset = () => call<[], GamepadWriteResult>("gamepad_reset");
/** Holds the pad away from Steam until gamepadRelease() or ~3 s without a gamepadSample(). */
export const gamepadGrab = (input: string) => call<[string], GamepadGrabResult>("gamepad_grab", input);
export const gamepadSample = () => call<[], GamepadSample>("gamepad_sample");
export const gamepadRelease = () => call<[], { released: boolean }>("gamepad_release");
