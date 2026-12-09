// mesasynth -- synthetic checks for the Turnip / freedreno patches in packages/mesa/patches.
// Shared declarations: the dlopen()ed Vulkan entry points, a tiny object helper layer, and the
// PASS / FAIL / METRIC reporting every test prints through. See README.md for what each test aims at.
#pragma once

#define VK_NO_PROTOTYPES
#include <vulkan/vulkan_core.h>

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// ---- entry points --------------------------------------------------------------------------------
#define VK_INST_FUNCS(X)                                                                           \
    X(vkDestroyInstance) X(vkEnumeratePhysicalDevices) X(vkGetPhysicalDeviceProperties)            \
    X(vkGetPhysicalDeviceProperties2) X(vkGetPhysicalDeviceFeatures2)                              \
    X(vkGetPhysicalDeviceMemoryProperties) X(vkGetPhysicalDeviceQueueFamilyProperties)             \
    X(vkCreateDevice) X(vkEnumerateDeviceExtensionProperties) X(vkGetDeviceProcAddr)

#define VK_DEV_FUNCS(X)                                                                            \
    X(vkDestroyDevice) X(vkGetDeviceQueue) X(vkDeviceWaitIdle) X(vkQueueSubmit)                    \
    X(vkCreateBuffer) X(vkDestroyBuffer) X(vkGetBufferMemoryRequirements) X(vkBindBufferMemory)    \
    X(vkCreateImage) X(vkDestroyImage) X(vkGetImageMemoryRequirements) X(vkBindImageMemory)        \
    X(vkCreateImageView) X(vkDestroyImageView) X(vkCreateSampler)                                  \
    X(vkAllocateMemory) X(vkFreeMemory) X(vkMapMemory)                                             \
    X(vkCreateShaderModule) X(vkDestroyShaderModule)                                               \
    X(vkCreateDescriptorSetLayout) X(vkDestroyDescriptorSetLayout)                                 \
    X(vkCreatePipelineLayout) X(vkDestroyPipelineLayout)                                           \
    X(vkCreateComputePipelines) X(vkCreateGraphicsPipelines) X(vkDestroyPipeline)                  \
    X(vkCreateDescriptorPool) X(vkAllocateDescriptorSets) X(vkFreeDescriptorSets)                  \
    X(vkUpdateDescriptorSets)                                                                      \
    X(vkCreateCommandPool) X(vkAllocateCommandBuffers) X(vkResetCommandBuffer)                     \
    X(vkBeginCommandBuffer) X(vkEndCommandBuffer)                                                  \
    X(vkCreateFence) X(vkWaitForFences) X(vkResetFences)                                           \
    X(vkCreateRenderPass) X(vkDestroyRenderPass) X(vkCreateFramebuffer) X(vkDestroyFramebuffer)    \
    X(vkCreateQueryPool) X(vkGetQueryPoolResults)                                                  \
    X(vkCmdBindPipeline) X(vkCmdBindDescriptorSets) X(vkCmdPushConstants) X(vkCmdDispatch)         \
    X(vkCmdDraw) X(vkCmdPipelineBarrier) X(vkCmdCopyImageToBuffer) X(vkCmdBeginRenderPass)         \
    X(vkCmdEndRenderPass) X(vkCmdWriteTimestamp) X(vkCmdResetQueryPool) X(vkCmdSetViewport)        \
    X(vkCmdSetScissor) X(vkCmdBindVertexBuffers)                                                   \
    X(vkCmdSetDepthTestEnable) X(vkCmdSetDepthWriteEnable) X(vkCmdSetDepthCompareOp)               \
    X(vkCmdClearDepthStencilImage) X(vkCmdCopyBuffer) X(vkCmdFillBuffer) X(vkCmdCopyImage)         \
    X(vkFlushMappedMemoryRanges) X(vkInvalidateMappedMemoryRanges)                                \
    X(vkDestroyFence) X(vkDestroyQueryPool)

#define DECL_FN(n) extern PFN_##n n;
VK_INST_FUNCS(DECL_FN)
VK_DEV_FUNCS(DECL_FN)
extern PFN_vkCmdSetPatchControlPointsEXT vkCmdSetPatchControlPointsEXT;

// Optional entry points, NULL unless the test that needs them asked for them (Ctx.want_*).
#define VK_WSI_INST_FUNCS(X)                                                                       \
    X(vkCreateHeadlessSurfaceEXT) X(vkDestroySurfaceKHR)                                           \
    X(vkGetPhysicalDeviceSurfaceCapabilitiesKHR) X(vkGetPhysicalDeviceSurfaceFormatsKHR)
#define VK_WSI_DEV_FUNCS(X)                                                                        \
    X(vkCreateSwapchainKHR) X(vkDestroySwapchainKHR) X(vkGetSwapchainImagesKHR)                    \
    X(vkAcquireNextImageKHR)
