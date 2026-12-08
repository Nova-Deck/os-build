# gamescope patches

novadeck patches applied on top of the local gamescope PKGBUILD source (the Valve gamescope tag
named by `pkgver` in [`../PKGBUILD`](../PKGBUILD)), in the order listed by `patches:` in
[`../source.pin`](../source.pin). Each is applied with `patch -p1` from the gamescope source
root (the `gamescope/` checkout inside makepkg's `$srcdir`) by
[`packages/build-overlay.sh`](../../build-overlay.sh).

## Expected here

```
0001-drmbackend-rotated-output-max-height.patch
0002-sanitize-nightmode-atom.patch
0003-drmbackend-fake-output-mm.patch
0004-fps-limit-atom-persist.patch
0005-steamcontrolled-steam-focus-fallback.patch
0006-focus-candidate-instrumentation.patch   (present but NOT in source.pin — diagnostic, see below)
0007-vendor-wayland-protocols-wrap.patch
0014-drm-color-manage-direct-scanout-via-the-dpu-ctm.patch
0016-steamcompmgr-arm64-virtual-white.patch
0017-color-neutral-virtual-white-keeps-scanout.patch
0018-drm-sdr-color-management-through-the-dpu-output-luts.patch
0019-rendervulkan-fragment-shader-composite.patch   (--composite-graphics, passed by default from etc/novadeck/session.conf)
0021-libliftoff-give-planes-the-layer-zpos.patch    (patches the libliftoff SUBMODULE)
0023-xdg-titles-are-reported-to-steam.patch          (NOVADECK_ANDROID_APPID root property; ConVar touch_passthrough_xdg_titles)
0026-drm-offer-an-edid-less-internal-panels-native-modes-as-refresh-rates.patch
0027-steamcompmgr-refresh-only-request-takes-the-exact-mode.patch
0036-steamcompmgr-elapsed-time-fps-limiter.patch    (ConVar limiter_use_elapsed_time, default OFF)
0037-steamcompmgr-convar-to-drop-the-blank-overlay-plane.patch    (ConVar paint_blank_overlay_plane; cleared on SM8250 from etc/novadeck/session.conf)
0038-drm-synthesize-an-edid-for-edid-less-internal-panels.patch
0039-drm-known-display-profiles-for-edid-less-panels.patch    (GAMESCOPE_INTERNAL_DEVICE_ID, from novadeck-session)
0040-drm-compose-gamma22-hdr-without-hardware-color-management.patch
0041-wsi-filter-hdr-formats-by-underlying-support.patch
0042-color-scale-sdr-white-on-gamma22-hdr-output.patch
0043-color-fall-back-to-app-hdr-metadata-for-tonemapping.patch
0044-drm-output-luts-carry-sdr-on-hdr-output.patch
0045-drm-per-plane-color-management-through-msm-plane-color-pipelines.patch    (ConVar drm_plane_luts, default on; needs kernel 0394, or 0398 on SM8250)
0046-color-clamp-the-bt2390-eetf-input-to-the-source-range.patch
0047-gamescope-add-hooks-for-an-optional-external-color-provider.patch    (ConVar auto_hdr; env gamescope_auto_hdr=1)
0048-autohdr-the-autohdr-colour-provider.patch    (built by ../PKGBUILD into libnovadeck-autohdr.so.2)
0049-autohdr-shape-the-curve-with-the-hdr-input-gain.patch
0050-autohdr-rewind-the-atomic-request-between-scanout-attempts.patch
0051-steamcompmgr-sharp-runs-sgsr.patch
```

`0008`-`0013` are **retired** (see below). The numbering is kept as-is rather than compacted, so
older commit messages and memories still resolve.

`0001` — **REUSED 2026-09-12 for `--rotated-output-max-height`** (the number was freed when the
original 0001 went upstream; that history is kept below). Adds an opt-in flag that clamps the
LOGICAL output height when a panel is scanned out rotated, aspect-preserving with both axes even,
and scales the CRTC rects back up to the real mode so the plane upscales for free. `SRC_W/H` stay
at texture size. 90/270 only — 0/180 do not transpose, so the rotator limit does not apply.

Why: the DPU inline rotator caps the PRE-ROTATION source at **1088 lines**, but the plane
advertises `ROTATE_90` as a STATIC capability it cannot qualify per-mode. On Pocket S2 (1440 wide)
gamescope therefore believes it can rotate at scanout, stops compositing the rotation, and every
atomic commit is refused — a black panel. Rendering the session at 1920x1080 instead of 2560x1440
puts every layer under the cap, so the board keeps scanout rotation instead of paying a GPU
composite per present. HW-validated on Pocket S2 2026-09-12: idle UI and in-game both **0 ms**
gamescope GPU (was 21% in game), **-834 mW**, the game→UI transition no longer wedges, touch still
lands correctly (virtual-keyboard test), and the operator could not distinguish the upscaled UI
from native. Cost: UI at 1080p upscaled to a 1440p panel, and games cap at 1080p.

**`drm_set_refresh()` closed on Pocket FIT 2026-09-12**, from the card built off this tree. Forced
the clamp on a board that does not need it (`--rotated-output-max-height 720`, logical output
1920x1080 -> 1280x720) and drove mode changes with a game running: **three modesets, 144 -> 120 ->
144 Hz**, each re-applying the clamp, each landing on a real rate from the panel's
`{60, 90, 120, 144}`, panel lit throughout, plane still `1280x720 / rotation=8`, zero underruns and
zero rotator rejections. That is the path that would have broken: 1280x720 matches no mode on this
connector, so without the fix the first mode change would have generated a timing the panel cannot
display. Not shown: 60 or 90 specifically — gamescope picks the rate by its own policy and ignored
the requested values, so only the transitions it chose could be observed.

**Regression check, same card, same board, stock config:** the gate (`native width > 1088`) does not
fire on the FIT's 1080-wide panel, gamescope gets NO flag, the clamp log is empty, and planes stay
`1920x1080 -> 1080x1920 rotation=8`. The patch is invisible on boards that do not need it.

Set from `rootfs/overlay/etc/novadeck/session.conf` on panels over the cap. An unknown argument
makes gamescope EXIT, so if this patch is ever dropped, that session.conf line must change back to
`--force-composition-rotation` in the same commit.

---

The ORIGINAL `0001` — **GONE, and deliberately not replaced: it is UPSTREAM as of 3.16.28.** It rotated the
portrait-native Pocket S2 panel in gamescope's **GPU composite** step (the msm DPU cannot
`ROTATE_90` a LINEAR plane; root cause in `docs/archive/bringup-phase2.md` step 1e), and it was upstream PR
[#2228](https://github.com/ValveSoftware/gamescope/pull/2228), merged verbatim as `38fb50fc`
("Add composited output rotation for displays that can't rotate at scanout"). Verified before
dropping: the shipped tree carries the same `drm_plane_supported_rotations()` helper and the same
`g_bForceCompositionRotation || !bScanoutCanRotate` condition our patch tested, so the autodetect
behaviour our session depends on is byte-for-byte the one we had. Still needs no launch flag —
gamescope reads the panel orientation from the DRM connector (our DTS declares `rotation=<90>`) and
auto-engages compositor rotation when the primary plane can't rotate at scanout;
`--force-composition-rotation` remains available for hardware that advertises a rotation it cannot
actually present. The `0002`-`0006` numbering is kept as-is rather than renumbered, so old commit
messages and memories still resolve.

`0002` — sanitize the night-mode color atom. **Self-disarming since 2026-09-29.** The beta client
`1790545198` packs the atom correctly (hue 0..1/6 in `vec[1]`, saturation 0.5..1.0 in `vec[2]`);
stable `1788652215` is still broken, and its `vec[1]` is saturation, 0.5..1.0. So `vec[1] < 1/3`
selects the stock decode. Retire the workaround branch only once stable's BINARIES are fixed: hash
`steamrtarm64/steamclient.so` against a known-stable device. After a channel switch, don't trust the
manifest version: under `-noverifyfiles`, going beta -> stable rewrites the manifest but leaves the
beta binaries in place, and that fooled us once.

`0003` — `GAMESCOPE_FAKE_OUTPUT_MM` env override for the reported output physical size (upstream
contribution by tiopex). This is the lever that fixes SteamUI's auto-scale on our panel — *not* the
`wl_output` mm swap described below.

`0004` — make the legacy `GAMESCOPE_FPS_LIMIT` X atom actually stick. Our arm64 Steam client never
connects to gamescope's Wayland socket, so that atom is the only channel QuickAccess's frame cap has;
upstream never exercises the path because Valve's x86 client drives the cap over `gamescope_control`.

`0005` — let a Steam window take **global** focus under `SteamControlled`. `--steam` selects that
strategy, which withholds the generic `vecPossibleFocusWindows[0]` fallback from the global pass and
leaves `focusControlWindow` / `ctxFocusControlAppIDs` as the only routes to focus — both published by
Steam, so neither exists while the bootstrapper is up. The client-update dialog is `window_is_steam()`
but `appID == 0`, so it matches neither, never gets focus, and the panel stays black for the whole
update (measured 13.5 min, zero flips). Adds a narrow last-resort route: global pass only,
`SteamControlled` only, only when focus is already NULL, and only ever selects a Steam window — never
a game — so a live client's choice can't be overridden. Full derivation in the patch header.

`0006` — **diagnostic, kept in the tree but deliberately ABSENT from `source.pin`'s `patches:` line,
so a stock build does not carry it.** It logs why each window is or is not a focus candidate, which
one wins, and the winner's commit-queue state. This is the instrument that localized `0005` and then
confirmed it on HW, and that caught the baselayer-appid reorder `0023` fixes, which is why it is kept
rather than deleted — the next focus mystery should not have to re-derive it.

To use it: add it back to `source.pin`, rebuild, and `export GAMESCOPE_DEBUG_FOCUS=1` in
`/etc/novadeck/session.conf` (the only way to catch a defect at boot, before SSH is up), or
`gamescopectl debug_focus_candidates 1` live once a session is reachable. Output goes to
`~/.local/share/sddm/wayland-session.log` — NOT the journal — so grep that for `cand:`.

`0007` — declares a `subprojects/wayland-protocols.wrap` so meson vendors wayland-protocols. Needed
by the 3.16.28 bump: it moved the wlroots submodule to 0.20, which requires
`wayland-protocols >= 1.47`, and the pinned holo snapshot ships 1.45 — the build failed at configure
time. Paired with `wayland-protocols` in `-Dforce_fallback_for` in `../PKGBUILD`; **both halves are
required**, the wrap alone does nothing while a system copy is visible. Cheap to carry because
wayland-protocols is data (XML protocol definitions + a pkg-config file), not a library we link.
Full rationale, and why this beats bumping `build/snapshot.pin`, is in the patch header.

**The 3.16.28 dependency ladder, and why it stops at one patch.** gamescope 3.16.26+ needs
wlroots 0.20, which needs wayland-protocols ≥ 1.47, and the pinned holo base ships 1.45. That is the
whole problem, and `0007` is the whole fix — *provided the vendored protocols are pinned to 1.48*.
Reaching for the newest (1.49) adds two more links that do not otherwise exist: 1.49 uses a `frozen=`
attribute the base's wayland-scanner 1.24.0 cannot parse, which forces vendoring a newer wayland for
its scanner, which then fails against gamescope's own `protocol/meson.build`
(`get_variable(pkgconfig:)` cannot read an InternalDependency). **Take the oldest version that clears
the floor, not the newest that exists** — the rule that would have saved three builds here.

There is no intermediate gamescope tag that avoids this: 3.16.25 is the last release on wlroots 0.19,
and 3.16.26 — the first with composite rotation upstream — is already on 0.20. Any version new enough
to let us drop `0001` needs `0007`.

**While it is in `source.pin`, `fetchlock.sh` reports the gamescope row as built from UNADOPTED
sources.** That is expected on a dev card and is exactly why it must come back out, with a
`make relock`, before any commit or release build.

**HDR came back 2026-11-14 as `0038`-`0045`, WITHOUT any of the flags below.** What changed is
the kernel: `0394` (`0398` on SM8250) gives the DPU per-plane colour pipelines, so HDR no longer needs a composite
(`0045`). `--hdr-itm-enable` is still inert in 3.17.0 and is still never passed; the session passes
gamescope no HDR flag at all, and Steam owns the HDR state at runtime. The history below is why.

`0008`-`0013` — **RETIRED 2026-09-14 when HDR was dropped (issue #93).** The EDID-synthesis +
HDR series (third-party, by virtudude and enjihn) is gone from the tree and from `source.pin`, along
with `rootfs/overlay/usr/share/gamescope/scripts/10-novadeck/` and `tests/test-display-profile.sh`.

**Why, in one line: `--hdr-itm-enabled` maps nothing.** In gamescope 3.16.28 the shader branch is
guarded by `c_itm_enable`, specialization constant 7, which is only ever set from
`PipelineInfo_t::itm_enable` — and **no call site passes it**, so it is permanently false and
`bt2446a_inverse_tonemapping()` can never execute. `g_bHDRItmEnable` has exactly three consumers in
the whole tree, all of them `bNeedsFullComposite |= g_bHDRItmEnable`. The flag's only real effect is
to force a full Vulkan composite on every present. Verified against the pristine 3.16.28 source —
this is upstream behaviour, not something our patches broke. Confirmed by eye on a Pocket Max:
toggling `GAMESCOPE_HDR_ITM_ENABLE` live on a dark scene in Trine changed nothing visible.

That forced composite costs any board with a working DPU inline rotator its scanout rotation:
**~0.2 W idle and 650-830 mW in game**, measured. Paying that for a no-op ended the argument.

`--hdr-enabled` (output HDR, the gamma-2.2 path) *did* change the image — a visibly lifted black
floor — but it was never judged worth its own composite cost, and with ITM inert there was no reason
to keep the pair. `0011` and `0013` went with them: both exist to feed HDR formats to clients.

**Consequence for `0014`, `0015` and `0018`: all three were RE-ROLLED**, because they had been built
on top of the series and carried HDR-introduced context — `create_color_mgmt_luts`'s
`bTraditionalHDROutput` parameter, the `DrmHdrOutputRequiresVulkanComposition` call site, and
test-list entries for tests that no longer exist. Their intent is unchanged; the hunks now sit on the
pristine signatures. Regenerated with `git diff` against a clean 3.16.28 checkout, never hand-edited
— see the per-patch RE-ROLLED notes in their headers. `0018`'s test additions went with the series
because every one of them tested `DrmHdrOutputRequiresVulkanComposition` itself.

`0015` — **RETIRED 2026-10-26 with the 3.17.0 bump, and the number stays unused.** It made
`BIsWideGamut()` inclusive (`r.y <= 0.320f`, upstream still has `<`), because DCI-P3 red is exactly
`(0.680, 0.320)` and the retired `novadeck.internal-amoled.lua` profile declared it for every panel,
classifying them **narrow**. Nothing reaches that tie any more: an EDID-less DSI connector keeps
`displaycolorimetry_709` (red `(0.640, 0.330)`, narrow either way), we ship no gamescope display
scripts, and an EDID stores chromaticity in 10 bits, so a P3 red reads `0.3203` or `0.3193`, never
exactly `0.320`. Only a display script declaring P3 red exactly would hit it; revive the one
character with such a script. If you do: the narrow branch of `buildSDRColorimetry()` sweeps panel
native → generic wide gamut with a saturation remap, the wide branch Rec.709 → panel native with
none, and an A/B needs a COMPOSITED frame (Pocket Max, or `GAMESCOPE_COMPOSITE_FORCE=1`), since
`0014` scans out without the gamut mapping.

`0016` — **recover the virtual white point's `y` on arm64.** `GAMESCOPE_DISPLAY_VIRTUAL_WHITE` is the
colour temperature slider's wire format and the arm64 Steam client packs it through **the same Xlib
`format=32` LP64 fault documented on `0002`**: it hands `XChangeProperty` a `float[2] {x, y}` — 8
bytes — and Xlib reads two 8-byte longs off it, transmitting the low half of each. Element 0 is `x`;
element 1 is an out-of-bounds read of the client's stack.

This one is worse than `0002`'s in a specific way. `calcColorTransform()` engages the chromatic
adaptation on `destVirtualWhite.y > 0.01f`, so the overread is not merely ignored: a large positive
stack value builds an adaptation to a **nonsense white point** and a small or negative one disables
the slider outright, and `0002`'s investigation showed that element re-rolling per install rather
than sitting at a constant. Both failures look like a panel problem from the outside.

The pair is recoverable because Steam does not choose it freely — both coordinates come off the CIE
daylight locus and the client's 6500 K `x` is D65's — so `x` alone fixes `y` to within 0.002 across
the slider's range via the locus quadratic `-3x² + 2.87x - 0.275`. Element 1 is taken whenever it
decodes as a plausible daylight `y` (0.20–0.45), which is what a **fixed** client would send, and
derived otherwise. That makes the workaround self-disarming instead of something to remember to
remove. `#if defined(__aarch64__)` — this is a defect in one client build, not in the property.

Unlike `0002`'s hue, nothing here is destroyed beyond recovery: `x` alone determines the answer, so
the slider genuinely works after this rather than merely stopping doing harm.

**Knowing this costs a frame is part of the deal.** `calcScanoutLinearScale()` returns `nullopt`
when a virtual white is set and is not the panel's own — a white-point adaptation is a real matrix
and the DPU cannot carry it — so a colour temperature anywhere off neutral **forces a composite**
and gives up direct scanout for as long as it is set. That is correct rather than regrettable; the
alternative is applying it wrong. It also made this patch a regression until `0017` landed — see
there, and read it before touching either.

**Do NOT use the live plane count as the test signal for this** (an earlier draft of this file
said to, and it is wrong). On a single-layer Steam UI, a composited frame and a directly scanned-out
one BOTH present exactly one plane with `rotation=8`, because the composite output is itself scanned
out rotated. The two are indistinguishable that way. The discriminator is the CRTC's **CTM**: with
night mode on it reads a non-identity diagonal on the scanout path and snaps to identity the moment
a frame composites. Plane count only separates the two when there are genuinely two layers to scan
out, which is where the "2 planes" readings elsewhere in this project come from.

`0017` — **a virtual white equal to the panel's own white keeps direct scanout.** `0014`'s
expressibility test refuses whenever *any* virtual white point is set. Correct for an adaptation
between two different white points; wrong for the one that ships, because the Steam client publishes
the panel's own white whenever the colour temperature slider sits at neutral — where it sits out of
the box — and adapting a white point to itself is the identity, which is a diagonal and therefore
expressible. Without this, the default configuration composited **every frame** to apply a transform
that does nothing.

**It was latent in `0014` from the start and `0016` is what made it reachable**: before `0016` the
arm64 client's `y` arrived as a zero overread, so the gate never fired. Any correctly-packing client
would have tripped it too. Caught on Pocket ACE 2026-09-13 — night mode at 0.5/0.95 with the client's
own virtual white left the CTM at identity, and clearing the virtual white *alone* brought back
`diag(1.0, 0.72315, 0.52500)`, matching `hsv_to_rgb(25°, 0.475, 1.0) = (1.0, 0.72292, 0.525)` to 2e-4.

**The tolerance is measured.** An exact comparison does not
work: on a board with no display profile the panel white is the synthetic EDID's 10-bit quantised
D65, `0.3125000`, against the client's neutral `0.3127789` — a gap of **2.8e-4**. One notch of the
slider moves x by **7.4e-3**, twenty-six times that. `0.001` sits 3.6× above the gap and 7.4× below a
notch. Do not widen it toward the notch or narrow it toward the quantisation gap without re-measuring.
A test asserting both bounds with the measured numbers was dropped with the rest of the series'
`tests/` hunks on 2026-10-25, so these numbers are the only record.

`0018` — **the whole SDR chain in the DPU's own LUTs, not just a diagonal.** Third-party
(virtudude), carried with one addition of ours. `0014` exists because the DPU exposes no degamma
block, which leaves only a per-channel diagonal expressible — so a colour temperature change, a
gamut mapping or a look LUT each cost a full composite on every frame they are live. That limit is
mainline's, not the hardware's: on DPU 9.0+ the colour LUT blocks sit behind a LUT bus with no
memory-mapped write path, reachable only by the LUTDMA engine, which mainline does not drive.
Kernel patches `0530`-`0532` port that engine and expose the DSPP inverse gamma as a 256-entry
CRTC `DEGAMMA_LUT` and the 17³ gamut block as a `DPU_3D_LUT` blob. This patch drives them: the
shader leaves its gamma 2.2 shaper and 3D LUT unbound and the DPU applies the same pair post-blend,
on the scanout path *and* the composite path.

**`0014` is not superseded — it is the fallback**, and the two are ordered rather than merged. Only
a kernel with the LUTDMA engine offers `DPU_3D_LUT`, and the SM8250 boards have no such engine, so
both can be present at once. When the output LUTs are applied: the CTM is held at the **identity**
(`drm_update_crtc_ctm()` is given `false`, exactly as for a composited frame and for the same
reason — the transform is already being applied elsewhere); `drm_scanout_is_color_managed()` returns
true outright, skipping the expressibility test entirely; and `drm_scanout_ctm_is_active()` returns
false, so partial composition stays available, because the post-blend LUTs correct both halves and
there is no split to manage.

**One hunk of the author's patch is deliberately not carried**, and the measurement that justifies
it is worth keeping. It forced a full composite for every SDR layer whenever the output LUTs were
not carrying the chain — correct in a tree without `0014`, redundant here, and strictly the more
conservative of the two tests, so keeping both let it win everywhere and made `0014` unreachable.
On Pocket FIT with `drm_output_luts 0` and night mode at maximum that read **one live content
plane and an identity CTM** — the composite, not the diagonal — and on the SM8250 boards, which
have no `DPU_3D_LUT` at all, it would have been the permanent state. Dropping it loses nothing:
with the LUTs on both tests allow scanout, with an inexpressible transform both composite, and
only the diagonal case differs.

**HW PASS, Pocket FIT (SM8650, engine v3), 2026-09-13.** A non-neutral colour temperature — a
Bradford white-point adaptation, non-diagonal, so it cost a full composite on *every frame it was
live* — now scans out: **2 live content planes** with the adaptation in `DPU_3D_LUT` and the CTM at
identity, against **1 plane** with the LUTs off. Night mode at maximum reprograms the 3D LUT while
the CTM stays identity, and with the LUTs off falls back to `diag(1.0, 0.41667, 0)` on scanout.
Sixteen enable/disable transitions — each one a modeset — with zero LUTDMA / `CTL_FLUSH` /
underrun / SMMU-fault lines.

**Pocket S2 (SM8650, engine v3) is the board that mattered**, because
`--rotated-output-max-height` clamps its 1440x2560 panel to a 1080 render the DPU upscales, putting
the pre-rotation height 8 lines under the inline rotator's 1088 cap — so anything that grew a layer
would re-open the black-UI failure. It did not: in all four states (LUTs on/off under night mode,
colour temperature, and the restore) it held **two live content planes both at `rotation=8`**,
inline rotation and the DPU upscale intact, with **zero `invalid height for inline rot` rejections**
in dmesg and zero in the session log. Same A/B answers as the other two boards.

**Pocket ACE (qcs8550, engine v2) gives identical answers**, on all three states: LUTs on + night
mode max = 2 planes / identity CTM / populated 3D LUT; LUTs off + night mode max = 2 planes /
`diag(1.0, 0.41667, 0)` / cleared; LUTs on + colour temperature = 2 planes / identity / populated.
That board is the author's own verified engine revision, so it re-gates their leg against our
re-roll rather than testing new silicon. Zero display or LUTDMA errors after boot — its 10
arm-smmu faults in the first second are the pre-existing splash handoff, unchanged in count.

**The two paths are not pixel-identical, by construction, and an operator can see it.** `0014`'s
`calcScanoutLinearScale()` deliberately ignores the SDR gamut mapping, because direct scanout never
applied it; the 3D LUT runs the full `calcColorTransform()` chain and does. At the default
`sdrGamutWideness` of 0.5 that mapping is live, so toggling `drm_output_luts` under a fixed night
mode gives *"subtle differences in some colours, nothing completely off"* — saturated content moves,
neutrals do not. **Forcing `sdrGamutWideness` to 0 makes the two indistinguishable to the eye**,
which is the measurement that identifies the cause; do that before chasing anything else here. It
is a **fix, not a regression**: the composite path always applied the gamut mapping, so the LUTs
make scanout and composite agree, where `0014` left them differing by exactly this and let the
difference appear and disappear as frames switched paths.

**Being post-blend has a real consequence**: a translucent overlay is corrected as the blended
pixel, not per layer. Per-plane offload is the follow-up. Turning the LUTs on or off changes which
display blocks the CRTC owns and therefore needs a **modeset** — the kernel asks for one, and the
patch keeps them on across a composited frame rather than toggling. The runtime switch is the
convar `drm_output_luts` (default on); set it explicitly (`gamescopectl drm_output_luts 0`), since
a bare convar name *sets it false*.

**Re-rolled onto 3.17.1.** 3.17.1 makes a screen-sleep commit synchronous (`flags &=
~DRM_MODE_ATOMIC_NONBLOCK`) inside the connector block this patch rewrites, so that hunk lost its
context. The re-roll keeps both: `bSleep` is still the patch's one early `const`, and the sleep
commit stays blocking, which 3.17.1's logind sleep hook waits on.

`0022` — **RETIRED 2026-09-30, and the number stays unused.** It deferred a match on Steam's own
window (`769`) in `pick_primary_focus_and_override()` so a native-Wayland title published later in
`GAMESCOPECTRL_BASELAYER_APPID` could take focus. It **hid the Quick Access menu and the Steam
overlay** while such a title ran (seen on HW) — both surface through Steam's own window, which is
exactly what the deferral stopped from winning. Replaced by `0023`, which fixes the cause instead:
Steam demoted the title only because it was never told the title had a window.

`0023` — **why Steam demotes a native-Wayland title, fixed, plus what the shared Android container
needs.** Three
parts, all for native-Wayland (xdg-shell) windows, which upstream only handles for XWayland:
(1) an xdg window with a resolved appID is reported in `GAMESCOPE_FOCUSABLE_APPS` /
`GAMESCOPE_FOCUSABLE_WINDOWS`, so Steam stops demoting the title behind `769`; (2) an xdg window's
appID falls back to an `app-steam-app<N>` match ANYWHERE in the client's cgroup path (upstream only
accepts it as the last component, which a nested container cgroup is not), and a window from
`novadeck-android.service` is flagged so its appID follows the `NOVADECK_ANDROID_APPID` root property
that `novadeck-android` sets before bringing an app forward; (3) touch on such a window is
Passthrough instead of Steam's click emulation, behind the ConVar `touch_passthrough_xdg_titles`
(default on). Steam's `Disabled` touch mode still wins, and the mode is decided at touch-down and
kept until the touch lifts, so a focus change mid-gesture cannot split one touch between `wl_touch`
and click emulation. Leaves `pick_primary_focus_and_override()` alone, so Steam's own window — the QAM and the
overlay — still wins when Steam asks for it.

(A patch that once held the `0003` slot swapped `wl_output`'s `phys_width/phys_height` on the rotated
path as a coherence fix, but HW showed it does NOT move SteamUI's auto-scale — the swap is
diagonal-invariant and Steam keys off mm *magnitude*; the actual UI-scale fix is the panel-mm bump in
the Pocket S2 panel patch — which was itself later overturned: HW showed the Steam client stopped
honouring panel mm for gamepad-UI scale entirely, and `GAMESCOPE_FAKE_OUTPUT_MM` above is the lever
that replaced it. **That `kernel/patches/0062` citation is stale** — renumbering moved 0062 onto the
SY7758 backlight driver, which has nothing to do with panel size. It was dropped once the incremental overlay build made a gamescope-only
recompile cheap, and the number was later reused by the `GAMESCOPE_FAKE_OUTPUT_MM` patch above.)

`0021` — **libliftoff plane stacking on msm** (sunshineinabox; ROCKNIX PR #3377 gamescope `0022`,
body unchanged). libliftoff never writes plane zpos, and our DPU gives one CRTC several PRIMARY
planes, all at zpos 0, so hardware stacking falls back to plane object id. Stock liftoff got it right
only by accident: its traversal order matched that id order, and nothing backtracked. `0021` writes
the layer's zpos into any plane whose zpos is a mutable range. The symptom was MangoHud intermittently
missing (it sat behind the game). It did not reproduce on Pocket ACE on 2026-09-17, because there the
allocation never backtracked. It patches the **submodule**, so `../PKGBUILD`'s `prepare()` checks the
submodules out BEFORE its `cd gamescope`, the line build-overlay.sh injects the patch step after.

`0020` — **RETIRED 2026-11-19, and the number stays unused.** It made libliftoff treat msm's `-ENODEV`
(no free SSPP, from `dpu_plane_assign_resource_in_stage()`) as "no fit" instead of an abort, so
gamescope cached the layout rather than retrying it every frame. Kernel `0386` fixes the source: the
DPU now returns `-EINVAL`, which stock libliftoff already treats that way, and no DPU atomic-check
path returns `-ENODEV` any more. `0021` never depended on it (different files).

`0024` — **RETIRED 2026-10-06, and the number stays unused.** It reserved extra commit lead before
vblank while the planes rotated (`GAMESCOPE_SCANOUT_ROTATION_TIME_US`, 1 ms on every non-SM8250
board), as a workaround for the Pocket S2's one-frame black blink. That blink was a kernel bug: the
two DSI interfaces' CTL flushes straddling the DPU's programmable fetch start (issue #110), fixed in
`kernel/patches/0395`. The lead cost ~1.25 ms of latency on every board, and on SM8250 its reserve
ratcheted up on the offline rotator's late flips and took games from 60 to 40 fps.

`0025` — **RETIRED 2026-10-25 with the 3.17.0 bump, and the number stays unused.** It released
limited frames on fixed-refresh panels by elapsed time (`last_commit_first_latch_time` + the
limited period, half a refresh period of slack; ConVar `limiter_use_elapsed_time`) instead of
stock gamescope's `vblank_idx % (refresh / cap)` divisor gate (virtudude, body unchanged). 3.17.0
rewrote that exact branch in 62707e1e: the gate now opens when the display vblank count crosses a
limiter boundary, so a stalled or repeated pass no longer shifts the limiter's phase against the
display. That is not the same fix: upstream still releases only on boundary vblanks, so a frame
that misses one waits for the next, which is the short/double-length alternation 0025 targeted.
0025 was never A/B-measured on HW either; whether the stutter survives on stock 3.17.0 is the
thing to check before reviving it. `kernel/patches/0390` (real vblank timestamps on command-mode
panels) is independent and stays.

`0026` — **an EDID-less internal panel's native modes become its refresh rates** (gennro, Kettle
Linux `0019`, body unchanged). gamescope fills the dynamic refresh rates of an internal panel that
no display script describes from the connector's modes at the preferred size — but that fallback
sits in `ParseEDID()` after the EDID is parsed, and a DSI panel has no EDID, so it never ran. With
the list empty, Steam's refresh-rate slider only capped fps and the panel never left its top mode.
Measured on the Pocket FIT before the patch (modes 144/120/90/60, slider at 60): CRTC still
1080x1920@144, `GAMESCOPE_DYNAMIC_REFRESH` = `GAMESCOPE_DISPLAY_REFRESH_RATE_FEEDBACK` = 144, and a
60 fps-capped game ran at a solid 48 fps (each frame waiting three 144 Hz vblanks). After it, the
slider switches the CRTC (HW-checked on the FIT, 2026-10-14). Kettle's opt-in knobs on top of it
(`ui_refresh_hz`, generated lower rates, `refresh_hz`, `auto_refresh_max_hz`) are not taken.
`ui_refresh_hz` was tried and dropped: it did run the Steam UI at 60 Hz, but Steam's Quick Access
slider kept showing its own stored request (144), so the screen said one rate while the panel ran
another. With no game open, gamescope ignores Steam's request anyway
(`GAMESCOPE_DISPLAY_DYNAMIC_REFRESH_BASED_ON_GAME_PRESENCE`) and runs the panel's highest mode.

`0027` — **a refresh-only request switches to that exact mode** (ours). With the frame limiter
off, Steam's refresh slider sends `set_app_target_refresh_cycle( N, ONLY_CHANGE_REFRESH_RATE )`,
and stock gamescope runs it through the cap's refresh-doubling search: the HIGHEST valid rate N
divides. On a 60/120 panel a 60 Hz pick therefore ran at 120 and the panel never left its top mode
(HW, Odin 3, 2026-10-23: `set display refresh rate: 60` / `refresh cycle: 60 - 0x7`, CRTC still
120); the Pocket Max went 144 → 120 on "60". `0027` takes the exact rate when the panel offers it,
and only for refresh-only requests — caps keep the doubling, which is what holds a 30 fps game at
the panel's top rate for latency.

`0036` — **the retired `0025`'s elapsed-time limiter, back** (virtudude, rebased onto 62707e1e's
boundary-crossing gate; the gate body is unchanged). ConVar `limiter_use_elapsed_time`, default
**on**; `0` restores stock 3.17.0's gate live. 62707e1e did not make it redundant: on 3.17.0 a
frame that misses its boundary vblank is still shown one vblank late. A/B'd live, 2026-10-26:
- Pocket Max, PGRC loaded to ~67 fps uncapped (GPU 305 MHz, big cores ~1.2 GHz), 144 Hz cap 72:
  stock left 15-53% of commits at 20.8 ms (3 vblanks); `0036` held 99% at 13.9 ms.
