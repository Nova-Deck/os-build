// mesasynth -- Vulkan bring-up, object helpers and reporting shared by every test.
#define _GNU_SOURCE
#include "synth.h"

#include <dlfcn.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define DEF_FN(n) PFN_##n n;
VK_INST_FUNCS(DEF_FN)
VK_DEV_FUNCS(DEF_FN)
PFN_vkCmdSetPatchControlPointsEXT vkCmdSetPatchControlPointsEXT;
VK_WSI_INST_FUNCS(DEF_FN)
VK_WSI_DEV_FUNCS(DEF_FN)
VK_EXEC_DEV_FUNCS(DEF_FN)
#undef DEF_FN

Ctx C;

// ---- reporting ------------------------------------------------------------------------------------
static int g_fail;

void die(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fputs("FATAL ", stdout);
    vprintf(fmt, ap);
    fputc('\n', stdout);
    va_end(ap);
    fflush(stdout);
    exit(2);
}

static void line(const char *tag, const char *name, const char *fmt, va_list ap)
{
    printf("%s %s", tag, name);
    if (fmt && *fmt) {
        fputs(": ", stdout);
        vprintf(fmt, ap);
    }
    fputc('\n', stdout);
    fflush(stdout);
}

void pass(const char *name, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    line("PASS", name, fmt, ap);
    va_end(ap);
}

void fail(const char *name, const char *fmt, ...)
{
    va_list ap;
    g_fail++;
    va_start(ap, fmt);
    line("FAIL", name, fmt, ap);
    va_end(ap);
}

void skip(const char *name, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    line("SKIP", name, fmt, ap);
    va_end(ap);
}

void info(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fputs("INFO ", stdout);
    vprintf(fmt, ap);
    fputc('\n', stdout);
    va_end(ap);
    fflush(stdout);
}

void metric(const char *name, double v, const char *unit)
{
    printf("METRIC %s %.3f %s\n", name, v, unit);
    fflush(stdout);
}

int failures(void) { return g_fail; }

double now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

char *strfmt(const char *fmt, ...)
{
    va_list ap;
    char *out = NULL;
    va_start(ap, fmt);
    if (vasprintf(&out, fmt, ap) < 0) die("vasprintf");
    va_end(ap);
    return out;
}

void str_add(Str *s, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    int need = vsnprintf(NULL, 0, fmt, ap);
    va_end(ap);
    if (s->len + need + 1 > s->cap) {
        s->cap = (s->len + need + 1) * 2;
        s->s = realloc(s->s, s->cap);
        if (!s->s) die("oom");
    }
    va_start(ap, fmt);
    vsnprintf(s->s + s->len, need + 1, fmt, ap);
    va_end(ap);
    s->len += need;
}

// ---- bring-up -------------------------------------------------------------------------------------
static bool has_ext(const char *name)
{
    uint32_t n = 0;
    vkEnumerateDeviceExtensionProperties(C.pd, NULL, &n, NULL);
    VkExtensionProperties *e = calloc(n, sizeof(*e));
    vkEnumerateDeviceExtensionProperties(C.pd, NULL, &n, e);
    bool found = false;
    for (uint32_t i = 0; i < n && !found; i++) found = !strcmp(e[i].extensionName, name);
    free(e);
    return found;
}

static bool has_inst_ext(PFN_vkGetInstanceProcAddr gipa, const char *name)
{
    PFN_vkEnumerateInstanceExtensionProperties enumerate =
        (PFN_vkEnumerateInstanceExtensionProperties)gipa(NULL, "vkEnumerateInstanceExtensionProperties");
    uint32_t n = 0;
    if (!enumerate || enumerate(NULL, &n, NULL) != VK_SUCCESS) return false;
    VkExtensionProperties *e = calloc(n, sizeof(*e));
    enumerate(NULL, &n, e);
    bool found = false;
    for (uint32_t i = 0; i < n && !found; i++) found = !strcmp(e[i].extensionName, name);
    free(e);
    return found;
}

