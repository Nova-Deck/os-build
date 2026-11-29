// mesasynth -- Turnip's autotune (GMEM or sysmem per render pass) against the per-pass best.
//
// A synthetic frame of six render passes, each built so one of GMEM and sysmem should clearly win:
//   overdraw  1080p colour+depth, 64 blended overlapping quads, depth discarded    -> GMEM
//   post      1080p, colour not loaded, 6 strips sampling `overdraw`                 -> sysmem
//   small     1080p, colour LOADED and stored, 40 tiny 32x32 quads                   -> sysmem
//   msaa      720p 4x colour+depth, 48 blended quads, resolved, MSAA discarded       -> GMEM
//   gbuffer   720p 4x RGBA16F MRT + depth, 24 quads, all four stored                 -> either
//   shadow    2048^2 depth only, 64 quads, stored                                    -> either
// Each pass is timed on the GPU with timestamps. The binary itself does not know which mode the
// driver picked: run.sh runs it under TU_DEBUG=gmem and TU_DEBUG=sysmem to get both sides of each
// pass (the oracle), then with the autotuner deciding, and scores each against the oracle.
// MESASYNTH_DUMP=<dir> writes every pass's final image so run.sh can check that the modes render
// the same thing.
#include "synth.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { P_OVERDRAW, P_POST, P_SMALL, P_MSAA, P_GBUF, P_SHADOW, NPASS };
static const char *PNAME[NPASS] = {"overdraw", "post", "small", "msaa", "gbuffer", "shadow"};

typedef struct {
    float rect[4]; // NDC x0 y0 x1 y1
    float color[4];
    float z;
    float pad[3];
} Push;

static const char *AT_VS =
    "#version 450\n"
    "layout(push_constant) uniform PC { vec4 rect; vec4 color; float z; } pc;\n"
    "layout(location = 0) out vec2 uv;\n"
    "layout(location = 1) out vec4 col;\n"
    "void main() {\n"
    "  const vec2 c[6] = vec2[](vec2(0,0), vec2(1,0), vec2(0,1), vec2(1,0), vec2(1,1), vec2(0,1));\n"
    "  vec2 t = c[gl_VertexIndex];\n"
    "  uv = t;\n  col = pc.color;\n"
    "  gl_Position = vec4(mix(pc.rect.xy, pc.rect.zw, t), pc.z, 1.0);\n"
    "}\n";

static const char *AT_FS_COLOR =
    "#version 450\n"
    "layout(location = 0) in vec2 uv;\nlayout(location = 1) in vec4 col;\n"
    "layout(location = 0) out vec4 o;\n"
    "void main() {\n"
    "  vec4 c = col;\n"
    "  for (int k = 0; k < 4; k++) c = c * 0.98 + 0.01 * sin(c.zxyw * 3.1 + uv.xyxy * float(k + 1));\n"
    "  o = c;\n"
    "}\n";

static const char *AT_FS_POST =
    "#version 450\n"
    "layout(binding = 0) uniform sampler2D tex;\n"
    "layout(location = 0) in vec2 uv;\nlayout(location = 1) in vec4 col;\n"
    "layout(location = 0) out vec4 o;\n"
    "void main() { o = texture(tex, gl_FragCoord.xy / vec2(1920.0, 1080.0)) * 0.9 + col * 0.1; }\n";

static const char *AT_FS_MRT =
    "#version 450\n"
    "layout(location = 0) in vec2 uv;\nlayout(location = 1) in vec4 col;\n"
    "layout(location = 0) out vec4 o0;\nlayout(location = 1) out vec4 o1;\n"
    "layout(location = 2) out vec4 o2;\nlayout(location = 3) out vec4 o3;\n"
    "void main() { o0 = col; o1 = vec4(uv, 0.5, 1.0); o2 = col.zxyw * 0.5; o3 = vec4(gl_FragCoord.z); }\n";

typedef struct {
    VkRenderPass rp;
    VkFramebuffer fb;
    VkPipeline pipe;
    uint32_t w, h;
    int ncolor;
    bool depth;
    Push *draws;
    int ndraws;
} Pass;

