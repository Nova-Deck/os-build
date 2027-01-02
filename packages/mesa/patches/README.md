# mesa patches

novadeck patches applied on top of the upstream mesa release source (currently `26.3.3`), in
the order listed by `patches:` in [`../source.pin`](../source.pin). Each is applied with
`patch -p1` from the mesa source root (the `mesa-<version>/` tree inside makepkg's `$srcdir`)
by [`packages/build-overlay.sh`](../../build-overlay.sh), inserted right after the first `cd`
in the PKGBUILD's `prepare()`.

## Present

- **0003-freedreno-a8xx-wait-for-zpass-sample-counts.patch** — FeralAI, armada PR #894 `0016`
  (merged 2026-11-14), never posted upstream, body identical. On A830 the GPU can hang at high
  clocks when it moves on after a ZPASS_DONE end event before the sample count write has landed.
  Turnip already waits there (`emit_counter_barrier()` after the occlusion-query end event in
  `tu_query_pool.cc`); freedreno had the same helper but used it only for pipeline-statistics
  queries. This calls it after every ZPASS_DONE end event: occlusion pause and resume, and the
  autotune end event. A8xx only. No switch: it mirrors Turnip and costs one WFI per query end.

- **0004-freedreno-a8xx-rb-done-ts-after-each-draw.patch** — FeralAI, armada PR #894 `0017`
  (merged 2026-11-14), never posted upstream, body identical. On A830, freedreno GMEM rendering
  can hang the GPU during bursts of small blended draws (reported: Doom 2016 and Half-Life 2 under
  GL). An RB_DONE_TS event with a memory write after every draw prevents it. Empirical: no root
  cause. A8xx only. Applies to all three mesa builds (host, x86, android), since they share this
  list.

  A/B'd 2026-11-14 on an Odin 3 with `0003` applied, in one build that carried a runtime switch
  for the event. Half-Life 2 (GL, under FEX) with the event off: `hangcheck detected gpu lockup`
  from `hl2_linux` twice in about 3½ minutes, each recovered by a GPU reset (a stall plus the lost
  in-flight work, every ~30 s). With the event on: no lockup. The event costs frame rate, measured
  but not quantified here; the switch was dropped and the event is unconditional. To revisit the
  cost, the candidates are emitting it less often or only after blended draws in GMEM passes. The
  original commit says every 8th draw did NOT prevent the hang, so any such change needs the same
  HL2 A/B (`dmesg | grep -c hangcheck`).

- **0005-dri3-gamescope-limiter-swap-interval-override.patch** — Samuel Pitoiset, SteamOS mesa
  (`STEAMOS:` patch, steamos-mesa commit `18b3910ac08ebf58e7f43ff1bcf864bee4a077ab`), never
  upstream; taken from armada PR #895 (`0018`, merged 2026-11-14), which refreshed its offsets for
  26.3.0, body identical. While gamescope's frame limiter is on, X11 GL windows (DRI3) swap with
  interval 1, so the QuickAccess frame-rate cap paces a GL game that turned vsync off. With the
  limiter off, the game's own swap interval applies. It reads the uint32 flag gamescope writes to
  `GAMESCOPE_LIMITER_FILE` (exported by `novadeck-session`, written by steamcompmgr whenever a
  target fps is set) — the same file the gamescope WSI layer reads for Vulkan. All GPUs. Matters
  most for the x86 build: native Linux GL games run under FEX. The android build has no X11, so
  the code is not compiled there.

  **HW check owed:** a GL game with vsync off in its own settings (Half-Life 2) and the QuickAccess
  cap at 30 must hold 30; without the patch it runs uncapped.

- **0006-vulkan-vram-report-limit-scale-heap-usage-with-the-budget.patch** — sunshineinabox
  (2026-11-24), not posted upstream, body identical. The vram-report-limit layer (`novadeck-steam`
  turns it on at 4096 MiB for games) scales each heap's budget down with the size it reports, but
  passed the driver's usage through. A game that compares the two saw its heap too full by the
  inverse of that ratio: with Turnip's heap at 15/16 of RAM, about 1.7x on an 8 GB board and 3.7x on
  a 16 GB one. The author's case: Unity stops using a memory type past ~92% of its budget, and
  Megabonk ran out of memory ~40 s in under a 512 MiB report (6.6x). The usage is now scaled by the
  same ratio. A game that follows the budget can therefore really use more than the reported size,
  up to what the system has free. Host and x86 builds; the android build has no such layer.

  **HW check owed:** none of our boards has been measured with or without it.

- **0008-tu-enable-8-bit-storage-on-a6xx-gen3.patch** — sunshineinabox (2026-09-27), retroforge
  `0026` (cb95fda), body identical. Upstream turned down the one-line version (mesa!45995: a6xx
  cannot address one descriptor at 8, 16 and 32 bits); this one is not posted. a6xx gen3 has no
  `isam.v`, so a storage buffer already takes a 16-bit and a 32-bit descriptor; this adds a third,
  R8_UINT, for 8-bit loads and stores, and turns on `storage_8bit`. The descriptor stride becomes
  3, so resource indices are a multiply instead of a shift (on every GPU; same result where the
  stride is a power of two). On our boards only the A650 is gen3.

  Why it matters: DXVK 3 requires `storageBuffer8BitAccess`. Without it, Valve's
  `proton_11-arm64` (DXVK 3.1.1) and GE find no adapter on SM8250, and CachyOS falls back to
  dxvk-sarek through `widen_dxvk_probe()` (`rootfs/lib-assemble-proton.sh`). With it, CachyOS
  picks DXVK 3 on the A650 too. Their checks, on a Retroid Pocket 5 (SM8250): an 8-bit compute
  check 24/24 against the CPU (stock Turnip forced to `storage_8bit`: 0/24); Vulkan CTS 1.4.6.2,
  the 8/16-bit storage groups 456 -> 498 pass and the ssbo, binding_model, descriptor_indexing,
  robustness, atomics, compute, memory_model and push_descriptor groups 152,229 -> 153,887 pass,
  none failing either way.

  **HW check owed (Pocket Max):** `vulkaninfo` shows `storageBuffer8BitAccess = true`; a D3D11
  title under CachyOS now loads DXVK 3, not sarek (hash the prefix DLLs), and its frame rate
  against sarek (Black The Fall was GPU-bound at 98% on sarek); a D3D11 title under
  `proton_11-arm64`.

  Pocket Max, 2026-11-29, one run each, Black The Fall at its title menu: sarek (CachyOS with
  `PROTON_DXVK_SAREK=1`) ran 233 s and Valve's `proton_11-arm64` (DXVK 3.1.1, which 0008 lets find
  the A650) ran 228 s, neither with a GPU fault. CachyOS's own DXVK 3.0.2 hung the GPU at about
  60 s (`offending task: dxvk-submit`), which the other two runs put on that DXVK build. Since 0008,
  `widen_dxvk_probe()` hands the A650 that build instead of sarek.

