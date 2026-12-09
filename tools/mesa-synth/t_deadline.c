// mesasynth -- 0019 (vulkan: fence-wait deadline unless paced) and kernel 0290 (msm: the deadline
// boost after fence numbers wrap).
//
// 0019 makes a blocking vkWaitForFences pass DRM_SYNCOBJ_WAIT_FLAGS_WAIT_DEADLINE with a deadline of
// now, and msm answers a near deadline with a QoS floor of twice the current GPU clock for 50 ms. In
// the default auto mode (tu_wait_deadline=1) it does so only while the application is not paced:
// one that spends more than a tenth of each 250 ms window asleep in acquire / present / present-wait
// is paced and gets no deadlines; under a twentieth, or with no swapchain call for 500 ms, it gets
// them again. 0290 is what makes the kernel side work at all after a ring's first 256 submits: msm's
// fence numbers start at 0xffffff00, and before it the deadline fence latched there and read as
// already signalled after the wrap, so no deadline ever boosted again.
//
// Each run is one frame loop, the shape 0019 targets: submit a fixed compute load, block on its
// fence, then spend MESASYNTH_GAP_MS on the CPU. Of that gap, MESASYNTH_PACE_MS is spent either
// inside vkAcquireNextImageKHR of a headless swapchain whose images are all held (MESASYNTH_SWAPCHAIN=1:
// what the pacing detector counts as sleeping in the swapchain) or busy on the CPU outside it (=0),
// the rest in nanosleep. The driver mode comes from the tu_wait_deadline environment variable, which
// driconf reads; run.sh runs every combination. Read-only on the device: a thread samples the GPU
// devfreq cur_freq every 2 ms and the battery's power every 50 ms.
//
// METRIC deadline-gpu-ms (GPU time of the load, median), deadline-wait-ms (submit to fence, median),
// deadline-mhz (time-weighted GPU clock), deadline-watts (battery draw, mean), all after a warm-up;
// INFO lines give the GPU time per block of 128 submits, to show a boost holding past the wrap.
#define _GNU_SOURCE
#include "synth.h"

#include <dirent.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define WARMUP 96
#define BLOCK 128

static double env_num(const char *name, double def)
{
    const char *v = getenv(name);
    return v && *v ? atof(v) : def;
}

// ---- read-only samplers ----------------------------------------------------------------------------
typedef struct {
    char freq_path[512], power_dir[512];
    atomic_bool run, measuring;
    pthread_t th;
    // time-weighted GPU clock and battery power while measuring
    double mhz_area, mhz_time, mhz_max;
    double watt_sum;
    int watt_n;
    char status[32];
} Sampler;

static bool read_num(const char *path, double *v)
{
    FILE *f = fopen(path, "r");
    if (!f) return false;
    bool ok = fscanf(f, "%lf", v) == 1;
    fclose(f);
    return ok;
}

static void find_paths(Sampler *s)
{
    DIR *d = opendir("/sys/class/devfreq");
    struct dirent *e;
    while (d && (e = readdir(d)))
        if (strstr(e->d_name, "gpu")) {
            snprintf(s->freq_path, sizeof(s->freq_path), "/sys/class/devfreq/%s/cur_freq", e->d_name);
            break;
        }
    if (d) closedir(d);
    d = opendir("/sys/class/power_supply");
    while (d && (e = readdir(d))) {
        if (e->d_name[0] == '.') continue;
        char p[600], type[32] = "";
        snprintf(p, sizeof(p), "/sys/class/power_supply/%s/type", e->d_name);
        FILE *f = fopen(p, "r");
        if (!f) continue;
        if (!fgets(type, sizeof(type), f)) type[0] = 0;
        fclose(f);
        if (!strncmp(type, "Battery", 7)) {
            snprintf(s->power_dir, sizeof(s->power_dir), "/sys/class/power_supply/%s", e->d_name);
            break;
        }
    }
    if (d) closedir(d);
}