typedef struct {
    Img colA, dep, colB, msC, msD, res, gb[4], gbD, sh;
    VkSampler samp;
    VkDescriptorSetLayout dsl;
    VkPipelineLayout pl;
    VkDescriptorSet ds;
    Pass p[NPASS];
    VkQueryPool qp;
} AtEnv;

// ---- render passes ----------------------------------------------------------------------------------
typedef struct {
    VkFormat f;
    VkSampleCountFlagBits s;
    VkAttachmentLoadOp load;
    VkAttachmentStoreOp store;
    VkImageLayout initial, final;
} AttSpec;

static VkRenderPass make_rp(int ncol, const AttSpec *col, const AttSpec *depth, const AttSpec *resolve)
{
    VkAttachmentDescription ad[8];
    VkAttachmentReference cref[4], dref, rref;
    int n = 0;
    for (int i = 0; i < ncol; i++) {
        ad[n] = (VkAttachmentDescription){0, col[i].f, col[i].s, col[i].load, col[i].store,
                                          VK_ATTACHMENT_LOAD_OP_DONT_CARE,
                                          VK_ATTACHMENT_STORE_OP_DONT_CARE, col[i].initial, col[i].final};
        cref[i] = (VkAttachmentReference){n++, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
    }
    if (depth) {
        ad[n] = (VkAttachmentDescription){0, depth->f, depth->s, depth->load, depth->store,
                                          VK_ATTACHMENT_LOAD_OP_DONT_CARE,
                                          VK_ATTACHMENT_STORE_OP_DONT_CARE, depth->initial, depth->final};
        dref = (VkAttachmentReference){n++, VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL};
    }
    if (resolve) {
        ad[n] = (VkAttachmentDescription){0, resolve->f, resolve->s, resolve->load, resolve->store,
                                          VK_ATTACHMENT_LOAD_OP_DONT_CARE,
                                          VK_ATTACHMENT_STORE_OP_DONT_CARE, resolve->initial,
                                          resolve->final};
        rref = (VkAttachmentReference){n++, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
    }
    VkSubpassDescription sd = {.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS,
                               .colorAttachmentCount = ncol,
                               .pColorAttachments = cref,
                               .pResolveAttachments = resolve ? &rref : NULL,
                               .pDepthStencilAttachment = depth ? &dref : NULL};
    VkRenderPassCreateInfo ci = {.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
                                 .attachmentCount = n, .pAttachments = ad,
                                 .subpassCount = 1, .pSubpasses = &sd};
    VkRenderPass rp;
    VKCHECK(vkCreateRenderPass(C.dev, &ci, NULL, &rp));
    return rp;
}

static VkFramebuffer make_fb(VkRenderPass rp, int n, const Img *const *imgs, uint32_t w, uint32_t h)
{
    VkImageView v[8];
    for (int i = 0; i < n; i++) v[i] = imgs[i]->v;
    VkFramebufferCreateInfo ci = {.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
                                  .renderPass = rp, .attachmentCount = n, .pAttachments = v,
                                  .width = w, .height = h, .layers = 1};
    VkFramebuffer fb;
    VKCHECK(vkCreateFramebuffer(C.dev, &ci, NULL, &fb));
    return fb;
}

static VkPipeline make_pipe(AtEnv *e, Pass *p, const char *fs, VkSampleCountFlagBits s, bool blend)
{
    VkPipelineShaderStageCreateInfo st[2] = {
        {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
         .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = shader("vert", AT_VS), .pName = "main"},
        {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
         .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = fs ? shader("frag", fs) : VK_NULL_HANDLE,
         .pName = "main"},
    };
    VkPipelineVertexInputStateCreateInfo vi = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO};
    VkPipelineInputAssemblyStateCreateInfo ia = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
        .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST};
    VkPipelineViewportStateCreateInfo vs = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
        .viewportCount = 1, .scissorCount = 1};
    VkPipelineRasterizationStateCreateInfo rs = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .lineWidth = 1.0f};
    VkPipelineMultisampleStateCreateInfo ms = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
        .rasterizationSamples = s};
    VkPipelineDepthStencilStateCreateInfo ds = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO,
        .depthTestEnable = p->depth, .depthWriteEnable = p->depth,
        .depthCompareOp = VK_COMPARE_OP_LESS_OR_EQUAL};
    VkPipelineColorBlendAttachmentState cba[4];
    for (int i = 0; i < 4; i++)
        cba[i] = (VkPipelineColorBlendAttachmentState){
            .blendEnable = blend,
            .srcColorBlendFactor = VK_BLEND_FACTOR_SRC_ALPHA,
            .dstColorBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
            .colorBlendOp = VK_BLEND_OP_ADD,
            .srcAlphaBlendFactor = VK_BLEND_FACTOR_ONE,
            .dstAlphaBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
            .alphaBlendOp = VK_BLEND_OP_ADD,
            .colorWriteMask = 0xF};
    VkPipelineColorBlendStateCreateInfo cb = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
        .attachmentCount = p->ncolor, .pAttachments = cba};
    VkDynamicState dyn[] = {VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR};
    VkPipelineDynamicStateCreateInfo dsi = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
        .dynamicStateCount = 2, .pDynamicStates = dyn};
    VkGraphicsPipelineCreateInfo ci = {.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
                                       .stageCount = fs ? 2 : 1, .pStages = st,
                                       .pVertexInputState = &vi, .pInputAssemblyState = &ia,
                                       .pViewportState = &vs, .pRasterizationState = &rs,
                                       .pMultisampleState = &ms, .pDepthStencilState = &ds,
                                       .pColorBlendState = &cb, .pDynamicState = &dsi,
                                       .layout = e->pl, .renderPass = p->rp};
    VkPipeline pipe;
    VKCHECK(vkCreateGraphicsPipelines(C.dev, VK_NULL_HANDLE, 1, &ci, NULL, &pipe));
    return pipe;
}

