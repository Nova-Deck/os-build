# mesa-synth

Synthetic on-device checks for the Turnip / freedreno patches in `packages/mesa/patches/`.
Each test targets what one patch changes, compares the GPU's output with a CPU reference, and
prints one line per result (`PASS` / `FAIL` / `SKIP` / `INFO` / `METRIC`).

| Test | Patch | What it checks |
|---|---|---|
| `features` | 0008 | `storageBuffer8BitAccess` and friends are exposed |
| `int8` | 0008 | 8-bit SSBO arithmetic, scattered byte stores, every-third-byte stores with intact neighbours, a std430 struct with 8-bit members, several bindings (the descriptor-stride-3 index math) |
| `tess` | 0009 | 1–32 input × 1–32 output control points × 3 domains; static, dynamic patch control points, instanced, and rasterized from a vertex buffer; every TCS sums all of `gl_in[]`, so a VS fiber that never ran shows up |
| `preamble` | 0011 | FS with 32–2048 hoistable uniform expressions, VS reading a UBO; exact output and compile time |
| `compile` | 0010 | compute shaders of 1000–8000 unrolled loads from one SSBO; exact output and compile time |
| `autotune [frames]` | autotune | per-pass GPU time of a six-pass frame built so GMEM or sysmem clearly wins per pass; judges any autotune change |
| `gl-tess` | 0015 | the `tess` matrix through freedreno (GLES 3.2): VS input from a vertex buffer, `GL_PATCH_VERTICES` per draw, single and instanced |
| `gl-ubwc` | 0007 | GLES: render → imageStore → FBO read / FBO draw / texelFetch / second store, five formats, exact; plus the 16-layer RGBA16F store timing |
| `coherent` | 0018 | per host-visible memory type: wall time of a whole-range `vkFlushMappedMemoryRanges` / `vkInvalidateMappedMemoryRanges` of 64 MiB (`MESASYNTH_FLUSH_MB`), and CPU→GPU after a flush / GPU→CPU after an invalidate, exact, with stale data primed in the CPU cache; on the cached non-coherent type, the same without the flush / invalidate as a control |
| `dot` | 0020 | packed int8 dot products (udot / sudot / sdot; plain, + c, AccSat) with each operand from a register, a uniform at a fixed index (const file) or a uniform at a per-invocation index (relative), exact against a CPU model; from the pipeline's disassembly (`VK_KHR_pipeline_executable_properties`), how many `dp*acc` read a const, and that none reads one as src2 or relatively |
| `dot-perf` | 0020 | GPU time of an int8 layer loop with uniform weights and bias, plus its instruction / register counts (`MESASYNTH_DOT_ROUNDS`, default 1536) |
| `deadline` | 0019, kernel 0290 | a frame loop that blocks on its own compute load, then spends `MESASYNTH_GAP_MS` (10) on the CPU, `MESASYNTH_PACE_MS` of it in `vkAcquireNextImageKHR` of a headless swapchain whose images are all held (`MESASYNTH_SWAPCHAIN=1`) or busy outside it; GPU time of the load, GPU clock (devfreq, sampled every 2 ms) and battery draw. The mode is the `tu_wait_deadline` environment variable |
| `lrz [iterations]` | 0017 | seeded sequences (`MESASYNTH_SEED`) of depth passes that clear or LOAD, D32 and D16, compare direction / depth writes / depth test switched mid-pass, partial render areas, followed by colour-only passes with and without draws, compute, depth-image clears and copies, image copies; every colour target, D32 depth and the compute output checked against a CPU model each iteration |

Every compile is salted, and `MESA_SHADER_CACHE_DISABLE=true` is set, so no cache hides a compile.

## Build and run

```sh
tools/mesa-synth/build.sh                       # -> work/mesa-synth/{mesasynth,run.sh}
scp work/mesa-synth/* root@<device>:/tmp/
ssh root@<device> /tmp/run.sh check             # correctness, installed + baseline driver
ssh root@<device> /tmp/run.sh autotune 3        # all autotune modes, 3 interleaved rounds
ssh root@<device> /tmp/run.sh coherent          # flush / invalidate ms per 64 MiB, both drivers
ssh root@<device> /tmp/run.sh lrz 2000          # 2000 iterations x {installed, baseline} x {default, gmem}
ssh root@<device> /tmp/run.sh dot               # exact + const operands per variant, both drivers
ssh root@<device> '/tmp/freeze-session.sh /tmp/pin-gpu.sh 680 /tmp/run.sh dot-perf 5'
ssh root@<device> '/tmp/freeze-session.sh /tmp/run.sh deadline 2'   # never pin the GPU for this one
```