static double battery_watts(const Sampler *s)
{
    char p[600];
    double w, ua, uv;
    // current x voltage first: qcom-battmgr's power_now is a stale field (a constant 42 W on the
    // Pocket ACE) while its current_now changes on every read.
    snprintf(p, sizeof(p), "%s/current_now", s->power_dir);
    bool have_ua = read_num(p, &ua);
    snprintf(p, sizeof(p), "%s/voltage_now", s->power_dir);
    if (have_ua && read_num(p, &uv)) return (ua < 0 ? -ua : ua) * uv / 1e12;
    snprintf(p, sizeof(p), "%s/power_now", s->power_dir);
    if (read_num(p, &w)) return w / 1e6;
    return -1;
}

static void *sampler_main(void *arg)
{
    Sampler *s = arg;
    double last = now_ms(), last_watt = 0, cur = 0;
    struct timespec two_ms = {0, 2000000};
    while (atomic_load(&s->run)) {
        nanosleep(&two_ms, NULL);
        double t = now_ms(), hz;
        if (s->freq_path[0] && read_num(s->freq_path, &hz)) cur = hz / 1e6;
        if (atomic_load(&s->measuring)) {
            s->mhz_area += cur * (t - last);
            s->mhz_time += t - last;
            if (cur > s->mhz_max) s->mhz_max = cur;
            if (s->power_dir[0] && t - last_watt >= 50) {
                double w = battery_watts(s);
                if (w >= 0) {
                    s->watt_sum += w;
                    s->watt_n++;
                }
                last_watt = t;
            }
        }
        last = t;
    }
    return NULL;
}

// ---- headless swapchain with every image held --------------------------------------------------------
typedef struct {
    VkSurfaceKHR surf;
    VkSwapchainKHR sc;
    VkFence fence;
    uint32_t held;
} Pacer;