// ---- draw lists: fixed seed, identical every frame --------------------------------------------------
static uint32_t g_rng;
static float frand(void)
{
    g_rng = g_rng * 1664525u + 1013904223u;
    return (g_rng >> 8) / 16777216.0f;
}

static Push *draws_random(int n, float minsz, float maxsz, float alpha)
{
    Push *d = calloc(n, sizeof(*d));
    for (int i = 0; i < n; i++) {
        float w = minsz + (maxsz - minsz) * frand(), h = minsz + (maxsz - minsz) * frand();
        float x = -1.0f + (2.0f - 2.0f * w) * frand(), y = -1.0f + (2.0f - 2.0f * h) * frand();
        d[i] = (Push){{x, y, x + 2 * w, y + 2 * h}, {frand(), frand(), frand(), alpha}, frand(), {0}};
    }
    return d;
}

static Push *draws_strips(int n)
{
    Push *d = calloc(n, sizeof(*d));
    for (int i = 0; i < n; i++)
        d[i] = (Push){{-1.0f, -1.0f + 2.0f * i / n, 1.0f, -1.0f + 2.0f * (i + 1) / n},
                      {0.2f, 0.3f, 0.4f, 1.0f}, 0.5f, {0}};
    return d;
}

static Push *draws_small(int n, uint32_t w, uint32_t h)
{
    Push *d = calloc(n, sizeof(*d));
    float sx = 64.0f / w, sy = 64.0f / h; // 32 px in NDC
    for (int i = 0; i < n; i++) {
        float x = -1.0f + (2.0f - sx) * frand(), y = -1.0f + (2.0f - sy) * frand();
        d[i] = (Push){{x, y, x + sx, y + sy}, {frand(), frand(), frand(), 1.0f}, 0.5f, {0}};
    }
    return d;
}

// ---- setup ------------------------------------------------------------------------------------------
#define CA VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT
#define DA VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT
#define TS VK_IMAGE_USAGE_TRANSFER_SRC_BIT
#define S1 VK_SAMPLE_COUNT_1_BIT
#define S4 VK_SAMPLE_COUNT_4_BIT
#define UND VK_IMAGE_LAYOUT_UNDEFINED
#define COL VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL
#define DEP VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL
#define SRO VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
#define CLR VK_ATTACHMENT_LOAD_OP_CLEAR
#define LD VK_ATTACHMENT_LOAD_OP_LOAD
#define DCL VK_ATTACHMENT_LOAD_OP_DONT_CARE
#define ST VK_ATTACHMENT_STORE_OP_STORE
#define DCS VK_ATTACHMENT_STORE_OP_DONT_CARE

