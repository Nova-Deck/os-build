// mesasynth -- synthetic checks for the Turnip / freedreno patches in packages/mesa/patches.
//
// Usage: mesasynth <test>... | all
//   features   driver identity and the feature bits the patches change (0008)
//   int8       8-bit storage loads and stores, UBO and push-constant reads (0008)
//   tess       tessellation matrix: input x output control points, static and dynamic (0009)
//   preamble   fragment shaders whose preamble cannot fit the const file (0011)
//   compile    pipeline compile time of large unrolled shaders (0010)
//   autotune [frames]  per-pass GPU time of a synthetic frame (autotune)
//   gl-ubwc    GLES image stores into UBWC textures, content and speed (0007)
//   gl-tess    the tess matrix through freedreno (0015, the GL half of 0009)
//   coherent   flush/invalidate cost and correctness per host-visible memory type (0018)
//   lrz [iterations]  LRZ state across render passes, checked against a CPU model (0017)
//   dot        packed int8 dot products with uniform operands, exact, plus their disassembly (0020)
//   dot-perf   GPU time of an int8 dot loop with uniform weights (0020)
//   deadline   GPU clock while a frame loop blocks on its own fences (0019, kernel 0290)
//
// Output is one line per result: PASS / FAIL / SKIP / INFO / METRIC. Exit status is 1 when any
// FAIL was printed, 2 on a fatal error. Run it through run.sh, which also does the A/B.
#include "synth.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static bool needs_vulkan(const char *t) { return strncmp(t, "gl-", 3) != 0; }

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: %s features|int8|tess|preamble|compile|autotune [frames]|gl-ubwc|gl-tess|coherent|lrz [iterations]|dot|dot-perf|deadline|all\n",
                argv[0]);
        return 2;
    }
    setvbuf(stdout, NULL, _IOLBF, 0);
    // Compile-time numbers mean nothing if a pipeline comes out of the disk cache.
    setenv("MESA_SHADER_CACHE_DISABLE", "true", 0);

    bool all = !strcmp(argv[1], "all");
    for (int i = 1; i < argc; i++) {
        C.want_exec_props |= !strncmp(argv[i], "dot", 3);
        C.want_wsi |= !strcmp(argv[i], "deadline");
    }
    bool vk_up = false;
    for (int i = 1; i < argc; i++) {
        const char *t = argv[i];
        if (!vk_up && (all || needs_vulkan(t))) {
            vk_init();
            vk_up = true;
        }
        if (all) {
            test_features();
            test_int8();
            test_tess();
            test_preamble();
            test_compile();
            test_autotune(240);
            test_gl_ubwc();
            test_gl_tess();
            break;
        } else if (!strcmp(t, "features")) {
            test_features();
        } else if (!strcmp(t, "int8")) {
            test_int8();
        } else if (!strcmp(t, "tess")) {
            test_tess();
        } else if (!strcmp(t, "preamble")) {
            test_preamble();
        } else if (!strcmp(t, "compile")) {
            test_compile();
        } else if (!strcmp(t, "autotune")) {
            int frames = 240;
            if (i + 1 < argc && atoi(argv[i + 1]) > 0) frames = atoi(argv[++i]);
            test_autotune(frames);
        } else if (!strcmp(t, "gl-ubwc")) {
            test_gl_ubwc();
        } else if (!strcmp(t, "gl-tess")) {
            test_gl_tess();
        } else if (!strcmp(t, "coherent")) {
            test_coherent();
        } else if (!strcmp(t, "dot")) {
            test_dot();
        } else if (!strcmp(t, "dot-perf")) {
            test_dot_perf();
        } else if (!strcmp(t, "deadline")) {
            test_deadline();
        } else if (!strcmp(t, "lrz")) {
            int iterations = 300;
            if (i + 1 < argc && atoi(argv[i + 1]) > 0) iterations = atoi(argv[++i]);
            test_lrz(iterations);
        } else {
            fprintf(stderr, "unknown test %s\n", t);
            return 2;
        }
    }
    printf("DONE failures=%d\n", failures());
    return failures() ? 1 : 0;
}