- Pocket FIT, PGRC light (~140 uncapped), 72 @144, 60 @120, 30 @120: `0036` indistinguishable
  from stock (98.7-99.4% on cadence, no extra early frames), so releasing up to half a refresh
  early does not make a light game alternate short/long frames.

`0028`-`0035` are skipped: those numbers were used by the SM8250 rotation A/B branch
(`sm8250-prerotation-ab`, deleted unmerged 2026-10-26), and older commit messages cite them.

`0037` — **ConVar `paint_blank_overlay_plane` drops the blank overlay plane** (ours; the A/B
branch's `0028` pre-rotate patch by sunshineinabox gated the same layer on AMD colour management
instead). Default on = stock behaviour; `etc/novadeck/session.conf` clears it on SM8250 only, via
gamescope's `gamescope_<convar>` environment override. Stock gamescope, on the DRM backend, pushes
a full-screen transparent layer whenever the Steam overlay is hidden, so an overlay plane stays lit
and turning the overlay on does not stutter (upstream fe3dbc6b). That is a second plane on every
commit, and on SM8250 every plane goes through the offline rotator in series (~2.9 ms each): two
no longer fit a 120 Hz refresh. The other SoCs rotate inline at scanout and keep the stock layer. Measured on the Pocket Max (3.17.0, PGRC native, uncapped, 120 Hz, MangoHud off,
2026-10-26): two rotated planes, the second a static AR24 buffer, 60 commits/s, game 65 fps; the
same session with the layer off (`paint_steam_overlay_plane 0`, which also hides the real
overlay, so not a fix) ran one plane, 120 commits/s, game 122 fps.
HW-checked on the same Max with the AMD-gated first version of `0037` (same effect on msm as the
ConVar cleared): one plane, 120 commits/s, game ~120; opening the Quick
Access menu puts the real overlay on its own plane (two planes, 60 commits/s while it is open).
The cost the blank layer existed to hide does show on msm too: a small stutter as the overlay
starts to open. Accepted (operator, 2026-10-26) as the price of not halving every game.