static void at_env(AtEnv *e)
{
    const VkFormat R8 = VK_FORMAT_R8G8B8A8_UNORM, F16 = VK_FORMAT_R16G16B16A16_SFLOAT,
                   D = VK_FORMAT_D32_SFLOAT;
    e->colA = img_new(1920, 1080, R8, S1, CA | TS | VK_IMAGE_USAGE_SAMPLED_BIT);
    e->dep = img_new(1920, 1080, D, S1, DA);
    e->colB = img_new(1920, 1080, R8, S1, CA | TS);
    e->msC = img_new(1280, 720, R8, S4, CA);
    e->msD = img_new(1280, 720, D, S4, DA);
    e->res = img_new(1280, 720, R8, S1, CA | TS);
    for (int i = 0; i < 4; i++) e->gb[i] = img_new(1280, 720, F16, S1, CA | TS);
    e->gbD = img_new(1280, 720, D, S1, DA);
    e->sh = img_new(2048, 2048, D, S1, DA | TS);

    VkSamplerCreateInfo sci = {.sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
                               .magFilter = VK_FILTER_NEAREST, .minFilter = VK_FILTER_NEAREST};
    VKCHECK(vkCreateSampler(C.dev, &sci, NULL, &e->samp));
    VkDescriptorType t = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
    e->dsl = dsl_new(1, &t, VK_SHADER_STAGE_FRAGMENT_BIT);
    e->pl = pl_new(e->dsl, sizeof(Push), VK_SHADER_STAGE_VERTEX_BIT);
    VkDescriptorSetAllocateInfo ai = {.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
                                      .descriptorPool = C.dpool, .descriptorSetCount = 1,
                                      .pSetLayouts = &e->dsl};
    VKCHECK(vkAllocateDescriptorSets(C.dev, &ai, &e->ds));
    VkDescriptorImageInfo ii = {e->samp, e->colA.v, SRO};
    VkWriteDescriptorSet w = {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = e->ds,
                              .descriptorCount = 1, .descriptorType = t, .pImageInfo = &ii};
    vkUpdateDescriptorSets(C.dev, 1, &w, 0, NULL);

    g_rng = 12345;
    Pass *p;

    p = &e->p[P_OVERDRAW];
    *p = (Pass){.w = 1920, .h = 1080, .ncolor = 1, .depth = true};
    p->rp = make_rp(1, &(AttSpec){R8, S1, CLR, ST, UND, SRO}, &(AttSpec){D, S1, CLR, DCS, UND, DEP}, NULL);
    p->fb = make_fb(p->rp, 2, (const Img *[]){&e->colA, &e->dep}, 1920, 1080);
    p->pipe = make_pipe(e, p, AT_FS_COLOR, S1, true);
    p->draws = draws_random(p->ndraws = 64, 0.3f, 1.0f, 0.5f);

    p = &e->p[P_POST];
    *p = (Pass){.w = 1920, .h = 1080, .ncolor = 1};
    p->rp = make_rp(1, &(AttSpec){R8, S1, DCL, ST, UND, COL}, NULL, NULL);
    p->fb = make_fb(p->rp, 1, (const Img *[]){&e->colB}, 1920, 1080);
    p->pipe = make_pipe(e, p, AT_FS_POST, S1, false);
    p->draws = draws_strips(p->ndraws = 6);

    p = &e->p[P_SMALL];
    *p = (Pass){.w = 1920, .h = 1080, .ncolor = 1};
    p->rp = make_rp(1, &(AttSpec){R8, S1, LD, ST, COL, COL}, NULL, NULL);
    p->fb = make_fb(p->rp, 1, (const Img *[]){&e->colB}, 1920, 1080);
    p->pipe = make_pipe(e, p, AT_FS_COLOR, S1, false);
    p->draws = draws_small(p->ndraws = 40, 1920, 1080);

    p = &e->p[P_MSAA];
    *p = (Pass){.w = 1280, .h = 720, .ncolor = 1, .depth = true};
    p->rp = make_rp(1, &(AttSpec){R8, S4, CLR, DCS, UND, COL}, &(AttSpec){D, S4, CLR, DCS, UND, DEP},
                    &(AttSpec){R8, S1, DCL, ST, UND, COL});
    p->fb = make_fb(p->rp, 3, (const Img *[]){&e->msC, &e->msD, &e->res}, 1280, 720);
    p->pipe = make_pipe(e, p, AT_FS_COLOR, S4, true);
    p->draws = draws_random(p->ndraws = 48, 0.2f, 0.6f, 0.6f);

    p = &e->p[P_GBUF];
    *p = (Pass){.w = 1280, .h = 720, .ncolor = 4, .depth = true};
    AttSpec g[4];
    for (int i = 0; i < 4; i++) g[i] = (AttSpec){F16, S1, CLR, ST, UND, COL};
    p->rp = make_rp(4, g, &(AttSpec){D, S1, CLR, DCS, UND, DEP}, NULL);
    p->fb = make_fb(p->rp, 5, (const Img *[]){&e->gb[0], &e->gb[1], &e->gb[2], &e->gb[3], &e->gbD},
                    1280, 720);
    p->pipe = make_pipe(e, p, AT_FS_MRT, S1, false);
    p->draws = draws_random(p->ndraws = 24, 0.3f, 0.8f, 1.0f);

    p = &e->p[P_SHADOW];
    *p = (Pass){.w = 2048, .h = 2048, .ncolor = 0, .depth = true};
    p->rp = make_rp(0, NULL, &(AttSpec){D, S1, CLR, ST, UND, DEP}, NULL);
    p->fb = make_fb(p->rp, 1, (const Img *[]){&e->sh}, 2048, 2048);
    p->pipe = make_pipe(e, p, NULL, S1, false);
    p->draws = draws_random(p->ndraws = 64, 0.1f, 0.5f, 1.0f);

    VkQueryPoolCreateInfo qci = {.sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
                                 .queryType = VK_QUERY_TYPE_TIMESTAMP, .queryCount = 2 * NPASS};
    VKCHECK(vkCreateQueryPool(C.dev, &qci, NULL, &e->qp));
}

