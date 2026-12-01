export interface GameTweaks {
  enabled?: boolean;
  /** Display name CACHED at write time, so the entry stays readable after the game is
   *  uninstalled. Names are otherwise resolved from Steam's appmanifest_<appid>.acf, which is
   *  deleted along with the game — leaving the dropdown showing a bare "App 35700" for settings
   *  that are still live and will re-apply on reinstall. Purely cosmetic: never read by the
   *  enforcers, and safe to be stale or absent (a renamed game keeps its old label until its
   *  next edit, which is better than showing a number). */
  name?: string;
  nice?: number;
  cores?: string;
  wineTopology?: boolean;
  gamescopeNice?: number;
  gamescopeCores?: string;
  /** Modifier on `cores`: narrow the selection to exactly ONE cpu (the fastest of those
   *  chosen, ties by lowest cpu number). Meaningful on its own, where it narrows all online
   *  cpus. Never applied to gamescopeCores. */
  singleCore?: boolean;
  /** Per-game only — the system-wide scheduler is PowerStatus.cpuScheduler, not a tweak. */
  scheduler?: string;
  fexProfile?: string;
  /** Per-game only. true/false force gamescope's AutoHDR on/off while this game runs; absent
   *  follows what the session started gamescope with. Acted on only on an HDR panel. */
  autoHdr?: boolean;
  /** EXPLICIT overrides only — an entry pins that thunk at FEX's highest config priority,
   *  over Valve's per-title curation. "As shipped" is NO entry, never `false`. */
  thunks?: Record<string, boolean>;
  env?: Record<string, string | null>;
  [key: string]: any;
}

export interface Tweaks {
  /** Only the gamescope* keys act here; every other setting is per game. */
  global: GameTweaks;
  games: Record<string, GameTweaks>;
}

export interface PowerStatus {
  /** The profile in force, by UI label. Selected in Steam's own Performance panel (globally or
   *  per game), never here — the fan curve below belongs to it. */
  profile: string;
  /** Empty or ["none"] alone on a device without sched_ext — hide the control then. */
  cpuSchedulers: string[];
  /** The system-wide choice. */
  cpuScheduler: string;
  /** What is loaded now; differs from cpuScheduler only under a per-game override. */
  activeCpuScheduler: string;
  /** PWM per stop, for `profile`. Same length as fanCurveStops. */
  fanCurve: number[];
  /** The temperatures fanCurve is sampled at. Empty on a powerd too old to serve it. */
  fanCurveStops: number[];
  fanCurveMinPwm: number;
  fanCurveMaxPwm: number;
  /** False while the profile is still on its factory curve — gates the Reset button. */
  fanCurveCustom: boolean;
  fanPwm: number;
  fanRpm: number;
  temperature: number;
  error: string;
}

export interface InstalledGame {
  appid: string;
  name: string;
  nonSteam?: boolean;
}

export interface GameRef {
  appid: string;
  name: string;
}

export interface Config {
  tweaks: Tweaks;
  fexProfiles: Record<string, string>;
  /** Thunk names from the base FEX config's ThunksDB — the namespace the UI may offer.
   *  game-launch ignores any name not in the base, so there is nothing else worth listing. */
  fexThunks: string[];
  power: PowerStatus;
  osVersion: string;
  /** The board declares an HDR panel (device-env NOVADECK_PANEL_HDR_NITS > 0) — gates AutoHDR. */
  hdrPanel?: boolean;
  /** Some input device has a calibration/ group (kernel patch 0742) — gates the Controller tab. */
  gamepad?: boolean;
  installedGames?: InstalledGame[];
  game?: GameRef | null;
}

export interface PanelStatus {
  /** True when the panel driver exposes frame_len_* trim knobs — gates the Calibrate button.
   *  The measured rate itself is served on every board (it only needs /dev/dri vblanks). */
  supported: boolean;
  serial: string;
  /** The calibratable nominal rates, e.g. [60, 120]. Empty when unsupported. */
  rates: number[];
  /** Live knob values by rate ("120" -> 76). */
  current: Record<string, number>;
  /** Persisted per-THIS-unit values by rate — what the boot re-apply writes. */
  saved: Record<string, number>;
  /** The driver defaults by rate, recorded at boot before any saved value was applied. */
  defaults: Record<string, number>;
  /** The real scanout rate from vblank timestamps, null when it could not be measured. */
  measuredHz: number | null;
  /** Which nominal rate measuredHz is attributed to, null when none is close enough. */
  nominalHz: number | null;
  measureError?: string;
  error?: string;
}

export interface PanelCalibrateResult {
  rate?: number;
  value?: number;
  startValue?: number;
  startHz?: number;
  endHz?: number;
  error?: string;
}

export interface PanelValueResult {
  rate?: number;
  value?: number;
  error?: string;
}

export interface PanelSaveResult {
  rate?: number;
  /** The persisted value, null when it equals the driver default (the entry is cleared). */
  saved?: number | null;
  error?: string;
}

export interface DropdownChoice {
  data: any;
  label: string;
}

/** A stick axis is [min, center, max, deadzone], a trigger [rest, full, deadzone], in the pad's
 *  raw units (kernel patch 0742, rootfs/overlay/usr/lib/novadeck/novadeck_gamepad.py). */
export type AxisRange = number[];
export type AxisName = "left_x" | "left_y" | "right_x" | "right_y" | "left_trigger" | "right_trigger";

export interface GamepadDevice {
  id: string;
  name: string;
  input: string;
  path: string;
  axes: AxisName[];
  sticks: AxisName[];
  triggers: AxisName[];
  current: Partial<Record<AxisName, AxisRange>>;
  saved: Partial<Record<AxisName, AxisRange>>;
}

export interface GamepadStatus {
  serial?: string;
  devices?: GamepadDevice[];
  error?: string;
}

export interface GamepadRequest {
  device: string;
  axes: Partial<Record<AxisName, AxisRange>>;
}

export interface GamepadWriteResult {
  device?: string;
  applied?: Partial<Record<AxisName, AxisRange>>;
  saved?: Partial<Record<AxisName, AxisRange>>;
  error?: string;
}

export interface GamepadGrabResult {
  grabbed?: string[];
  error?: string;
}

export type GamepadButton = "a" | "b" | "y";

export interface GamepadSample {
  /** calibration/raw, in the device's axes order; null when unreadable (pad unbound). */
  raw: number[] | null;
  released: GamepadButton[];
  /** False once the backend let go (watchdog, node gone). */
  grabbed: boolean;
}
