# Plan: gamepad stick and trigger calibration

**Goal**: every MCU gamepad reports one fixed range (sticks -32767..32767, triggers 0..32767 on
ABS_Z/RZ), each unit can be calibrated in a minute from Steam's UI, and the result is re-applied at
every boot and hotplug.
**Source**: retroforge os-build, feature merged on its main at `1a4cd23`, taken at `f4dd4d5`
(2026-11-30). Their branch `feat/gamepad-calibration` is stale (tip `438a6f6` = plan doc only).
**Branch**: `feat/gamepad-calibration`, one commit per step.
**Complexity**: Medium-Large. Kernel (taken nearly as is), a small userspace tool (mirrors
panel-calibration), and our first full-screen Decky page.

## Verified before planning

| Fact | Evidence |
|---|---|
| Our `0745` `0750` `0775` `0776` `0790` `0791` `0795` `0796` are byte-identical to retroforge's pre-feature versions; `0755` differs only in its provenance line | `diff` against `b50b28e^` |
| Retroforge commits on these patches: `b50b28e` (0742 + fold-in), `550cdcb` `0e7e673` (no evdev fuzz), `b5c7b92` (retroid range 1100, dz 64, rest sampling), `0adb901` (Pocket Max trigger rest), `daca62f` (Pocket Max stick dz 64), `7b97466` (rsinput trigger rest, dz 64, Odin 3 +-980), `82279d8` (Odin 3 `&gamepad` label) | `git log b50b28e^..origin/main` |
| We do NOT carry `0760` Air X, `0762`/`0763`/`0764` RG55G1, `0797` digital triggers, `0799` rsinput resume. Our `0760` is the AYANEO pad (their `0761`), outside the feature | `ls kernel/patches` |
| Our `0792` (rsinput UART batch) exists only here; it touches `rsinput_rx` and must be regenerated on the new `0745` | `0792` hunk `@@ -386` |
| `0742` is free in our stack | `ls kernel/patches` |
| Odin 3 carries twelve `rsinput.*` cmdline params in `boot/boards.map`; RP6 and Nova carry axis-range / trigger-deadzone DT props | `boot/boards.map:40`, the two DTS |
| Our Odin 3 / RP6 / Nova DTS differ from retroforge's (82 / 12 / 34 diff lines): DT hunks are hand-applied | `diff` |
| Retroid and Pocket Max triggers move ABS_HAT2X/Y -> ABS_Z/RZ. Every board goes through InputPlumber: the Pocket Max by our `sm8250-pocket_max_mcu.yaml` (had the HAT2 rows), the others by the configs InputPlumber itself ships (`/usr/share/inputplumber/devices/50-retroid_pocket{5,_mini,_flip2}` -> `ret1`/`ret2`, triggers read from HAT2X/Y; `50-retroid_pocket{6,_nova}`, `50-ayn_odin{2,3}` -> `rsinput1`). Unmapped Z/RZ fall to InputPlumber's default translation (analog triggers) | `/usr/share/inputplumber` on a card (corrected 2026-12-01; first read only our overlay) |
| Air Y Pro triggers are digital (BTN_TL2/TR2): sticks-only calibration | `sm8250-air_y_pro_mcu.yaml` header |
| The panel calibration already has the shape we need: `novadeck_panel.py` + `panel-calibration` CLI, state `/var/lib/novadeck/panel-calibration.json` keyed by `/sys/devices/soc0/serial_number`, Decky backend subprocess wrapper `py_modules/novadeck_control/panel.py`; the novadeck-control backend runs as root (`"flags": ["root"]`) | those files |
| So retroforge's root D-Bus daemon (`retroforge-gamepadd`, `org.retroforge.Gamepad1`) is not needed | same |
| No plugin of ours registers a full-screen route yet (only `routerHook.addPatch` in novadeck-stores) | `grep addRoute apps/decky` |

## Phase 1 — Kernel

1. **joypad-cal + drivers.** Take from retroforge main: `0742`, `0745`, `0750`, `0755`, `0775`,
   `0776`, `0790`, `0791`, `0795`. Patch headers say `novadeck:` (provenance in the commit message
   only). Regenerate our `0792` on top. Skip every hunk for patches we don't carry.
2. **DT + boards.map.** Odin 3: drop the `rsinput.*` params from `boards.map`, add `joypad,axis-*`
   (+-980) to its DTS. RP6 / Nova: existing props -> `joypad,axis-*`. By hand against our DTS.
3. **InputPlumber.** `sm8250-pocket_max_mcu.yaml`: drop the HAT2X/Y trigger rows, fix the header.
4. **Docs + build.** `kernel/patches/README.md` entries; `make kernel` green; config check.
5. **HW gate** (one card per family): rsinput (Odin 2 / Portal, Odin 3), Pocket Max (+ Air Y Pro),
   a Retroid board if available. evtest + Steam's Test Device Inputs: sticks 0 at rest, +-32767 at
   the edge; triggers 0 at rest, 32767 full; rumble still works; `calibration/` sysfs present.