#define VK_EXEC_DEV_FUNCS(X)                                                                       \
    X(vkGetPipelineExecutablePropertiesKHR) X(vkGetPipelineExecutableStatisticsKHR)                \
    X(vkGetPipelineExecutableInternalRepresentationsKHR)
VK_WSI_INST_FUNCS(DECL_FN)
VK_WSI_DEV_FUNCS(DECL_FN)
VK_EXEC_DEV_FUNCS(DECL_FN)
#undef DECL_FN

// ---- the one device every test shares ------------------------------------------------------------
typedef struct {
    VkInstance inst;
    VkPhysicalDevice pd;
    VkDevice dev;
    VkQueue q;
    uint32_t qf;
    VkPhysicalDeviceProperties props;
    VkPhysicalDeviceDriverProperties driver;
    VkPhysicalDeviceMemoryProperties mem;
    VkPhysicalDeviceFeatures2 f2;
    VkPhysicalDeviceVulkan11Features f11;
    VkPhysicalDeviceVulkan12Features f12;
    VkPhysicalDeviceVulkan13Features f13;
    VkPhysicalDeviceExtendedDynamicState2FeaturesEXT eds2;
    bool has_eds2;
    VkCommandPool pool;
    VkCommandBuffer cb;
    VkFence fence;
    VkDescriptorPool dpool;
    // Set before vk_init by the tests that need them; has_* says whether the device gave them.
    bool want_wsi, has_wsi;               // VK_EXT_headless_surface + VK_KHR_swapchain (deadline)
    bool want_exec_props, has_exec_props; // VK_KHR_pipeline_executable_properties (dot)
} Ctx;
extern Ctx C;

void vk_init(void);

#define VKCHECK(expr)                                                                              \
    do {                                                                                           \
        VkResult r_ = (expr);                                                                      \
        if (r_ != VK_SUCCESS) die("%s:%d: %s -> %d", __FILE__, __LINE__, #expr, (int)r_);        \
    } while (0)

// ---- objects --------------------------------------------------------------------------------------
typedef struct {
    VkBuffer b;
    VkDeviceMemory m;
    void *p;
    VkDeviceSize n;
} Buf;

typedef struct {
    VkImage i;
    VkDeviceMemory m;
    VkImageView v;
    VkFormat f;
    uint32_t w, h;
    VkSampleCountFlagBits s;
    VkImageAspectFlags aspect;
} Img;

Buf buf_new(VkDeviceSize n);
void buf_free(Buf *b);
Img img_new(uint32_t w, uint32_t h, VkFormat f, VkSampleCountFlagBits s, VkImageUsageFlags u);

// GLSL -> SPIR-V through the device's glslc ($MESASYNTH_GLSLC overrides). stage is a glslc
// -fshader-stage name (vert, tesc, tese, frag, comp). Identical sources are compiled once.
VkShaderModule shader(const char *stage, const char *src);

VkDescriptorSetLayout dsl_new(int n, const VkDescriptorType *types, VkShaderStageFlags stages);
VkPipelineLayout pl_new(VkDescriptorSetLayout dsl, uint32_t pc_size, VkShaderStageFlags pc_stages);
// Binds whole buffers, binding i <- bufs[i].
VkDescriptorSet ds_new(VkDescriptorSetLayout dsl, int n, const VkDescriptorType *types, Buf **bufs);
VkPipeline compute_pipe(VkPipelineLayout pl, VkShaderModule m, double *ms);

// Single-subpass render passes and framebuffers (t_autotune.c).
typedef struct {
    VkFormat f;
    VkSampleCountFlagBits s;
    VkAttachmentLoadOp load;
    VkAttachmentStoreOp store;
    VkImageLayout initial, final;
} AttSpec;
VkRenderPass make_rp(int ncol, const AttSpec *col, const AttSpec *depth, const AttSpec *resolve);
VkFramebuffer make_fb(VkRenderPass rp, int n, const Img *const *imgs, uint32_t w, uint32_t h);

void cb_begin(void);
void cb_submit_wait(void);
void barrier_all(VkCommandBuffer cb);

// ---- reporting ------------------------------------------------------------------------------------
void die(const char *fmt, ...) __attribute__((noreturn, format(printf, 1, 2)));
void pass(const char *name, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
void fail(const char *name, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
void skip(const char *name, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
void info(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
void metric(const char *name, double v, const char *unit);
double now_ms(void);
char *strfmt(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
int failures(void);

// Growable string for generated shader source.
typedef struct {
    char *s;
    size_t len, cap;
} Str;
void str_add(Str *s, const char *fmt, ...) __attribute__((format(printf, 2, 3)));

// ---- tests ----------------------------------------------------------------------------------------
void test_features(void);
void test_int8(void);
void test_tess(void);
void test_preamble(void);
void test_compile(void);
void test_autotune(int frames);
void test_gl_ubwc(void);
void test_gl_tess(void);
void test_coherent(void);
void test_lrz(int iterations);
void test_dot(void);
void test_dot_perf(void);
void test_deadline(void);
