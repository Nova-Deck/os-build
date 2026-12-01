# Plan: the shared Android container on Lepton 14 (Android 14)

**Goal**: the shared Android container (`novadeck-android`, Google Play + the apps installed from it)
runs on Valve's Lepton 14 guest (Android 14, SDK 34), and an existing Android 11 container moves to it
with its Google sign-in, installed apps and their data, never by a wipe.
**Branch**: `feat/lepton-14`, one commit per step.
**Complexity**: Medium-Large. Steps 1-3 are plumbing; steps 4-5 are unknowns until a 14 guest boots;
step 6 (the migration) is the real risk.

## Verified before planning (Odin 3, 2026-12-01)

| Fact | Evidence |
|---|---|
| Lepton 14 is a SEPARATE Steam app, `5181730` (build 25772118), in `steamapps/common/Lepton 14`; today's Lepton is `3029110` (build 25772114) in `steamapps/common/Lepton` | `appmanifest_5181730.acf`, `appmanifest_3029110.acf` |
| Same tool, v3.0.5; its `lepton` + `liblepton/` are byte-identical to `_reference/lepton-3.0.5`, so the 8 `patch_lepton` hunks fit unchanged. `toolmanifest.vdf` is the same (`compatmanager_layer_name lepton`) | `diff -rq` |
| Its guest: image `v3.0.3`, Android 14, SDK 34, `aosp_lepton_arm64_only-userdebug` (no Google apps). Only `sysbake` differs from the 11 tool | `images/version.txt`, `images/rootfs/system/build.prop` |
| **Both images are named `v3.0.3`.** The framework fix (`framework/lepton-<ver>`) and the props (`props-<ver>`) are keyed on that name only, and an existing fix is mounted with NO SDK check (only the build is SDK-gated). Pointed at Lepton 14 as is, the SDK-30 `services.jar` would be mounted into the 14 guest | `novadeck-android` `overlay_dirs`, `framework_wanted` |
| `novadeck-android` hard-codes `LEPTON_APPID=3029110` and `.../common/Lepton`; it already reads the guest SDK and picks the Play payload as `/usr/share/novadeck-android/sdk<N>/` (only `sdk30` ships), and generates props only for SDK 30 | `novadeck-android:46-48,84,333-359,597` |
| The Play payload is MindTheGapps 11 (`sdk: 30`) plus the Play Store APK read out of the MindTheGapps 14 zip | `packages/android-gapps/payload.pin` |
| The props present a Pixel 5 on Android 11 (`redfin:11/RQ3A.211001.001`, patch 2021-10-05) | `novadeck-android` `PROPS_FP` |
| Test container: Odin 3, signed in on `3029110`, `/data` 208 MB, the SDK-30 framework fix built on its first start | `~/.local/share/novadeck-android` |

## Steps

1. **Key the per-image state on the guest SDK too.** (done) `framework/lepton-<ver>-sdk<N>` and
   `props-<ver>-sdk<N>`; an existing un-suffixed `lepton-<ver>` was necessarily built for SDK 30 (the
   build is gated on the tools' API), so it is renamed once, never rebuilt. Offline test first.
2. **Pick the Lepton.** (done) Lepton 14 when it is installed AND this build carries a Play payload for its
   SDK; otherwise `3029110` (and the first Play start still installs `3029110`). Until step 3 ships a
   `sdk34` payload, nothing changes on any device.
3. **A Play payload for SDK 34** (done): MindTheGapps 14 arm64, sha256-pinned, staged as `sdk34/` (keyboard
   and pad layout as for `sdk30`).
4. **An Android 14 identity**: a certified Android 14 build fingerprint for the props; props generated
   per SDK. Measure what Google needs on HW before choosing.
5. **The framework fix on 14**: boot a stock 14 guest, see whether the touch keyboard (and the other
   apps the stripped services break) still crash; port `restore-services.py` / the tools' API only if so.
6. **The migration**: the first start that moves a container from SDK 30 to 34 tars `/data` to a
   backup first, keeps it until 14 has booted and settled, and restores it (back onto `3029110`) if
   the first 14 boot fails. A container already on 14 is never moved back.
7. **HW, on the Odin 3**: copy the current 208 MB `/data` to the host first (a safety copy outside the
   device). Then migrate, and check: still signed in; installed apps open with their data; Play
   installs and updates an app; keyboard and gamepads; the window shows under gamescope (0023); Valve's
   own Android titles untouched. Then restore the backup and migrate again, to prove repeatability and
   the rollback.

## Merge rule

From step 3 on, a device with Lepton 14 installed picks it (step 2) and so MIGRATES its container. The
branch does not merge before step 6's backup and restore exist and step 7 passed.

## Open questions

- Does Android 14 accept an 11 `/data` with Google's apps swapped underneath (same packages, same
  signing key: an in-place update)? Step 7 answers it.
- Does Google treat the new identity as a new device (Play Protect certification, sign-in prompt)?
- Does Lepton 14's `sysbake` / baked `/data` handling collide with an existing shared `/data`?
- Our `/usr/share/guestos/android` overlay (vendor Mesa built for the SDK-30 guest, the gfx props) is
  bind-mounted by Lepton's own code into EVERY guest, Lepton 14 included, for Valve's own titles too,
  already today. Step 5's stock 14 boot shows whether that Mesa works on Android 14.

## Risks

| Risk | Level | Mitigation |
|---|---|---|
| The 11 -> 14 `/data` upgrade loses the sign-in or app data | HIGH | Backup before the first 14 boot, automatic restore on failure, HW-proved twice before shipping |
| No way back: a 14 `/data` cannot be read by 11 | HIGH | Keep the backup until 14 settles; never pick `3029110` for a container already on 14 |
| The SDK-30 framework fix mounted into a 14 guest (shared `v3.0.3` name) | HIGH | Step 1 lands first |
| Google rejects the new identity | MEDIUM | Measure on HW (step 4); the sign-in survives in `/data` either way |
| MindTheGapps 14 misses a file the SDK-34 guest needs | MEDIUM | Same pin + verify pipeline as `sdk30`; HW sign-in |