static bool pacer_new(Pacer *p)
{
    memset(p, 0, sizeof(*p));
    if (!C.has_wsi) return false;
    VkHeadlessSurfaceCreateInfoEXT hci = {.sType = VK_STRUCTURE_TYPE_HEADLESS_SURFACE_CREATE_INFO_EXT};
    VKCHECK(vkCreateHeadlessSurfaceEXT(C.inst, &hci, NULL, &p->surf));
    VkSurfaceCapabilitiesKHR caps;
    VKCHECK(vkGetPhysicalDeviceSurfaceCapabilitiesKHR(C.pd, p->surf, &caps));
    uint32_t nf = 1;
    VkSurfaceFormatKHR fmt;
    VkResult r = vkGetPhysicalDeviceSurfaceFormatsKHR(C.pd, p->surf, &nf, &fmt);
    if (r != VK_SUCCESS && r != VK_INCOMPLETE) die("surface formats -> %d", r);
    VkExtent2D ext = caps.currentExtent.width == UINT32_MAX ? (VkExtent2D){64, 64} : caps.currentExtent;
    VkSwapchainCreateInfoKHR sci = {.sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR,
                                    .surface = p->surf,
                                    .minImageCount = caps.minImageCount,
                                    .imageFormat = fmt.format,
                                    .imageColorSpace = fmt.colorSpace,
                                    .imageExtent = ext,
                                    .imageArrayLayers = 1,
                                    .imageUsage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT,
                                    .preTransform = VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR,
                                    .compositeAlpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR,
                                    .presentMode = VK_PRESENT_MODE_FIFO_KHR,
                                    .clipped = VK_TRUE};
    VKCHECK(vkCreateSwapchainKHR(C.dev, &sci, NULL, &p->sc));
    VkFenceCreateInfo fci = {.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
    VKCHECK(vkCreateFence(C.dev, &fci, NULL, &p->fence));
    // Acquire until none is left: from then on every acquire waits out its timeout.
    for (;;) {
        uint32_t idx;
        r = vkAcquireNextImageKHR(C.dev, p->sc, 0, VK_NULL_HANDLE, p->fence, &idx);
        if (r != VK_SUCCESS && r != VK_SUBOPTIMAL_KHR) break;
        VKCHECK(vkWaitForFences(C.dev, 1, &p->fence, VK_TRUE, 1000000000ull));
        VKCHECK(vkResetFences(C.dev, 1, &p->fence));
        if (++p->held > 16) die("headless swapchain hands out images without end");
    }
    return true;
}

static void pacer_free(Pacer *p)
{
    if (!p->sc) return;
    vkDestroyFence(C.dev, p->fence, NULL);
    vkDestroySwapchainKHR(C.dev, p->sc, NULL);
    vkDestroySurfaceKHR(C.inst, p->surf, NULL);
}

static void spin_ms(double ms)
{
    double end = now_ms() + ms;
    while (now_ms() < end) {
    }
}

static void sleep_ms(double ms)
{
    if (ms <= 0) return;
    struct timespec ts = {(time_t)(ms / 1000), (long)((ms - (time_t)(ms / 1000) * 1000) * 1e6)};
    nanosleep(&ts, NULL);
}

// ---- the load ----------------------------------------------------------------------------------------
static const char *LOAD_CS =
    "#version 450\n"
    "layout(local_size_x = 64) in;\n"
    "layout(std430, binding = 0) writeonly buffer Out { uint o[]; };\n"
    "layout(push_constant) uniform PC { uint iters; } pc;\n"
    "void main() {\n"
    "    uint x = gl_GlobalInvocationID.x, y = x * 2654435761u;\n"
    "    for (uint i = 0u; i < pc.iters; i++) {\n"
    "        x = x * 1664525u + 1013904223u;\n"
    "        y ^= x >> 13;\n"
    "        y = (y << 5) | (y >> 27);\n"
    "    }\n"
    "    o[gl_GlobalInvocationID.x] = x ^ y;\n"
    "}\n";

static int cmp_double(const void *a, const void *b)
{
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}

static double median(double *v, int n)
{
    qsort(v, n, sizeof(double), cmp_double);
    return n ? v[n / 2] : 0;
}

void test_deadline(void)
{
    const int frames = (int)env_num("MESASYNTH_FRAMES", 600);
    const uint32_t iters = (uint32_t)env_num("MESASYNTH_ITERS", 6144);
    const uint32_t groups = (uint32_t)env_num("MESASYNTH_GROUPS", 256);
    const double gap = env_num("MESASYNTH_GAP_MS", 10), pace = env_num("MESASYNTH_PACE_MS", 0);
    const bool swapchain = env_num("MESASYNTH_SWAPCHAIN", 0) != 0;
    const char *mode = getenv("tu_wait_deadline");
    if (frames <= WARMUP) die("MESASYNTH_FRAMES must be over %d", WARMUP);
    if (pace > gap) die("MESASYNTH_PACE_MS (%.1f) is part of MESASYNTH_GAP_MS (%.1f)", pace, gap);

    Pacer pacer;
    if (swapchain && !pacer_new(&pacer)) {
        skip("deadline", "no VK_EXT_headless_surface / VK_KHR_swapchain");
        return;
    }
    info("deadline: tu_wait_deadline=%s, %d frames, load %u groups x %u iterations, gap %.1f ms of which "
         "%.1f ms %s",
         mode ? mode : "(default)", frames, groups, iters, gap, pace,
         !pace ? "-" : swapchain ? "in vkAcquireNextImageKHR" : "busy outside the swapchain");
    if (swapchain) info("deadline: headless swapchain, %u images held", pacer.held);

    Buf out = buf_new((VkDeviceSize)groups * 64 * 4);
    VkDescriptorType t = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
    VkDescriptorSetLayout dsl = dsl_new(1, &t, VK_SHADER_STAGE_COMPUTE_BIT);
    VkPipelineLayout pl = pl_new(dsl, 4, VK_SHADER_STAGE_COMPUTE_BIT);
    Buf *bufs[1] = {&out};
    VkDescriptorSet ds = ds_new(dsl, 1, &t, bufs);
    VkPipeline p = compute_pipe(pl, shader("comp", LOAD_CS), NULL);
    VkQueryPoolCreateInfo qci = {.sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
                                 .queryType = VK_QUERY_TYPE_TIMESTAMP, .queryCount = 2};
    VkQueryPool qp;
    VKCHECK(vkCreateQueryPool(C.dev, &qci, NULL, &qp));

    static Sampler s;
    memset(&s, 0, sizeof(s));
    find_paths(&s);
    if (!s.freq_path[0]) info("deadline: no GPU devfreq node, no clock samples");
    if (s.power_dir[0]) {
        char sp[600];
        snprintf(sp, sizeof(sp), "%s/status", s.power_dir);
        FILE *f = fopen(sp, "r");
        if (f && fgets(s.status, sizeof(s.status), f)) s.status[strcspn(s.status, "\n")] = 0;
        if (f) fclose(f);
    }
    atomic_store(&s.run, true);
    if (pthread_create(&s.th, NULL, sampler_main, &s)) die("pthread_create");

    double *gpu = calloc(frames, sizeof(double)), *wait = calloc(frames, sizeof(double));
    for (int f = 0; f < frames; f++) {
        if (f == WARMUP) atomic_store(&s.measuring, true);
        cb_begin();
        vkCmdResetQueryPool(C.cb, qp, 0, 2);
        vkCmdBindPipeline(C.cb, VK_PIPELINE_BIND_POINT_COMPUTE, p);
        vkCmdBindDescriptorSets(C.cb, VK_PIPELINE_BIND_POINT_COMPUTE, pl, 0, 1, &ds, 0, NULL);
        vkCmdPushConstants(C.cb, pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, 4, &iters);
        vkCmdWriteTimestamp(C.cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, qp, 0);
        vkCmdDispatch(C.cb, groups, 1, 1);
        vkCmdWriteTimestamp(C.cb, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, qp, 1);
        double t0 = now_ms();
        cb_submit_wait();
        wait[f] = now_ms() - t0;
        uint64_t ts[2];
        VKCHECK(vkGetQueryPoolResults(C.dev, qp, 0, 2, sizeof(ts), ts, 8,
                                      VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WAIT_BIT));
        gpu[f] = (double)(ts[1] - ts[0]) * C.props.limits.timestampPeriod / 1e6;

        double g0 = now_ms();
        if (pace > 0) {
            if (swapchain) {
                uint32_t idx;
                VkResult r = vkAcquireNextImageKHR(C.dev, pacer.sc, (uint64_t)(pace * 1e6), VK_NULL_HANDLE,
                                                   pacer.fence, &idx);
                if (r != VK_NOT_READY && r != VK_TIMEOUT) die("acquire with every image held -> %d", r);
            } else {
                spin_ms(pace);
            }
        }
        sleep_ms(gap - (now_ms() - g0));
    }
    atomic_store(&s.measuring, false);
    atomic_store(&s.run, false);
    pthread_join(s.th, NULL);

    for (int b = 0; b + BLOCK <= frames; b += BLOCK) {
        double tmp[BLOCK];
        memcpy(tmp, gpu + b, sizeof(tmp));
        info("deadline: submits %4d-%4d GPU %.3f ms (median)", b, b + BLOCK - 1, median(tmp, BLOCK));
    }
    int n = frames - WARMUP;
    metric("deadline-gpu-ms", median(gpu + WARMUP, n), "ms");
    metric("deadline-wait-ms", median(wait + WARMUP, n), "ms");
    if (s.mhz_time > 0) {
        metric("deadline-mhz", s.mhz_area / s.mhz_time, "MHz");
        metric("deadline-mhz-max", s.mhz_max, "MHz");
    }
    if (s.watt_n) {
        info("deadline: battery %s, %d power samples", s.status, s.watt_n);
        metric("deadline-watts", s.watt_sum / s.watt_n, "W");
    }

    free(gpu);
    free(wait);
    vkDestroyQueryPool(C.dev, qp, NULL);
    vkDestroyPipeline(C.dev, p, NULL);
    vkDestroyPipelineLayout(C.dev, pl, NULL);
    vkDestroyDescriptorSetLayout(C.dev, dsl, NULL);
    buf_free(&out);
    if (swapchain) pacer_free(&pacer);
}