void vk_init(void)
{
    void *lib = dlopen("libvulkan.so.1", RTLD_NOW | RTLD_LOCAL);
    if (!lib) die("dlopen libvulkan.so.1: %s", dlerror());
    PFN_vkGetInstanceProcAddr gipa = (PFN_vkGetInstanceProcAddr)dlsym(lib, "vkGetInstanceProcAddr");
    PFN_vkCreateInstance create = (PFN_vkCreateInstance)gipa(NULL, "vkCreateInstance");

    VkApplicationInfo app = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
                             .pApplicationName = "mesasynth",
                             .apiVersion = VK_API_VERSION_1_3};
    const char *iexts[2];
    uint32_t niext = 0;
    if (C.want_wsi && has_inst_ext(gipa, VK_KHR_SURFACE_EXTENSION_NAME) &&
        has_inst_ext(gipa, VK_EXT_HEADLESS_SURFACE_EXTENSION_NAME)) {
        iexts[niext++] = VK_KHR_SURFACE_EXTENSION_NAME;
        iexts[niext++] = VK_EXT_HEADLESS_SURFACE_EXTENSION_NAME;
    }
    VkInstanceCreateInfo ici = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
                                .pApplicationInfo = &app,
                                .enabledExtensionCount = niext,
                                .ppEnabledExtensionNames = iexts};
    VKCHECK(create(&ici, NULL, &C.inst));
#define LOAD_I(n)                                                                                  \
    n = (PFN_##n)gipa(C.inst, #n);                                                                 \
    if (!n) die("missing %s", #n);
    VK_INST_FUNCS(LOAD_I)
#undef LOAD_I
    if (niext) {
#define LOAD_IO(n) n = (PFN_##n)gipa(C.inst, #n);
        VK_WSI_INST_FUNCS(LOAD_IO)
#undef LOAD_IO
    }

    uint32_t npd = 8;
    VkPhysicalDevice pds[8];
    VKCHECK(vkEnumeratePhysicalDevices(C.inst, &npd, pds));
    if (!npd) die("no Vulkan device");
    C.pd = pds[0];

    C.driver.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES;
    VkPhysicalDeviceProperties2 p2 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2,
                                      .pNext = &C.driver};
    vkGetPhysicalDeviceProperties2(C.pd, &p2);
    C.props = p2.properties;
    vkGetPhysicalDeviceMemoryProperties(C.pd, &C.mem);

    // Query every core feature plus the patch-control-points one, then enable what is there:
    // the tests decide for themselves whether a feature they need is missing.
    C.has_eds2 = has_ext(VK_EXT_EXTENDED_DYNAMIC_STATE_2_EXTENSION_NAME);
    C.eds2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTENDED_DYNAMIC_STATE_2_FEATURES_EXT;
    C.has_exec_props = C.want_exec_props &&
                       has_ext(VK_KHR_PIPELINE_EXECUTABLE_PROPERTIES_EXTENSION_NAME);
    C.has_wsi = niext && has_ext(VK_KHR_SWAPCHAIN_EXTENSION_NAME);
    VkPhysicalDevicePipelineExecutablePropertiesFeaturesKHR exec = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PIPELINE_EXECUTABLE_PROPERTIES_FEATURES_KHR,
        .pNext = C.has_eds2 ? &C.eds2 : NULL};
    C.f13.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES;
    C.f13.pNext = C.has_exec_props ? (void *)&exec : C.has_eds2 ? (void *)&C.eds2 : NULL;
    C.f12.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES;
    C.f12.pNext = &C.f13;
    C.f11.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES;
    C.f11.pNext = &C.f12;
    C.f2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2;
    C.f2.pNext = &C.f11;
    vkGetPhysicalDeviceFeatures2(C.pd, &C.f2);
    // Robustness changes the code Turnip emits for every buffer access; games mostly run without.
    C.f2.features.robustBufferAccess = VK_FALSE;
    C.f13.robustImageAccess = VK_FALSE;

    uint32_t nqf = 0;
    vkGetPhysicalDeviceQueueFamilyProperties(C.pd, &nqf, NULL);
    VkQueueFamilyProperties qfp[16];
    if (nqf > 16) nqf = 16;
    vkGetPhysicalDeviceQueueFamilyProperties(C.pd, &nqf, qfp);
    C.qf = UINT32_MAX;
    for (uint32_t i = 0; i < nqf && C.qf == UINT32_MAX; i++)
        if ((qfp[i].queueFlags & (VK_QUEUE_GRAPHICS_BIT | VK_QUEUE_COMPUTE_BIT)) ==
            (VK_QUEUE_GRAPHICS_BIT | VK_QUEUE_COMPUTE_BIT))
            C.qf = i;
    if (C.qf == UINT32_MAX) die("no graphics+compute queue");

    float prio = 1.0f;
    VkDeviceQueueCreateInfo qci = {.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
                                   .queueFamilyIndex = C.qf,
                                   .queueCount = 1,
                                   .pQueuePriorities = &prio};
    const char *exts[3];
    uint32_t next = 0;
    if (C.has_eds2) exts[next++] = VK_EXT_EXTENDED_DYNAMIC_STATE_2_EXTENSION_NAME;
    if (C.has_exec_props) exts[next++] = VK_KHR_PIPELINE_EXECUTABLE_PROPERTIES_EXTENSION_NAME;
    if (C.has_wsi) exts[next++] = VK_KHR_SWAPCHAIN_EXTENSION_NAME;
    VkDeviceCreateInfo dci = {.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
                              .pNext = &C.f2,
                              .queueCreateInfoCount = 1,
                              .pQueueCreateInfos = &qci,
                              .enabledExtensionCount = next,
                              .ppEnabledExtensionNames = exts};
    VKCHECK(vkCreateDevice(C.pd, &dci, NULL, &C.dev));
    C.f13.pNext = C.has_eds2 ? &C.eds2 : NULL; // exec lives on this stack frame only