`scp` does not keep the scripts' mode: `chmod +x /tmp/*.sh /tmp/mesasynth` after copying, or run
them through `sh`. `deadline` needs no second driver: `tu_wait_deadline=0` is the patch switched off.
`run.sh deadline` runs off / auto / always, without a swapchain, with 8 ms per frame busy outside one
(gamescope's shape) or asleep in acquire (paced), and with 0.5 ms in acquire (under the 5% mark), and
prints which of them 0019 should boost next to what happened.

`run.sh` compares against a second driver unpacked under `$AB` (default `/tmp/ab`), with an
`icd.json` / `egl.json` pointing at it. Everything stays in `/tmp`; GPU clocks are recorded and
never changed. `autotune` runs the frame under `TU_DEBUG=sysmem` and `TU_DEBUG=gmem` to get both
sides of every pass (the oracle), then the default and the baseline driver, scores each against the
oracle, and checks that every mode renders the same images. `MESASYNTH_MODES` adds modes, one
`name|ENV=VALUE ...` per line (e.g. `bandwidth|TU_AUTOTUNE_ALGO=bandwidth`).

Quieting the device for timing runs, both restoring on any exit:

```sh
/tmp/freeze-session.sh <cmd...>     # freeze the login scope (gamescope, Steam, CEF) while cmd runs
/tmp/pin-gpu.sh 750 <cmd...>        # GPU devfreq min = max = 750 MHz while cmd runs
```

Both write sysfs; use them only for a run the device's owner agreed to.

For a real game, A/B'd by relaunching it:

```sh
# Set once as the game's Steam launch options: /tmp/mode-env.sh %command%
# then switch the driver environment between launches from SSH:
printf 'TU_DEBUG=gmem\n' > /tmp/mesasynth-mode.env
/tmp/pin-gpu.sh 750 sh -c 'sleep 5; /tmp/gpu-busy.sh garagerally.x86_64 30 B1'
```

`gpu-busy.sh` reads the game's GPU time from its DRM fdinfo over the window (read-only); at a fixed
frame cap, less GPU time is less work per frame. A game that cannot reach the cap saturates it
(it reads over 100%: overlapping submits are each counted); read `DXVK_HUD=fps` there instead.

`MESASYNTH_FILTER=<substring>` limits `tess` / `gl-tess` to the configs whose name contains it
(see #164). `MESASYNTH_PATCHES=<n>` (1..4096, default 257) sets the patches per draw for both.

`MESASYNTH_DUMP=<dir>` makes `dot` / `dot-perf` write each shader's IR3 assembly to
`<dir>/<variant>.txt`. Without its first line, a dump parses back: saved as `<blake3>.asm` (the
hash is on that first line) in the directory `IR3_SHADER_OVERRIDE_PATH` names, it replaces that
shader, so one instruction can be edited and rerun.

## Limits

- `tess` and `gl-tess` pass on the unpatched driver on the A650, A750 and A830 (2026-11-29), so they
  show no regression but do not reproduce the bug 0009/0015 fix (found with a CTS hang on an A650,
  `dEQP-VK.tessellation.misc_draw.triangles_instances`).
- On a8xx, count `gpu fault` lines in dmesg as well as the PASS lines: #164 corrupts nothing the
  checks read back.
- `compile` and `preamble` times are CPU-bound; compare drivers built with the same flags, interleaved.
- `autotune` numbers depend on the GPU clock the governor gives; compare modes at the same cap.
- `lrz` targets state 0017 resets, but the hang it works around has no confirmed root cause: a
  clean baseline run does not prove the bug is absent. `run.sh lrz` reports the dmesg hangcheck and
  fault lines each run added next to the result; a device loss ends that run with `FATAL`.
- `deadline` paces by holding every image of a headless swapchain and letting acquire time out:
  what the pacing detector counts, not a real present. gamescope's own composite waits, a real
  vsync and a game's frame limiter still need a game. The battery draw includes the whole device
  (the CPU spin of the paced modes too); compare modes with the same pacing column.
- `deadline` cannot show `0290` by A/B without a kernel lacking it; on such a kernel no mode boosts
  once the ring has wrapped (256 submits after boot).
- `dot` and `dot-perf` count const operands from the disassembler text; it prints a decode
  warning (`no field 'IMMED_ENCODING'`) on `dp*acc` const sources that does not affect the code.
- `coherent` runs the native arm64 driver. Proton games run the x86 build under FEX, which carries
  the same patch, but its cache-maintenance cost under emulation is not measured here.