// ---- one frame ----------------------------------------------------------------------------------------
static void record_pass(AtEnv *e, int i)
{
    Pass *p = &e->p[i];
    VkClearValue cv[6];
    for (int k = 0; k < 6; k++) cv[k] = (VkClearValue){.color = {.float32 = {0.1f, 0.1f, 0.1f, 1.0f}}};
    cv[p->ncolor] = (VkClearValue){.depthStencil = {1.0f, 0}};
    VkRenderPassBeginInfo rbi = {.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
                                 .renderPass = p->rp, .framebuffer = p->fb,
                                 .renderArea = {{0, 0}, {p->w, p->h}},
                                 .clearValueCount = p->ncolor + 1, .pClearValues = cv};
    vkCmdWriteTimestamp(C.cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, e->qp, 2 * i);
    vkCmdBeginRenderPass(C.cb, &rbi, VK_SUBPASS_CONTENTS_INLINE);
    vkCmdBindPipeline(C.cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p->pipe);
    if (i == P_POST)
        vkCmdBindDescriptorSets(C.cb, VK_PIPELINE_BIND_POINT_GRAPHICS, e->pl, 0, 1, &e->ds, 0, NULL);
    VkViewport vp = {0, 0, (float)p->w, (float)p->h, 0, 1};
    VkRect2D sc = {{0, 0}, {p->w, p->h}};
    vkCmdSetViewport(C.cb, 0, 1, &vp);
    vkCmdSetScissor(C.cb, 0, 1, &sc);
    for (int d = 0; d < p->ndraws; d++) {
        vkCmdPushConstants(C.cb, e->pl, VK_SHADER_STAGE_VERTEX_BIT, 0, sizeof(Push), &p->draws[d]);
        vkCmdDraw(C.cb, 6, 1, 0, 0);
    }
    vkCmdEndRenderPass(C.cb);
    barrier_all(C.cb);
    vkCmdWriteTimestamp(C.cb, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, e->qp, 2 * i + 1);
}