#define LOAD_D(n)                                                                                  \
    n = (PFN_##n)vkGetDeviceProcAddr(C.dev, #n);                                                   \
    if (!n) die("missing %s", #n);
    VK_DEV_FUNCS(LOAD_D)
#undef LOAD_D
    if (C.has_eds2)
        vkCmdSetPatchControlPointsEXT = (PFN_vkCmdSetPatchControlPointsEXT)vkGetDeviceProcAddr(
            C.dev, "vkCmdSetPatchControlPointsEXT");
#define LOAD_DO(n) n = (PFN_##n)vkGetDeviceProcAddr(C.dev, #n);
    if (C.has_wsi) {
        VK_WSI_DEV_FUNCS(LOAD_DO)
    }
    if (C.has_exec_props) {
        VK_EXEC_DEV_FUNCS(LOAD_DO)
    }
#undef LOAD_DO
    vkGetDeviceQueue(C.dev, C.qf, 0, &C.q);

    VkCommandPoolCreateInfo cpci = {.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
                                    .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
                                    .queueFamilyIndex = C.qf};
    VKCHECK(vkCreateCommandPool(C.dev, &cpci, NULL, &C.pool));
    VkCommandBufferAllocateInfo cbai = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
                                        .commandPool = C.pool,
                                        .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
                                        .commandBufferCount = 1};
    VKCHECK(vkAllocateCommandBuffers(C.dev, &cbai, &C.cb));
    VkFenceCreateInfo fci = {.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
    VKCHECK(vkCreateFence(C.dev, &fci, NULL, &C.fence));

    VkDescriptorPoolSize sizes[] = {
        {VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 4096},
        {VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1024},
        {VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 256},
    };
    VkDescriptorPoolCreateInfo dpci = {.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
                                       .flags = VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT,
                                       .maxSets = 2048,
                                       .poolSizeCount = 3,
                                       .pPoolSizes = sizes};
    VKCHECK(vkCreateDescriptorPool(C.dev, &dpci, NULL, &C.dpool));
}

// ---- objects --------------------------------------------------------------------------------------
static uint32_t memtype(uint32_t bits, VkMemoryPropertyFlags want)
{
    for (uint32_t i = 0; i < C.mem.memoryTypeCount; i++)
        if ((bits & (1u << i)) && (C.mem.memoryTypes[i].propertyFlags & want) == want) return i;
    die("no memory type for bits 0x%x flags 0x%x", bits, want);
}

Buf buf_new(VkDeviceSize n)
{
    Buf b = {.n = n};
    VkBufferCreateInfo bci = {.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
                              .size = n,
                              .usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT |
                                       VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT |
                                       VK_BUFFER_USAGE_TRANSFER_SRC_BIT |
                                       VK_BUFFER_USAGE_TRANSFER_DST_BIT |
                                       VK_BUFFER_USAGE_VERTEX_BUFFER_BIT};
    VKCHECK(vkCreateBuffer(C.dev, &bci, NULL, &b.b));
    VkMemoryRequirements mr;
    vkGetBufferMemoryRequirements(C.dev, b.b, &mr);
    VkMemoryAllocateInfo mai = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .allocationSize = mr.size,
        .memoryTypeIndex = memtype(mr.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
                                                          VK_MEMORY_PROPERTY_HOST_COHERENT_BIT)};
    VKCHECK(vkAllocateMemory(C.dev, &mai, NULL, &b.m));
    VKCHECK(vkBindBufferMemory(C.dev, b.b, b.m, 0));
    VKCHECK(vkMapMemory(C.dev, b.m, 0, VK_WHOLE_SIZE, 0, &b.p));
    return b;
}

