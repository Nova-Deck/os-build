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
5. **The framework fix on 14** (done, `cbd74e6` + `a81c433`): boot a stock 14 guest, see whether the touch keyboard (and the other
   apps the stripped services break) still crash; port `restore-services.py` / the tools' API only if so.
6. **The migration** (done, `00cd01d`, HW owed): the first start that moves a container from SDK 30 to 34 tars `/data` to a
   backup first, keeps it until 14 has booted and settled, and restores it (back onto `3029110`) if
   the first 14 boot fails. A container already on 14 is never moved back.
7. **HW, on the Odin 3**: copy the current 208 MB `/data` to the host first (a safety copy outside the
   device). Then migrate, and check: still signed in; installed apps open with their data; Play
   installs and updates an app; keyboard and gamepads; the window shows under gamescope (0023); Valve's
   own Android titles untouched. Then restore the backup and migrate again, to prove repeatability and
   the rollback.

## HW run 1 (Odin 3, 2026-12-01, dev card + branch @ 5dc233e + gamescope 0023 with the slice match)

The real container MIGRATED: Android 14 booted over the Android 11 `/data` in ~25 s, `data-sdk` = 34,
the Google account (1) and the installed app survived, Play services / Play Store kept their
self-updated `/data/app` copies (gms 26.45.31, vending 54.4.11). Backups on the host:
`work/android-backup/odin3-novadeck-android-20261201T104549Z.tar` (before, Android 11) and
`...-after-14-20261201T111704Z.tar` (after). Not usable yet, three blockers:

1. **Play services crash-loops** (60 times): `CrossProfileApps.getTargetUserProfiles()` on null --
   Lepton strips CrossProfileAppsService on 14 too. Step 5 answered: the framework fix IS needed on
   14 (restore-services.py already lists CrossProfileAppsService; the tools/api are SDK-30 only).
2. **No DNS**: Android 14 reads its Ethernet config from
   `/data/misc/apexdata/com.android.tethering/misc/ethernet/ipconfig.txt` (172.17.0.2 / DNS
   172.17.0.1, stale), while Lepton regenerates only the legacy `/data/misc/ethernet/ipconfig.txt`
   (host IP, here 192.168.1.187). pasta forwards DNS only for 192.168.1.1, so every query times
   out; IP itself works. Fix: also bind the generated file at the apexdata path (ours, SDK > 30).
3. **Density**: `ro.sf.lcd_density=320` rides in the SDK-30 props overlay only, so the 14 guest
   is at Lepton's 180 dpi ("everything is very small"). Split it out of the identity props.

Also seen, not blocking: `android.hardware.atrace@1.0-service` aborts (no tracefs in the guest).

### Fixes since run 1 (offline-tested, not yet on HW)

- `276028f` density: 320 dpi for every guest; the Pixel 5 identity stays SDK-30-only.
- `2172814` DNS: the generated `ipconfig.txt` is also bound over the tethering module's copy (SDK > 30,
  ours only). The stale copy comes from Lepton 14's own bake (`sysbake/`): `baking.sh` strips only the
  legacy path. A Lepton 14 bug for every title, not only ours -- worth reporting upstream.
- Framework fix on 14 (step 5), NOT done: Valve's Android 14 patch
  (`image-14/.../base-patches-34/frameworks/base/0013-lepton-disable-many-more-services.patch`)
  comments services out at compile time. Stripped on 14 and relevant: CrossProfileApps (the GMS crash),
  Auth, HardwarePropertiesManager, LocaleManager (13+ per-app language), People. NOT stripped on 14:
  Clipboard, RestrictionsManager, Biometric (Nsd left SystemServer in 13+). So restore-services.py needs
  a 14 variant with its own anchor and list, and compile-odex.sh a 14 variant (no ethernet-service.jar
  on 14; the boot image, BCP and the baked dalvik-cache apex jars differ). Needs from the Odin 3,
  read-only: Lepton 14's `services.jar`, `/init.environ.rc`, the bake's `dalvik-cache/arm64` listing.

## HW run 2 (Odin 3, 2026-12-01) and what it fixed

- `a81c433` the framework fix's guest ART aborted ("BOOTCLASSPATH and DEX2OATBOOTCLASSPATH must not
  be empty"): ART 14 needs DEX2OATBOOTCLASSPATH. With it the 14 fix built in ~27 s and its services
  (crossprofileapps, auth, locale, people) came up. DNS, density 320 and the keyboard confirmed.
- `1d2ed71` every start after the first on 14 died in Lepton's `rm -rf .../media/0`: Android 14
  leaves /data/media at 0550. start_android restores the owner's write bit before each start.
- `b568f83` the black screen was Android's own 60 s timeout + screensaver (the guest is on
  "battery"); now off, and Android is woken on start and before an app comes forward.
- `00cd01d` Play services still crash-looped ("Cannot access properties for user 0"): the migrated
  users/0.xml lacked `<userProperties/>` and FLAG_MAIN because Android 14 skipped its user upgrade --
  Lepton 14's bake (the /data overlay's LOWER dir) brought a userlist.xml at 14's version that hid
  11's. Step 6 is now: room check, tar backup, flatten the old bake into the container's layer
  (`android-flatten-data`), boot; undo on a failed first boot (`migrate.failed`); backup dropped at
  the next start; `novadeck-android rollback`.

Run 3: restore the Android 11 backup on the Odin 3, deploy, launch -- the full migration.

## HW run 3 (Odin 3, 2026-12-01) -- PASSED

From the restored Android 11 container (host backup), branch @ `bdbb002`: the move flattened the 11
bake in (0.15 s), Android 14 booted over it and RAN its user upgrade (user 0 flags 19475 with MAIN,
UserProperties present), the framework fix built (~100 s) and Android restarted onto it. Play
services: 0 crashes. DNS, density 320, screen awake. The user is in Google Play with their account,
on Android 14, unaided. The backup machinery was dropped before this run (user: "either it works or
it doesnt; and a backup a user can't reuse is lost Mb anyway").

Still owed: installing + updating an app from Play, keyboard + gamepads in an app, Play Protect
certification state (step 4: no Android 14 identity props yet -- the guest is Lepton's userdebug
test-keys build), the 0023 commit + relock of both locks, and a decision on CONFIG_USERFAULTFD.

## HW run 4: the OTA migration (Odin 3, 2026-12-01) -- PASSED

A v1.0.3 dev card (`dc9a409`, BUILD 20261201T133947Z): Play set up the normal way (Lepton 11
installed by the tile), signed in, a game installed (Subway Surfers), Lepton 14 NOT installed.
Then the bundle `novadeck-20261201T141914Z` (`51130f0`, dev, signature verified with the shipped
system.conf) by rauc into slot B, mark-good. First Play start, unaided:
Lepton 14 downloaded through Steam (~2.5 min) -> move (flatten) -> Android 14 first boot (~28 s,
user upgraded: MAIN flag) -> framework fix built (~33 s) -> restart onto it. Result: SDK 34,
Pixel 8 identity, density 320, the Google account and the game kept, 0 crashes, DNS, screen awake,
keyboard set; the v1.0.3 un-keyed fix was adopted as lepton-v3.0.3-sdk30.
**USERFAULTFD (`2a9d577`) PROVEN:** ART logs "Using CollectorTypeCMC GC", 0 read-barrier
mismatches, 0 imageless fallbacks -- the prebuilt boot image is used; the fix build fell from
~100 s to ~33 s.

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