static int cmp_double(const void *a, const void *b)
{
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}

static void dump_images(AtEnv *e, const char *dir)
{
    struct { const char *name; Img *im; VkImageLayout layout; uint32_t bpp; } d[] = {
        {"overdraw", &e->colA, SRO, 4}, {"small", &e->colB, COL, 4}, {"msaa", &e->res, COL, 4},
        {"gbuffer0", &e->gb[0], COL, 8}, {"gbuffer3", &e->gb[3], COL, 8}, {"shadow", &e->sh, DEP, 4},
    };
    for (size_t k = 0; k < sizeof(d) / sizeof(d[0]); k++) {
        Img *im = d[k].im;
        Buf b = buf_new((VkDeviceSize)im->w * im->h * d[k].bpp);
        cb_begin();
        VkImageMemoryBarrier imb = {.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
                                    .srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT,
                                    .dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT,
                                    .oldLayout = d[k].layout,
                                    .newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                                    .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
                                    .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
                                    .image = im->i,
                                    .subresourceRange = {im->aspect, 0, 1, 0, 1}};
        vkCmdPipelineBarrier(C.cb, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT,
                             0, 0, NULL, 0, NULL, 1, &imb);
        VkBufferImageCopy bic = {.imageSubresource = {im->aspect, 0, 0, 1},
                                 .imageExtent = {im->w, im->h, 1}};
        vkCmdCopyImageToBuffer(C.cb, im->i, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, b.b, 1, &bic);
        barrier_all(C.cb);
        cb_submit_wait();
        char *path = strfmt("%s/%s.bin", dir, d[k].name);
        FILE *f = fopen(path, "wb");
        if (!f || fwrite(b.p, 1, b.n, f) != b.n) die("write %s", path);
        fclose(f);
        free(path);
        buf_free(&b);
    }
}

void test_autotune(int frames)
{
    AtEnv e;
    at_env(&e);
    double *t = calloc((size_t)frames * NPASS, sizeof(double)), *frame = calloc(frames, sizeof(double));
    double period = C.props.limits.timestampPeriod;
    double wall0 = now_ms();
    for (int f = 0; f < frames; f++) {
        cb_begin();
        vkCmdResetQueryPool(C.cb, e.qp, 0, 2 * NPASS);
        for (int i = 0; i < NPASS; i++) record_pass(&e, i);
        double c0 = now_ms();
        cb_submit_wait();
        frame[f] = now_ms() - c0;
        uint64_t ts[2 * NPASS];
        VKCHECK(vkGetQueryPoolResults(C.dev, e.qp, 0, 2 * NPASS, sizeof(ts), ts, 8,
                                      VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WAIT_BIT));
        for (int i = 0; i < NPASS; i++)
            t[f * NPASS + i] = (double)(ts[2 * i + 1] - ts[2 * i]) * period / 1000.0;
    }
    info("autotune: %d frames in %.0f ms", frames, now_ms() - wall0);

    // Median over the second half: the autotuner needs history before it settles.
    int from = frames / 2, n = frames - from;
    double *col = calloc(n, sizeof(double)), total = 0;
    for (int i = 0; i < NPASS; i++) {
        for (int f = 0; f < n; f++) col[f] = t[(from + f) * NPASS + i];
        qsort(col, n, sizeof(double), cmp_double);
        char *name = strfmt("autotune-%s", PNAME[i]);
        metric(name, col[n / 2], "us");
        free(name);
        total += col[n / 2];
    }
    metric("autotune-total", total, "us");
    for (int f = 0; f < n; f++) col[f] = frame[from + f];
    qsort(col, n, sizeof(double), cmp_double);
    metric("autotune-frame-wall", col[n / 2], "ms");
    pass("autotune", "%d frames rendered without a device loss", frames);

    const char *dir = getenv("MESASYNTH_DUMP");
    if (dir && *dir) dump_images(&e, dir);
    free(col);
    free(t);
    free(frame);
}