void buf_free(Buf *b)
{
    vkDestroyBuffer(C.dev, b->b, NULL);
    vkFreeMemory(C.dev, b->m, NULL);
    memset(b, 0, sizeof(*b));
}

Img img_new(uint32_t w, uint32_t h, VkFormat f, VkSampleCountFlagBits s, VkImageUsageFlags u)
{
    bool depth = f == VK_FORMAT_D32_SFLOAT || f == VK_FORMAT_D24_UNORM_S8_UINT ||
                 f == VK_FORMAT_D16_UNORM;
    Img im = {.f = f, .w = w, .h = h, .s = s,
              .aspect = depth ? VK_IMAGE_ASPECT_DEPTH_BIT : VK_IMAGE_ASPECT_COLOR_BIT};
    VkImageCreateInfo ici = {.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
                             .imageType = VK_IMAGE_TYPE_2D,
                             .format = f,
                             .extent = {w, h, 1},
                             .mipLevels = 1,
                             .arrayLayers = 1,
                             .samples = s,
                             .tiling = VK_IMAGE_TILING_OPTIMAL,
                             .usage = u,
                             .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED};
    VKCHECK(vkCreateImage(C.dev, &ici, NULL, &im.i));
    VkMemoryRequirements mr;
    vkGetImageMemoryRequirements(C.dev, im.i, &mr);
    VkMemoryAllocateInfo mai = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .allocationSize = mr.size,
        .memoryTypeIndex = memtype(mr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT)};
    VKCHECK(vkAllocateMemory(C.dev, &mai, NULL, &im.m));
    VKCHECK(vkBindImageMemory(C.dev, im.i, im.m, 0));
    VkImageViewCreateInfo vci = {.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
                                 .image = im.i,
                                 .viewType = VK_IMAGE_VIEW_TYPE_2D,
                                 .format = f,
                                 .subresourceRange = {im.aspect, 0, 1, 0, 1}};
    VKCHECK(vkCreateImageView(C.dev, &vci, NULL, &im.v));
    return im;
}

// ---- shaders --------------------------------------------------------------------------------------
typedef struct ShaderEntry {
    struct ShaderEntry *next;
    char *stage, *src;
    VkShaderModule m;
} ShaderEntry;
static ShaderEntry *g_shaders;

static void dump_numbered(const char *src)
{
    int n = 1;
    printf("%4d  ", n);
    for (const char *p = src; *p; p++) {
        putchar(*p);
        if (*p == '\n' && p[1]) printf("%4d  ", ++n);
    }
    putchar('\n');
}

VkShaderModule shader(const char *stage, const char *src)
{
    for (ShaderEntry *e = g_shaders; e; e = e->next)
        if (!strcmp(e->stage, stage) && !strcmp(e->src, src)) return e->m;

    const char *glslc = getenv("MESASYNTH_GLSLC");
    char in[64], out[64];
    snprintf(in, sizeof(in), "/tmp/mesasynth.%d.glsl", (int)getpid());
    snprintf(out, sizeof(out), "/tmp/mesasynth.%d.spv", (int)getpid());
    FILE *f = fopen(in, "w");
    if (!f) die("open %s", in);
    fputs(src, f);
    fclose(f);
    char *cmd = strfmt("%s --target-env=vulkan1.3 -fshader-stage=%s -o %s %s 2>&1",
                       glslc ? glslc : "glslc", stage, out, in);
    FILE *p = popen(cmd, "r");
    char msg[4096];
    size_t got = p ? fread(msg, 1, sizeof(msg) - 1, p) : 0;
    msg[got] = 0;
    int rc = p ? pclose(p) : -1;
    free(cmd);
    if (rc != 0) {
        dump_numbered(src);
        die("glslc (%s) failed:\n%s", stage, msg);
    }
    f = fopen(out, "rb");
    if (!f) die("open %s", out);
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint32_t *code = malloc(sz);
    if (fread(code, 1, sz, f) != (size_t)sz) die("short read %s", out);
    fclose(f);
    unlink(in);
    unlink(out);

    VkShaderModuleCreateInfo smci = {.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
                                     .codeSize = sz,
                                     .pCode = code};
    ShaderEntry *e = calloc(1, sizeof(*e));
    VKCHECK(vkCreateShaderModule(C.dev, &smci, NULL, &e->m));
    free(code);
    e->stage = strdup(stage);
    e->src = strdup(src);
    e->next = g_shaders;
    g_shaders = e;
    return e->m;
}