`0038`-`0045` — **HDR with direct scanout, 2026-11-14.** Third-party (virtudude, enjihn), from
armada's gamescope stack, numbered here in the order they apply. Regenerated with `git diff` against
a 3.17.0 tree carrying our stack, never hand-edited. Shared across them: they need the device conf's
`NOVADECK_PANEL_HDR_NITS` (session + `10-novadeck/novadeck.internal-amoled.lua`), and only boards
whose DPU has plane LUTs may declare one (`tests/test-display-profile.sh` enforces it).

- `0038` synthesizes an SDR sRGB EDID for an EDID-less internal panel from its preferred mode.
  Re-rolled onto `0026`: when no EDID can be synthesized either, the panel still gets its native
  modes as refresh rates. The EDID's mm is the panel driver's and is inert for SteamUI scale;
  `0003` stays the scale lever.
- `0039` gives Lua `matches()` the connector, device id, `internal` and `has_edid`, so a profile
  can claim an EDID-less panel.
- `0040` moves the HDR-output composite decision into a testable helper.
- `0041` advertises a synthetic HDR surface format only if the underlying surface supports it.
- `0042` scales SDR white on a gamma-2.2 HDR output only while the focused app wants HDR. Re-rolled
  onto `0014`: `create_color_mgmt_luts()` takes `bScaleSDRWhite` ahead of `0014`'s out-parameter.
