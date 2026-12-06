// mesasynth -- vkFlushMappedMemoryRanges / vkInvalidateMappedMemoryRanges per memory type (0018).
//
// Turnip used to clean or invalidate every cache line of a flushed range, HOST_COHERENT or not; a
// game that flushes whole coherent allocations every frame paid ~5 ms per 64 MiB on one core.
// 0018 skips BOs that are not cached_non_coherent. For every HOST_VISIBLE memory type this test:
//   - times a whole-range flush and invalidate of $MESASYNTH_FLUSH_MB (default 64) MiB, the cost
//     0018 removes for coherent types and must leave alone for the cached non-coherent one;
//   - checks CPU -> GPU (write, flush, GPU copy) and GPU -> CPU (GPU fill, invalidate, CPU read)
//     exactly, with the CPU cache primed with stale data first, so a skipped flush or invalidate on
//     memory that needs it shows up as wrong words;
//   - on the cached non-coherent type only, runs both without the flush / invalidate as a control:
//     stale words there prove the check can see a missing one on this device.
#include "synth.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK_BYTES (1u << 20) // small enough to stay in the CPU caches for the stale-data control
#define FLUSH_ROUNDS 9

typedef struct {
    Buf b;
    uint32_t type;
    VkMemoryPropertyFlags flags;
} TypedBuf;

static bool typed_new(TypedBuf *t, uint32_t type, VkDeviceSize n)
{
    memset(t, 0, sizeof(*t));
    t->type = type;
    t->flags = C.mem.memoryTypes[type].propertyFlags;
    t->b.n = n;
    VkBufferCreateInfo bci = {.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = n,
                              .usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT |
                                       VK_BUFFER_USAGE_TRANSFER_DST_BIT};
    VKCHECK(vkCreateBuffer(C.dev, &bci, NULL, &t->b.b));
    VkMemoryRequirements mr;
    vkGetBufferMemoryRequirements(C.dev, t->b.b, &mr);
    if (!(mr.memoryTypeBits & (1u << type))) {
        vkDestroyBuffer(C.dev, t->b.b, NULL);
        return false;
    }
    VkMemoryAllocateInfo mai = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                                .allocationSize = mr.size, .memoryTypeIndex = type};
    VKCHECK(vkAllocateMemory(C.dev, &mai, NULL, &t->b.m));
    VKCHECK(vkBindBufferMemory(C.dev, t->b.b, t->b.m, 0));
    VKCHECK(vkMapMemory(C.dev, t->b.m, 0, VK_WHOLE_SIZE, 0, &t->b.p));
    return true;
}

static const char *type_name(VkMemoryPropertyFlags f)
{
    bool coh = f & VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, cached = f & VK_MEMORY_PROPERTY_HOST_CACHED_BIT;
    return coh && cached ? "cached-coherent" : coh ? "uncached-coherent" : cached ? "cached-noncoherent"
                                                                              : "uncached-noncoherent";
}

static VkMappedMemoryRange whole(VkDeviceMemory m)
{
    return (VkMappedMemoryRange){.sType = VK_STRUCTURE_TYPE_MAPPED_MEMORY_RANGE, .memory = m,
                                 .offset = 0, .size = VK_WHOLE_SIZE};
}

static int cmp_double(const void *a, const void *b)
{
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}

// Median wall time of one whole-range flush (or invalidate) of t.
static double time_sync(TypedBuf *t, bool flush)
{
    double ms[FLUSH_ROUNDS];
    VkMappedMemoryRange r = whole(t->b.m);
    for (int i = 0; i < FLUSH_ROUNDS; i++) {
        memset(t->b.p, i, t->b.n); // dirty every line, as a game's per-frame upload would
        double t0 = now_ms();
        VKCHECK(flush ? vkFlushMappedMemoryRanges(C.dev, 1, &r) : vkInvalidateMappedMemoryRanges(C.dev, 1, &r));
        ms[i] = now_ms() - t0;
    }
    qsort(ms, FLUSH_ROUNDS, sizeof(double), cmp_double);
    return ms[FLUSH_ROUNDS / 2];
}

static uint32_t pattern(uint32_t i, uint32_t salt) { return (i * 2654435761u) ^ salt; }

static void gpu_fill(VkBuffer b, uint32_t v)
{
    cb_begin();
    vkCmdFillBuffer(C.cb, b, 0, VK_WHOLE_SIZE, v);
    barrier_all(C.cb);
    cb_submit_wait();
}

static uint32_t read_all(volatile const uint32_t *p, size_t n)
{
    uint32_t x = 0;
    for (size_t i = 0; i < n; i++) x ^= p[i];
    return x;
}

