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
```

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
- `coherent` runs the native arm64 driver. Proton games run the x86 build under FEX, which carries
  the same patch, but its cache-maintenance cost under emulation is not measured here.