- `0043` derives the PQ tone-map source range from the app's HDR metadata when the atoms are absent.
- `0044` is the HDR half of the output-LUT patch whose SDR half is `0018`: an all-SDR frame on an
  HDR output still scans out through the output LUTs. Its "SDR work goes through the shader" rule
  is NOT taken; `0014`'s `drm_scanout_is_color_managed()` decides that.
- `0045` puts each scanned-out layer's own EOTF tables in its plane's IGC + 3D LUT, so an HDR10 game
  with SDR overlays scans out. With plane LUTs active the output LUTs are off and **`0014`'s CRTC
  CTM is held at the identity** (`bLutsCarryChain`), or the frame gets the transform twice. Carries
  the resume fix by Raxcoms (`a9de00f`): the colorop DATA/BYPASS are re-sent on every selection.
  Every virtual plane gets the pipeline and the kernel then reserves a LUT-capable VIG, so no layer
  can land on a DMA pipe without its transform; the cost is that a frame needing more VIGs than the
  SoC has composites. SM8250 gets its pipelines from kernel `0398`.
- `0046` (ours) clamps the BT.2390 EETF input to [0, 1]. Unclamped, a signal above the source peak
  extrapolated the rolloff spline into NaN, which zeroed the top of the PQ shaper and, through its
  inverse, the whole 3D LUT: every HDR10 frame black on the Pocket Max (800-nit panel). `0043` made
  it reachable by engaging the EETF from an app's own metadata. Found with `tools/hdr-test`.