// ---- pipelines / descriptors ----------------------------------------------------------------------
VkDescriptorSetLayout dsl_new(int n, const VkDescriptorType *types, VkShaderStageFlags stages)
{
    VkDescriptorSetLayoutBinding b[16];
    for (int i = 0; i < n; i++)
        b[i] = (VkDescriptorSetLayoutBinding){i, types[i], 1, stages, NULL};
    VkDescriptorSetLayoutCreateInfo ci = {.sType =
                                              VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
                                          .bindingCount = n,
                                          .pBindings = b};
    VkDescriptorSetLayout l;
    VKCHECK(vkCreateDescriptorSetLayout(C.dev, &ci, NULL, &l));
    return l;
}

VkPipelineLayout pl_new(VkDescriptorSetLayout dsl, uint32_t pc_size, VkShaderStageFlags pc_stages)
{
    VkPushConstantRange pcr = {pc_stages, 0, pc_size};
    VkPipelineLayoutCreateInfo ci = {.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
                                     .setLayoutCount = dsl ? 1 : 0,
                                     .pSetLayouts = &dsl,
                                     .pushConstantRangeCount = pc_size ? 1 : 0,
                                     .pPushConstantRanges = &pcr};
    VkPipelineLayout l;
    VKCHECK(vkCreatePipelineLayout(C.dev, &ci, NULL, &l));
    return l;
}

VkDescriptorSet ds_new(VkDescriptorSetLayout dsl, int n, const VkDescriptorType *types, Buf **bufs)
{
    VkDescriptorSetAllocateInfo ai = {.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
                                      .descriptorPool = C.dpool,
                                      .descriptorSetCount = 1,
                                      .pSetLayouts = &dsl};
    VkDescriptorSet ds;
    VKCHECK(vkAllocateDescriptorSets(C.dev, &ai, &ds));
    VkDescriptorBufferInfo bi[16];
    VkWriteDescriptorSet w[16];
    for (int i = 0; i < n; i++) {
        bi[i] = (VkDescriptorBufferInfo){bufs[i]->b, 0, VK_WHOLE_SIZE};
        w[i] = (VkWriteDescriptorSet){.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
                                      .dstSet = ds,
                                      .dstBinding = i,
                                      .descriptorCount = 1,
                                      .descriptorType = types[i],
                                      .pBufferInfo = &bi[i]};
    }
    vkUpdateDescriptorSets(C.dev, n, w, 0, NULL);
    return ds;
}

VkPipeline compute_pipe(VkPipelineLayout pl, VkShaderModule m, double *ms)
{
    VkComputePipelineCreateInfo ci = {
        .sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
        .stage = {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
                  .stage = VK_SHADER_STAGE_COMPUTE_BIT,
                  .module = m,
                  .pName = "main"},
        .layout = pl};
    VkPipeline p;
    double t0 = now_ms();
    VKCHECK(vkCreateComputePipelines(C.dev, VK_NULL_HANDLE, 1, &ci, NULL, &p));
    if (ms) *ms = now_ms() - t0;
    return p;
}

// ---- submission -----------------------------------------------------------------------------------
void cb_begin(void)
{
    VKCHECK(vkResetCommandBuffer(C.cb, 0));
    // One-time submit, re-recorded each time: what DXVK and vkd3d do, and the only kind of command
    // buffer the autotuner tracks.
    VkCommandBufferBeginInfo bi = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
                                   .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT};
    VKCHECK(vkBeginCommandBuffer(C.cb, &bi));
}

void cb_submit_wait(void)
{
    VKCHECK(vkEndCommandBuffer(C.cb));
    VkSubmitInfo si = {.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
                       .commandBufferCount = 1,
                       .pCommandBuffers = &C.cb};
    VKCHECK(vkQueueSubmit(C.q, 1, &si, C.fence));
    VkResult r = vkWaitForFences(C.dev, 1, &C.fence, VK_TRUE, 20ull * 1000 * 1000 * 1000);
    if (r != VK_SUCCESS) die("fence wait -> %d (GPU hang or device lost?)", (int)r);
    VKCHECK(vkResetFences(C.dev, 1, &C.fence));
}

void barrier_all(VkCommandBuffer cb)
{
    VkMemoryBarrier mb = {.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
                          .srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT,
                          .dstAccessMask = VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT};
    vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                         0, 1, &mb, 0, NULL, 0, NULL);
}