- **0009-tu-modify-hull-shader-programming.patch** — upstream af60682ce52 (mesa!45416, Qualcomm),
  after 26.3.1, cherry-pick as carried by retroforge `0027` (f7e72e5). Turnip set `PC_HS_PARAM_0`
  to the control shader's output vertex count; with more input control points than that, the GPU
  hangs. Now the larger of the two, as Qualcomm's driver does. Found with the CTS on an A650
  (`dEQP-VK.tessellation.misc_draw.triangles_instances`: 4 points in, 3 out). All our GPUs. The
  same MR's freedreno (GL) half is 0015. Drop at the bump that carries it.

- **0010-ir3-sched-don-t-walk-use-sets-for-every-candidate.patch** — sunshineinabox, retroforge
  `0029` (c7eea92), not posted upstream yet, body identical. ir3's pre-RA scheduler walked each
  value's use set for every ready instruction at every step, quadratic when a value has thousands
  of uses. A count of unscheduled uses and an ip-sorted use list replace the walks. Compile time
  only: their check found the disassembly byte-identical over ~181k CTS tests as A610, A650 and
  A740 on drm-shim. All our GPUs.

- **0011-ir3-limit-the-preamble-to-the-safe-constlen-if-it-can-t-fit.patch** — sunshineinabox,
  retroforge `0030` (ca0e245), not posted upstream yet, body identical. When everything worth
  hoisting into the preamble does not fit the free const space, the preamble filled the const file
  to the stage limit; Turnip then compiled a second, safe-constlen variant (every variant over 100
  vec4) and linked that one, throwing the first and costliest compile away. Now the preamble gets
  only the space below the safe constlen in that case, so the variant is the only compile. Adds a
  NIR hook (`storage_size_cb` in `nir_opt_preamble_options`). Shaders whose preamble fits are
  unchanged: on drm-shim (A610, A650, A740), of ~36k sampled CTS tests all compile identically
  but two, which now compile once to their old safe variant byte for byte. All our GPUs.

  **HW check owed (0009-0011):** none of our boards has run them. Play a DXVK title and a
  tessellating one on one a6xx and one a7xx board and watch for corruption or hangs
  (`dmesg | grep -c hangcheck`).

  **Synthetic checks** (`tools/mesa-synth`, Pocket Max, 2026-11-29), the installed driver against a
  baseline built from 0003-0006 only. For the compile times both sides are built with the same flags,
  with the session frozen, two interleaved rounds that agree within 1%:
  - 0007 (since dropped, see Dropped): five formats (rgba8, rgba16f, r32f, r32ui, rgba8ui), exact
    on both through render -> imageStore -> FBO read, FBO draw, texelFetch, second store. A
    1024x1024x16 RGBA16F array store takes 14.4 ms on the baseline and 4.9 ms patched.
  - 0008: the baseline exposes no `storageBuffer8BitAccess`. Patched, 8-bit arithmetic, scattered
    byte stores, every-third-byte stores and a std430 struct with 8-bit members are exact.
    `uniformAndStorageBuffer8BitAccess` and `storagePushConstant8` stay off.
  - 0009: 1,008 tess configs per driver (1-32 input x 1-32 output control points, three domains;
    static, dynamic, instanced, and rasterized from a vertex buffer), exact on BOTH, no hangcheck.
    The CTS hang it was found with is not reproduced here. On a6xx gen3 and a7xx the VS runs
    outside the HS wave (`tess_use_shared`); a8xx does not use that path, so the Odin 3 is where
    this test could tell the two drivers apart.
  - 0010: 1000/4000/8000 unrolled loads from one SSBO, exact, compile time unchanged (within 0.5%).
  - 0011: an FS with 256/1024/2048 hoistable uniform expressions and a VS reading a UBO, exact,
    compiling 9.5% / 7.5% / 8.3% faster (2048: 65.6 s -> 60.4 s).

  Pocket FIT (A750), same day, same method: every check exact on both drivers, no hangcheck.
  0007 makes no difference (3.6 vs 3.5 ms; the A750 has UAV UBWC), the baseline already exposes
  8-bit storage, 0009 is exact on both, 0010 makes no difference, and 0011 compiles 8% / 11% / 11%
  faster (2048: 19.5 s -> 17.4 s).

  Odin 3 (A830, a8xx: VS in the HS wave, the case 0009 is about), same day: every check exact on
  both drivers, 0009's included, so the bug is not reproduced on a8xx either, and there is no
  hangcheck. But every driver, patched or not, takes GPU faults
  (`*** gpu fault: ... source=BR_SP`) on large enough tess draws. Turnip already had them on a8xx,
  unrelated to these patches. 0016 is the fix; see there.