- `0047`/`0048` are AutoHDR, ported from armada PR #843 (by Raxcoms): `0047` is the host bridge,
  which dlopen()s a colour provider and gives the converted game layer its own LUT pair; `0048`
  is the provider source, unchanged from the PR. Off by default.
- `0049` (ours) keeps the HDR input gain out of the provider's plan. gamescope applies the plan
  gain in the shaper LUT as well, and the shaper never sees the provider map, so a gain above 1
  clamped it below SDR white: on the Pocket Max (Steam gain 2.25) everything above ~0.69 SDR input
  came out flat at ~427 nits (#148). The provider now uses the gain to shape the curve (the expansion
  aims at target / gain), so SDR white still lands on the panel target. At gain 1 nothing changes.
- `0050` (ours) rewinds the atomic request between the provider's scanout attempts. An attempt
  that passes the test commit but needs composition is rejected by the provider, yet libliftoff
  leaves its whole allocation in the request, so the next attempt or the composition fallback
  inherited its properties (COLOR_PIPELINE on a plane now carrying something else). Armada's
  AutoHDR (PR #753) rewinds the same way.

`0047` and `0023` were regenerated for 3.17.1 with no change to the lines they add or remove:
3.17.1 gave the `FrameInfo_t::Layer_t` fields default values (`0047`'s context), and `0023`'s
`wlserver.cpp` hunk had drifted to fuzz 1.

`0051` (ours) — **Steam's Sharp filter runs SGSR.** Our client runs as a Steam Deck, and a Deck
client writes FSR (2) to `GAMESCOPE_NEW_SCALING_FILTER` for Sharp; a Steam Frame client writes SGSR
(5) for the same choice. SGSR is upstream since 3.17.0 (`85438372`): one twelve-tap pass plus RCAS,
measured upstream at 680 us against FSR's 925 us per 720p-to-1080p frame. `SteamScalingFilter()`
maps the client's FSR to SGSR in that one handler, so the QAM, the Sharpness slider and per-game
settings all keep working. `ResolveUpscaleFilter()` still gives an HDR game FSR and YCbCr input
linear, and the `scaling_filter fsr` command still reaches FSR for an A/B on one device. Unit test:
`tests/test_upscale.cpp` (`[upscale]`); our PKGBUILD builds without tests, so run it on a tree
carrying the stack. Open for HW: `GAMESCOPE_FSR_FEEDBACK` reports only real FSR, so it reads 0
while Sharp runs SGSR.

Drop the patch files here with those exact names (or rename and update `source.pin`'s
`patches:` line). **Until a declared patch is present, `make overlay` / `make base` fail fast**
with a clear "missing patch" message from `build-overlay.sh`.