## Phase 2 — Userspace (mirrors novadeck_panel)

6. `rootfs/overlay/usr/lib/novadeck/novadeck_gamepad.py` + `gamepad-calibration` CLI: `status`,
   `apply [inputN]`, `set AXIS V... [--device ID] [--preview]`, `revert`, `reset`. State
   `/var/lib/novadeck/gamepad-calibration.json`, `{serial: {compatible: {axis: [...]}}}`, atomic
   write; `NOVADECK_GAMEPAD_*` env overrides for tests.
7. `70-novadeck-gamepad-calibration.rules` + `novadeck-gamepad-calibration@.service` (oneshot
   `apply inputN`, conditioned on the state file).
8. `tests/test-gamepad-calibration.sh` (ported without the daemon/D-Bus cases).

## Phase 3 — Decky (novadeck-control)

9. **QAM Controller tab**: state line, left/right stick deadzone sliders, **Calibrate…** (closes
   the QAM, navigates to the page), **Reset calibration**. Backend `gamepad.py` wraps the CLI like
   `panel.py`.
10. **Full-screen page** `/novadeck/gamepad-calibration` via `routerHook.addRoute`: Center ->
    Range (one stick ring / trigger bar at a time, full size) -> Test (both sticks + triggers, the
    mapped output, a TS port of the kernel mapping). A saves, Y retries, B cancels. Leaving the
    page any way cancels and reverts.
11. **Input grab**: while the wizard runs the backend holds `EVIOCGRAB` on the event node Steam
    reads (driver node on rsinput/retroid; InputPlumber's xbox-elite target on Pocket Max / Air Y
    Pro) and reads A/B/Y from it. Released at the end, on unload, on a timeout, and by the kernel
    if the process dies. Prove on HW first that Steam stops navigating on both paths.

## Status (2026-12-01)

Phases 1-3 committed on the branch; nothing pushed. Pocket Max HW-PASSED (see HW checks). Phase 3 as built: the QAM
Controller tab (state, Calibrate…, stick deadzone sliders), the page at
`/novadeck-control/gamepad-calibration` (Start, Reset behind a confirm, the wizard), backend
`gamepad.py` (`PadGrab` + `Session`). The grab waits for the face buttons to be up and refuses if
they stay down; an unsaved preview is reverted by the page, by the grab's watchdog and on unload.

## Open decisions (asked 2026-12-01)

- Wizard tuning: built as RECORD ONLY (each axis keeps its deadzone; rest noise above it is
  reported on the test step, not applied). The 3 % edge pull-in (`EDGE_PULL`) is kept. Unconfirmed.
- An RP5 / Mini / Flip 2 for the trigger check?

## HW checks

Pocket Max, dev card BUILD `20261201T084410Z` @ `780fa18`, 2026-12-01 — all PASSED:

1. The wizard ran and saved from the page, with the grab on InputPlumber's xbox-elite pad
   (InputPlumber EVIOCGRABs the driver node, so that is the path on every board).
2. Driver absinfo: sticks +-32767, triggers Z/RZ 0..32767; the Elite pad's Z/RZ ramp 0..255 analog
   (InputPlumber default translation), no trigger buttons.
3. Rumble through the Elite pad (-> `pwm-vibrator`).
4. The saved calibration is re-applied after a spi unbind/bind (new inputN, via udev) and after a
   reboot (~8.8 s, before the session).
5. Opened from the in-game QAM: the page comes up over the game, the game gets no input while the
   wizard runs and gets it back after; B returns to the game. The home (QAM) button reached the
   wizard as A (InputPlumber sends QuickAccess to an Xbox target as a Guide+A chord): fixed, a face
   button pressed with Guide is no longer a press; re-tested on HW.

Odin 3, same card, 2026-12-01 — PASSED: the DT `joypad,axis-*` (+-980) arrive and no `rsinput.*`
cmdline params remain; calibrated and saved from the page; Elite pad Z/RZ 0..255 analog; rumble through
the rsinput FF bridge to `qcom-hv-haptics` (its `poll HPWR_DISABLED failed after stopped play` comes
from 0780, untouched here); re-applied after a serdev unbind/bind and a reboot.

Owed: RP5 / Mini / Flip 2 triggers (the upstream `ret1`/`ret2` HAT2 rows go dead; Z/RZ take the same
default path as the Pocket Max). Nit: the apply unit runs twice per add (idempotent).

## Risks

| Risk | Level | Mitigation |
|---|---|---|
| Stick/trigger motion drives Steam navigation during the wizard | HIGH | Step 11 grab, HW-proved before building the page |
| RP5/Mini/Flip 2 triggers: upstream `ret1`/`ret2` read HAT2, the driver now sends Z/RZ | LOW | Same default translation as the HW-passed Pocket Max; check on one of them |
| `0792` (and `0791`) apply with fuzz / fail on the rewritten rsinput | LOW | Regenerate; reverse-apply check |
| Start-up rest sampling moves defaults on a far-off unit before calibration | LOW | Same as today's Pocket Max auto-centre; HW-passed on retroforge's boards |