- **0015-freedreno-modify-hs-programming-in-gallium.patch** — upstream 63edd5e7321 (mesa!45416,
  Qualcomm), after 26.3.1: the GL half of 0009, the same change for freedreno. `PC_HS_PARAM_0`
  moves from `emit_vpc()` (`tcs_vertices_out`) to `setup_stateobj()`, as
  `MAX2(patch_control_points, tcs_vertices_out)`. All our GPUs. Retroforge carries only the Turnip
  half, so this comes from upstream directly. Drop at the bump that carries it, together with 0009.

- **0016-tu-freedreno-program-pc-tf-buffer-size-per-draw-on-a8xx.patch** — ours (#164), not
  upstream; mesa main still writes `PC_TF_BUFFER_SIZE` once. On a8xx a draw longer than one subdraw
  is split in two, and the hardware starts the second part's patch IDs at about
  `(PC_TF_BUFFER_SIZE / 2) / tess factor stride`, not at the subdraw size the driver programs.
  Turnip and freedreno write the register once, at `0x4040`, so the second part starts around
  patch 294 for quads, 411 for triangles and 685 for isolines. Times the TCS output stride, the TCS
  writes and TES reads land past the end of the `tess` BO. On the Odin 3 that is Turnip's GPU
  read-only command-stream BO right after it (`WRITE`/`PERMISSION` faults) or unmapped space
  (`TRANSLATION`). A writable neighbour would take the writes silently. A draw that fits in one
  subdraw never faults. This writes the register with each tess draw, next to
  `CP_SET_SUBDRAW_SIZE`, as 2 × subdraw patches × factor stride, so the second part starts at the
  subdraw size. Turnip's own comment says the blob sets it per draw. A8xx only.

  Found and proved 2026-11-29 on the Odin 3 (A830) with a Turnip build carrying env knobs for the
  subdraw size and this register (`tools/mesa-synth`, `MESASYNTH_PATCHES`):
  - a subdraw forced to 200 patches: 200 patches clean, 201 faults
  - the first fault sits on patch 294 (quads) and 685 (isolines) exactly, at the 1088 B stride the
    driver reports for `out=32 ex=4` (the GLSL suggests more; linking packs the outputs)
  - a subdraw divisor of 2, 4 or 8 leaves the fault addresses where they were
  - the register per draw: 0 faults in all three domains from 124 to 4096 patches, and in the full
    Vulkan `tess` suite at 257 and 1024 patches (without it: 10 faults, +104 suppressed). Setting
    `PC_HS_BUFFER_SIZE` per draw too was not needed.

  The freedreno half is the same change, written after the Turnip proof. A draw whose TCS writes
  no outputs (Turnip computes a subdraw of 0 there) gets `0x4040` back, so it doesn't inherit an
  earlier draw's smaller size.

- **0017-tu-a8xx-reset-lrz-cntl-after-lrz-flush.patch** — Gustash, Droid-Deck/Drivers
  `patches/lrz/0001-tu-a8xx-lrz-reset-cntl-after-flush.patch` (at b3b8cd7), via armada stable `0020`
  and Turnip PR #1033 (merged 2026-12-06), never posted upstream, body identical; header and
  description added there. A workaround with no confirmed root cause: on A830 a later render pass
  can hang the GPU (`hangcheck`, `gpu lockup rb 2`), and `TU_DEBUG=nolrz` avoids it. This writes an
  all-default `LRZ_CNTL` after the LRZ flush in `tu_lrz_tiling_end()`, so no LRZ state from the
  finished pass carries over. Reported case: Persona 3 Reload hangs on save load
  (`vkd3d_queue` is the offending task). Their test on an Odin 3: 38 map trips with no hang, where
  the build without it hung twice in 26. A8xx only.

  Not reproduced here (2026-12-06, Odin 3, `tools/mesa-synth` `lrz`): 5000 seeded iterations per
  driver, default and `TU_DEBUG=gmem`, of fast-cleared and LOADed depth passes (D32, D16, direction
  and writes switched mid-pass, partial render areas) followed by colour-only passes, empty passes,
  compute, depth-image clears and copies. The state this resets is reached constantly (direction
  tracking is on in most passes per `TU_DEBUG=perf`), yet the baseline without `0017` rendered every
  iteration exactly with no hangcheck or GPU fault, as did the build with it. So that state alone
  does not hang an A830; whatever else P3R does is still unknown. Kept on the report above.

- **0018-tu-skip-flush-invalidate-of-host-coherent-memory.patch** — Dmitry Fuks, armada PR #1028
  (merged 2026-12-06), never posted upstream, body identical. `vkFlushMappedMemoryRanges` and
  `vkInvalidateMappedMemoryRanges` walk every cache line of each range (`dc cvac`/`dc civac`) even
  when the memory is `HOST_COHERENT`, which the spec says needs no maintenance. This skips any BO
  without `cached_non_coherent`. In 26.3.3 that flag is set in `tu_bo_init` for `HOST_CACHED`
  without `HOST_COHERENT`, and in `tu_bo_init_dmabuf` for every imported dma-buf, so everything
  skipped is either uncached write-combined or hardware-coherent (`MSM_BO_CACHED_COHERENT`).
  DOOM (2016, Vulkan) flushes five whole 64 MiB cached-coherent allocations every frame; on the
  Odin 3 that loop took about 5 ms each, one core on the critical path, and held the game around
  15-20 fps. Their report: about 16 to 60 fps with this. All GPUs; mesa main still walks the range.

  Measured 2026-12-06 on the Odin 3 (A830) with `tools/mesa-synth` `coherent`, ms per 64 MiB,
  median of 9, flush / invalidate: uncached coherent 5.20 / 5.17 before, 0.000 / 0.000 after;
  cached coherent (DOOM's type) 5.17 / 5.20 before, 0.000 / 0.000 after; cached non-coherent
  5.26 / 5.28 before, 5.24 / 5.16 after (still maintained, as it must be). Data checks exact on
  every type with both drivers. The stale-cache control found nothing stale on that type even
  without maintenance, so the unchanged 5.2 ms, not the data check, is what shows it still runs.
  Pocket Max (A650), same day: coherent types 1.9-2.2 ms before, 0.001 after; cached non-coherent
  1.88 / 1.78 before, 1.90 / 1.91 after. There the control IS sensitive (with the maintenance left
  out, ~137k of 262k words lost CPU->GPU and 23k-175k stale GPU->CPU), and both drivers are exact
  with it, so 0018 provably keeps the maintenance non-coherent memory needs.

- **0019-vulkan-fence-wait-deadline-unless-paced.patch** — sunshineinabox (2026-12-08), retroforge
  `249db1d` (their `0046`), not posted upstream, body identical. msm raises the GPU clock when a
  fence someone is waiting on has a deadline that is already near (`msm_devfreq_boost(gpu, 2)`: a
  floor at twice the current clock, for 50 ms). Mesa's Vulkan syncobj waits never pass
  `DRM_SYNCOBJ_WAIT_FLAGS_WAIT_DEADLINE`, so a Vulkan game that stalls the CPU on its own GPU work
  every frame (their case: Dolphin) leaves devfreq to guess, and it often guesses low. Blocking
  waits now pass a deadline of now while the application is not paced by the swapchain. Time asleep
  in acquire, present and present-wait, minus fence waits inside them, is summed per device over
  250 ms windows: above 10% the app counts as capped (vsync, gamescope's limiter) and gets no
  deadlines; below 5%, or with no swapchain call for 500 ms, it gets them again. A game with its own
  limiter sleeps outside the swapchain and still looks uncapped. Turnip's `tu_wait_deadline` drirc
  option: 0 never, 1 auto (default), 2 always. A kernel or sync provider without deadlines turns it
  off on the first wait. Needs kernel `0290`: before it, msm dropped deadlines once a ring's fence
  numbers wrapped (after 256 submits). Host, x86 and android builds.

  Two places where auto is not what its name says, both read from the code, neither measured:
  - gamescope composites through Turnip with no swapchain and waits for every composite
    (`vulkan_wait` after `vulkan_composite`, `DRMBackend.cpp`), so it never counts as paced.
    Whenever it composites (Steam's scaling filters, overlays, the QAM), each frame boosts the one
    GPU a capped game is also running on.
  - In the android build, Android's loader owns the swapchain and Mesa's WSI entry points are never
    called, so every Android app counts as unpaced: auto behaves as always there.

  **Synthetic checks** (`tools/mesa-synth` `deadline`, Pocket ACE (A740), kernel 7.3.8 with `0290`,
  2026-12-09, session frozen, GPU clock left to `simple_ondemand`). A frame loop that blocks on a
  compute load (8.85 ms at 220 MHz), then spends 10 ms on the CPU; 600 frames, median of 2
  interleaved rounds, after a warm-up:
  - `tu_wait_deadline=0`: 220 MHz the whole run, load 8.85 ms, 2.87 W from the battery.
  - auto and always, no swapchain: 1000 MHz, load 1.95 ms, 3.78 / 3.80 W. Each deadline doubles
    the clock it finds, so back-to-back waits reach the top within a few frames; the governor
    alone left this 47%-busy load at the bottom.
  - 8 ms of each frame busy outside any swapchain (gamescope's shape): off 220 MHz 2.98 W, auto
    1000 MHz 4.12 W. So the first caveat above is what the detector does: confirmed for the shape,
    not yet for gamescope's own composite waits.
  - 8 ms of each frame in `vkAcquireNextImageKHR` (a headless swapchain with every image held):
    auto stays at 220 MHz (3.09 W) after its first 250 ms window, which boosts once (6.6 ms vs
    8.85 ms for the first 128 frames); always still goes to 1000 MHz (4.26 W).
  - 0.5 ms of each frame in acquire, under the 5% mark: auto boosts (1000 MHz).
  - The boost holds in every block of 128 submits, on a ring long past its first wrap: the case
    `0290` fixes. Not A/B'd against a kernel without it.
  qcom-battmgr's `power_now` is stale on this board (a constant 42 W); the watts are
  `current_now` x `voltage_now`.

  **HW check owed:** a game capped at 30 should keep today's GPU clock, with Steam's scaling filter
  off and on (gamescope's composite waits); an uncapped GPU-bound game should not lose fps; a
  Vulkan game that blocks on the GPU should boost. If the gamescope case boosts,
  `tu_wait_deadline=0` for gamescope in drirc is the narrow fix.

- **0020-ir3-allow-const-src1-src3-for-dp2acc-dp4acc-on-a7xx-gen2.patch** — zrprod9-cmyk, armada
  PR #814 (merged 2026-12-08, their `0027`), not posted upstream, body identical. `ir3_valid_flags()`
  lets every cat3 ALU instruction read the const file except `dp2acc`/`dp4acc`, an empty case since
  they were added (mesa c1d5c318bc07) with no reason given. So an int8 dot product with a uniform
  operand (network weights in the const file, a bias accumulator) copied it into a GPR with a `mov`
  on every use. src1 and src3 may now be const; src2 never (the cat3 rule after the switch rejects
  it), and relative (`a0.x`) const access stays out. Behind a new `has_dp4acc_const_src` property,
  set for `a7xx_gen2` only: of our GPUs, the A740 (SM8550). `0021` adds the A750 and A830; the A650
  compiles as before.
  Only shaders with such dot products change (FSR 4's int8 path and the like). The Turnip build id
  moves, so shader caches rebuild once. The disassembler prints a harmless decode warning for these
  instructions with a const source.

  The author's numbers, Retroid Pocket 6 (A740), GPU pinned at 680 MHz, mesa 26.2.4: FSR 4 4.1.1
  performance mode, 960x540 to 1080p, 17.1 to 14.8 ms per frame, output bit-identical over 40
  frames; dEQP-VK integer dot product tests (1394) unchanged; their const-operand test, 294 912
  results against the CPU, 0 mismatches, 53 of 53 dot products taking a const source.

  **Synthetic checks** (`tools/mesa-synth` `dot` / `dot-perf`, Pocket ACE (A740), 2026-12-09),
  against the same build with only 0020 reversed (`work/ab-mesa/rebuild-0020.sh`):
  - `dot`: 75 variants (udot / sudot / sdot, plain / + c / AccSat, each operand from a register, a
    uniform at a fixed index or a uniform at a per-invocation index), 65 536 results each, exact
    with both drivers on edge-heavy inputs. Baseline: no `dp4acc` reads a const. With 0020: 560 do,
    none as src2 and none relatively. Where a uniform is src1 or src3 the shader shrinks (sudot + c
    with both uniform 104 to 78 instructions, everything uniform 78 to 46); uniform src2,
    per-invocation indices and sdot (no native sdot on the A740: lowered to ALU) compile the same.
    An immediate accumulator (the 0 of a plain dot) also comes from the const file now.
  - `dot-perf`: an int8 layer loop with uniform weights and bias (65 536 invocations x 1536 rounds
    x 64 `dp4acc`), GPU pinned at 680 MHz, session frozen, 5 interleaved rounds: 17.126 to 10.340
    ms (-39.6%), every round within 2 us; 354 to 286 instructions (69 to 1 mov), 12 registers
    both; identical output.

  **HW check owed:** a game with FSR 4's int8 path on the A740, with and without it.

- **0021-freedreno-allow-const-src1-src3-for-dp2acc-dp4acc-on-the-a750-and-a830.patch** — ours, not
  posted. Sets 0020's `has_dp4acc_const_src` for the A750 (SM8650; the same entry covers the Adreno
  753) and the A830 (SM8750). Both have the compliant dp4acc (native sdot, native saturation,
  different signedness encoding), which the author did not test. It goes in those GPUs' own
  properties, not `a7xx_gen3`: every a8xx GPU inherits that, and the A810, A829, A840 and X2 are
  untested.

  **Synthetic checks** (`tools/mesa-synth`, Pocket FIT (A750), 2026-12-09), the installed driver
  against the same build with the flag also set (`work/ab-mesa/rebuild-gen3.sh`, which set it in
  `a7xx_gen3`; on the A750 the resulting properties are the same):
  - `dot`: 75 variants x 65 536 results exact with both drivers; 0 to 720 `dp4acc` reading a
    const (sdot and the saturating forms use dp4acc natively here, so more variants gain than on
    the A740), none as src2 or relatively; sudot + c with both uniform 104 to 78 instructions,
    everything uniform 78 to 46. No GPU fault or hangcheck in dmesg over all runs.
  - `dot-perf`, session frozen, 5 interleaved rounds: 16.999 to 10.065 ms at a pinned 680 MHz, 11.010
    to 6.519 ms at 1050 MHz (-40.8% at both; the times scale with the clock, so nothing
    throttled); 354 to 286 instructions, 12 registers both; output identical, and identical to
    the A740's.

  Odin 3 (A830), same day, same test driver (the flag reaches the A830 through `a7xx_gen3` there):
  - `dot`: 75 variants exact with both drivers; 0 to 720 const `dp4acc`, none as src2 or
    relatively; everything uniform 79 to 47 instructions. No GPU fault or hangcheck in dmesg.
  - `dot-perf`: 17.409 to 10.149 ms at a pinned 660 MHz, 10.447 to 6.091 ms at 1100 MHz (-41.7% at
    both); 387 to 319 instructions, 12 registers both; output identical to the A740's and A750's.

  **HW check owed:** a game with FSR 4's int8 path on the A750 or A830, with and without it.

- **0022-tu-lrz-flush-lrz-after-the-clear-at-the-start-of-a-render-pass.patch** — sunshineinabox
  (2027-01-01), retroforge `a737b6b` (their `0059`), not posted upstream yet, body identical. At the
  start of a pass that clears depth, `tu_lrz_clear()` sent `LRZ_CLEAR` with no LRZ flush behind it,
  unlike Turnip's other LRZ clears. When an earlier pass had written the same depth buffer, draws
  could still be tested against its old LRZ values and be culled in 8x8 blocks. Moving Out (D3D11,
  DXVK) lost its dialogue box this way on the Retroid Pocket 5 and its HUD on the Pocket Max, both
  A650 (issue #177; `TU_DEBUG=nolrzfc` avoids it). All GPUs: no chip check, one more event per
  depth-clearing pass that uses LRZ fast clear or direction tracking.

  The author's results, not repeated here: on a Retroid Pocket 5, switching the flush while the game
  ran, the box was broken without it and complete with it in three rounds out of three. Their
  two-pass test program was wrong in 10 of 10 runs before and 0 of 10 after (sysmem, GMEM, and GMEM
  with binning forced). Qualcomm's driver flushes here on the A650, A740, A750 and A830. Cost: none
  measured, except 4-9 us of a 455 us pass with binning forced, which may be noise. CTS 1.4.6.2 on
  the A650: no failures in 241,542 render-pass, depth and draw cases with binning forced, nor in every
  40th case of the whole suite. Other GPUs were not run.

  Independent of `0017`, which resets `LRZ_CNTL` at the end of tiling; this runs at the start of the
  pass, where `LRZ_CNTL` has just been written. Drop when Mesa flushes here.

  **HW check owed:** Moving Out on the Pocket Max without `TU_DEBUG=nolrzfc`: the HUD and dialogue
  box complete while the camera moves. One game each on an A7xx and the A830.

- **0023-tu-reset-the-ubwc-flags-of-undefined-d16-images-on-a6xx.patch** — sunshineinabox
  (2027-01-01), retroforge `7e0a731` (their `0060`), not posted upstream yet, body identical. Vulkan
  lets an app bind several images to one piece of memory and use them in turn, if it transitions each
  from UNDEFINED. A D16 image used that way starts with the UBWC flags the previous image left, and
  an A650 rendering to it in sysmem resets the whole device, with nothing in the kernel log (D24 and
  D32 do not). This clears the flags on the transition, both in barriers and in a render pass whose
  attachment starts UNDEFINED. Turnip's hidden MSRTSS images
  (`VK_EXT_multisampled_render_to_single_sampled`) share memory with no transition to hook, so their
  D16 ones are no longer compressed. A6xx only (`chip == 6`): of our GPUs, the A650.

- **0024-tu-write-back-uche-when-image-contents-become-undefined.patch** — sunshineinabox
  (2027-01-01), retroforge `7e0a731` (their `0061`), not posted upstream yet, body identical; goes on
  top of `0023`. LRZ lives in the depth image's memory and is written through UCHE, which Turnip did
  not write back when the memory went to another image, so the old image's LRZ fast-clear data could
  land on top of the new one: wrong pixels. UCHE is now written back on every transition from
  UNDEFINED, and before render passes with hidden MSRTSS images. All GPUs, all formats.

  The author's results for both, A650 only, not repeated here: their aliasing test program is clean
  in sysmem and default mode; CTS
  `multi_renderpass.*_r32g32b32a32_uint_d16_unorm.random_264` and its dynamic-rendering twin, which
  failed in sysmem after other tests, are fixed by `0024`. Cost in Moving Out, both patches switched
  on and off while it ran: 18.93 ms of GPU time a frame without, 18.92 with, at 587 MHz; 16.51 and
  16.51 at 800 MHz. Drop each when Mesa has it.

  **HW check owed:** a few D3D11/D3D12 games on the Pocket Max (A650), for resets and GPU time. For
  `0024`, which reaches every GPU, one game each on an A7xx and the A830 with the same GPU time as
  before: DXVK and vkd3d transition from UNDEFINED often, and only the A650 was measured.

- **0025-tu-emit-events-after-long-fragment-shaders-on-a650.patch** — sunshineinabox (2026-12-19),
  retroforge `e398175` (their `0055`), posted as Mesa MR 47656 (open, head `4c0944c9`; same code). Body
  identical; the second `tu_cmd_buffer.cc` hunk takes the MR's context, since retroforge's sits on an
  autotune probe we do not carry. After a fragment shader of 42 or more instrlen units, one of the
  A650's three shader processors can keep an earlier fragment shader's instruction cache layout and
  constants at a later program switch: SMMU faults, or a hang. Qualcomm's driver emits two
  `DEBUG_LABEL` events before every new program once such a shader has been used, until the device is
  destroyed; Turnip now does the same. A650 only;
  `FD_DEV_FEATURES=fs_switch_label_instrlen=0` turns it off.

  The author's results, Pocket Max, not repeated here: the Belmont's Curse demo (Steam) faulted or hung
  at random soon after its intro. gfxreconstruct replays of it completed 7 of 7 with the events and no
  fault; without them 6 of 6, one with a shader processor fault. That is a weak A/B on its own. Their
  earlier version (one event, when two shaders in a row added up to more than 64 units) completed 19 of
  19 replays against 14 of 20 without. Same fps. The rule itself, 42 units and for the rest of the
  device's life, is from captures of Qualcomm's Android driver, which also applies it to the A620,
  A621, A622 and A660.

  Not covered: GL, Turnip's own clear and blit draws. Drop when the MR is in the Mesa we ship.

  **HW check owed:** on the Pocket Max, a game that hung or logged SMMU faults (the Belmont's Curse demo
  if at hand) for half an hour with none in `journalctl -k`, and unchanged GPU time in another.

## Dropped

- **0007-freedreno-a6xx-demote-ubwc-images-that-shaders-write.patch** — dropped 2026-12-05.
  sunshineinabox (2026-11-24), retroforge `0023` (f37f680), never posted upstream. Before a7xx
  (no `supports_uav_ubwc`) it demoted a UBWC image to tiled at its first bind for shader writes,
  for Unity's MSVO pass on an A610 (12.1 -> 2.0 ms for that dispatch, Megabonk +20%). On the
  Pocket Max (A650) it hangs the whole SoC in the native Linux Megabonk: RPMh requests time out,
  then the board resets from below Linux, with no GPU fault or hangcheck logged. Three runs with
  it reset at 1.8, 4.5 and 11.7 min; the same driver without it ran 33 min and quit cleanly
  (`FD_MESA_DEBUG=noubwc` and zink also held). The Windows build on Proton (Turnip) never hit it.
  The synthetic image-store checks (under 0009-0011 above) passed with it: the hang needs the
  game's workload.

- **0001-add-a830-chip-id.patch** — dropped at the 26.3.0 bump. It registered extra Adreno 830
  (SM8750) `chip_id`s in `src/freedreno/common/freedreno_devices.py`: the msm `0xffff44050001`
  and the KGSL `0x44050000`. 26.3.0 registers `0xffff44050001` itself, which matches the
  `0x44050001` our kernel's a830 entry reports (kernel patch `0280`), so the patch no longer
  applied. The KGSL id it would still add is dead here: we run the msm DRM driver, never KGSL.
  Visible change: upstream names that entry `Adreno (TM) 830v1`, so the renderer string on SM8750
  is now `830v1` rather than `830`.

  **HW check owed:** Turnip and freedreno must still recognise the GPU on an SM8750 board
  (`vulkaninfo` shows `DRIVER_ID_MESA_TURNIP`, `glxinfo -B` names freedreno). If they do not, the
  kernel is reporting a chip_id upstream does not list; restore the patch from git history.

- **0002-freedreno-ir3-vulkan-disable-bindless-ubo-const-lowering.patch** — dropped 2026-08-19
  (this file's history has the full write-up). It was a ROCKNIX-origin workaround (added there
  2026-05-12, never upstreamed) that made ir3's UBO-range analysis treat a bindless UBO load as a
  constant range only when the offset was also constant. ROCKNIX removed it on 2026-08-11 as "no
  longer needed" (`ROCKNIX/distribution#3167`), the UBO-range analysis it patched was reworked
  between mesa 26.0.0 and 26.2.0, and this file already marked it a removal candidate.

  **HW retest still owed:** being wrong costs miscompiled shaders — a hang or corruption in a
  Vulkan title, found by a player, not by a build. On the next flashed card, play the Vulkan test
  titles (Super Meat Boy, Garage Circuit Rally, plus at least one Proton title) and watch for
  corruption. If anything reproduces, restore the patch from git history AND record what
  reproduced — the note that was always missing from it.

- **Turnip autotune series (retroforge `0017`-`0019`, sunshineinabox), not taken** — measured
  2026-11-29 and turned down. Its three patches are retroforge's, rebased onto 26.3.1 in their
  ac7543b. 0017 replaces the bandwidth algorithm's byte-count weights with a per-GPU cost table
  (rows for A610, A613, A650, A740, A750, A830) and is on by default for native Vulkan. 0018 is
  `adapt` (`TU_AUTOTUNE_FLAGS=adapt`: time each pass and correct the prediction), off by default.
  0019 is the probe that builds table rows. Their drirc file (`02-retroforge-turnip-autotune.conf`)
  turns `adapt` on for every program and swaps upstream's `prefer_sysmem` for `bandwidth` under
  DXVK and vkd3d. Their numbers were all on an A610, which none of our boards has.

  On ours, measured with `tools/mesa-synth`, GPU pinned, the same spot each launch:
  - Synthetic frame (six passes, each built so GMEM or sysmem clearly wins), total GPU time against
    the per-pass best: on the Pocket Max (A650) +18.8% with 0017, +1.9% with upstream's model,
    +0.9% with adapt. The A650 row picks sysmem for the two depth-heavy, overdrawn passes (gbuffer
    1220 µs against 711 in GMEM, shadow 1100 against 589). On the Pocket FIT (A750) every mode
    lands within 7.0-7.4%.
  - Parking Garage Rally Circuit (Godot 4, native Vulkan through FEX), GPU busy at a 30 fps cap: on
    the Pocket Max 21.20% with 0017, 21.10% upstream, 21.24% adapt (always GMEM 20.51%); on the
    Odin 3 (A830) 5.53% in every mode.
  - Black The Fall (D3D11 through DXVK, the drirc's case), Pocket Max, GPU-bound, `DXVK_HUD=fps`:
    always GMEM 15.1 fps, always sysmem 14.3-15.8. With both bounds the same, no autotune setting
    can beat `prefer_sysmem` there.

  So 0017 is at best neutral in real games and loses on the A650 where its row is wrong, 0018 and
  the drirc win nothing, and 0019 is a developer tool. Revisit with new rows, or for a game that
  runs clearly faster under `TU_DEBUG=gmem` than by default.

  **Tried again 2026-12-11 and dropped again**, at retroforge `69fee6b6`: their `0017`-`0019`, `0042`
  (passes with SINGLE_PRIM_MODE timed in both modes) and `0050` (under `adapt`, learn the board's
  memory bandwidth from timed sysmem passes, following the slow ones). Their `26f581b5` set the A650
  row's bandwidth to 33,500 B/µs, the figure our probe measured on the Pocket Max on 2026-12-10, in
  place of the Flip 2's 52,407. All five applied to 26.3.2 with two hunks moved by hand. Measured on the
  Pocket Max (dev card, GPU pinned at 750 MHz; kit and output in `work/at-0050/`):
  - Synthetic frame, total over the per-pass best (5,430 µs), all modes from the one driver: default
    +11.3% (gbuffer now GMEM, but shadow still sysmem, 1,093 µs against 587), `TU_AUTOTUNE_CALIB=off`
    (upstream's model) +2.0%, `TU_AUTOTUNE_CALIB=force` (probe row) +11.2%, `adapt` +0.6%, `adapt`
    without `0050` +0.5%. `0050` learned a bandwidth scale of x1.063 on the corrected row: nothing to
    correct on this board.
  - Parking Garage Rally Circuit (native x86 Vulkan through FEX), 30 fps cap, start line, GPU busy:
    default 18.57%, upstream model 18.64%, `adapt` 18.62%, forced GMEM 18.00%. No harm, and no mode
    switches the pass that leaves ~3% against GMEM.

  Not covered, and the reasons to look again: a native Vulkan game with real-time shadow maps (the
  only place default mode lost); an A650 board whose bandwidth is far from the row (Flip 2, Thor), which
  is what `0050` exists for; and D3D games, which only reach any autotune if a drirc replaces upstream's
  `prefer_sysmem` for DXVK and vkd3d, as retroforge's `02-retroforge-turnip-autotune.conf` does (with
  `adapt` for every program). Their D3D gain was measured on an A610 only.

Patches apply `-p1` against the upstream mesa tree, in the order listed in
[`../source.pin`](../source.pin)'s `patches:` line. If a declared patch is missing or fails to
apply, `build-overlay.sh` / `makepkg` fails fast before the package is built.