// CPU writes a pattern over stale cached data, flushes (or not), the GPU copies it out.
// Returns the number of words the GPU did not see.
static size_t cpu_to_gpu(TypedBuf *t, Buf *dst, bool do_flush, uint32_t salt)
{
    size_t n = CHECK_BYTES / 4;
    uint32_t *p = t->b.p;
    VkMappedMemoryRange r = whole(t->b.m);
    gpu_fill(t->b.b, 0xdeaddeadu);                                    // memory: stale value
    VKCHECK(vkInvalidateMappedMemoryRanges(C.dev, 1, &r));            // CPU view: clean
    (void)read_all(p, n);                                             // lines now cached
    for (size_t i = 0; i < n; i++) p[i] = pattern((uint32_t)i, salt); // dirty in the cache
    if (do_flush) VKCHECK(vkFlushMappedMemoryRanges(C.dev, 1, &r));
    cb_begin();
    vkCmdCopyBuffer(C.cb, t->b.b, dst->b, 1, &(VkBufferCopy){0, 0, CHECK_BYTES});
    barrier_all(C.cb);
    cb_submit_wait();
    size_t bad = 0;
    const uint32_t *d = dst->p;
    for (size_t i = 0; i < n; i++) bad += d[i] != pattern((uint32_t)i, salt);
    return bad;
}

// CPU caches the old contents, the GPU overwrites them, the CPU invalidates (or not) and reads.
static size_t gpu_to_cpu(TypedBuf *t, bool do_invalidate, uint32_t v)
{
    size_t n = CHECK_BYTES / 4;
    VkMappedMemoryRange r = whole(t->b.m);
    gpu_fill(t->b.b, ~v);
    VKCHECK(vkInvalidateMappedMemoryRanges(C.dev, 1, &r));
    (void)read_all(t->b.p, n); // stale copy now in the CPU cache
    gpu_fill(t->b.b, v);
    if (do_invalidate) VKCHECK(vkInvalidateMappedMemoryRanges(C.dev, 1, &r));
    size_t bad = 0;
    volatile const uint32_t *p = t->b.p;
    for (size_t i = 0; i < n; i++) bad += p[i] != v;
    return bad;
}

static void one_type(uint32_t type, VkDeviceSize flush_bytes, double mib)
{
    VkMemoryPropertyFlags f = C.mem.memoryTypes[type].propertyFlags;
    const char *tn = type_name(f);
    TypedBuf big, small;
    if (!typed_new(&big, type, flush_bytes) || !typed_new(&small, type, CHECK_BYTES)) {
        skip("coherent", "memory type %u (%s) not usable for buffers", type, tn);
        return;
    }
    double fl = time_sync(&big, true), inv = time_sync(&big, false);
    char *n = strfmt("flush-t%u-%s", type, tn);
    metric(n, fl * 64.0 / mib, "ms/64MiB");
    free(n);
    n = strfmt("invalidate-t%u-%s", type, tn);
    metric(n, inv * 64.0 / mib, "ms/64MiB");
    free(n);

    Buf dst = buf_new(CHECK_BYTES);
    size_t up = cpu_to_gpu(&small, &dst, true, 0x5a5a0000u + type);
    size_t down = gpu_to_cpu(&small, true, 0x13579bdfu + type);
    if (up || down)
        fail(n = strfmt("coherent-t%u-%s", type, tn), "type %u: %zu words lost CPU->GPU after flush, %zu stale "
             "GPU->CPU after invalidate", type, up, down);
    else
        pass(n = strfmt("coherent-t%u-%s", type, tn), "type %u: CPU->GPU after flush and GPU->CPU after "
             "invalidate exact (%u words each)", type, CHECK_BYTES / 4);
    free(n);

    if ((f & VK_MEMORY_PROPERTY_HOST_CACHED_BIT) && !(f & VK_MEMORY_PROPERTY_HOST_COHERENT_BIT)) {
        size_t cu = cpu_to_gpu(&small, &dst, false, 0x0f0f0000u + type);
        size_t cd = gpu_to_cpu(&small, false, 0x2468ace0u + type);
        info("coherent control, type %u (%s) with the flush / invalidate left out: %zu of %u words "
             "lost CPU->GPU, %zu stale GPU->CPU%s", type, tn, cu, CHECK_BYTES / 4, cd,
             cu || cd ? " (the check can see a missing one)"
                      : " -- NOT sensitive here, a dropped flush would go unseen");
    }
    buf_free(&dst);
    buf_free(&small.b);
    buf_free(&big.b);
}

void test_coherent(void)
{
    const char *e = getenv("MESASYNTH_FLUSH_MB");
    int mib = e && atoi(e) > 0 ? atoi(e) : 64;
    for (uint32_t i = 0; i < C.mem.memoryTypeCount; i++) {
        VkMemoryPropertyFlags f = C.mem.memoryTypes[i].propertyFlags;
        info("memory type %u: flags 0x%x (%s)%s", i, f, type_name(f),
             f & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT ? "" : ", not host-visible: skipped");
        if (f & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) one_type(i, (VkDeviceSize)mib << 20, mib);
    }
}
