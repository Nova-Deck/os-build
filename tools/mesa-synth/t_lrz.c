// mesasynth -- LRZ state carried from one render pass into the next (0017).
//
// At the end of a GMEM pass whose depth was fast-cleared or direction-tracked, Turnip leaves
// GRAS_LRZ_CNTL enabled (fc_enable, disable_on_wrong_dir) after the LRZ flush, and the next pass
// only rewrites it if that pass has an LRZ image of its own: tu_lrz_tiling_begin() returns early
// for a pass with no depth attachment. On A830 a later pass can then hang the GPU ("gpu lockup",
// avoided by TU_DEBUG=nolrz); 0017 writes an all-default LRZ_CNTL after the flush on A8xx.
//
// The test runs seeded sequences of what follows such a pass in a D3D12 frame: depth passes that
// clear (LRZ fast clear) or LOAD (reuse of the previous LRZ state), with the compare direction,
// depth writes and the depth test switched mid-pass, on D32 and D16; colour-only passes with and
// without draws; compute; depth-image clears and copies; image copies; partial render areas. A CPU
// model tracks every attachment exactly (pixel-aligned quads, z = odd/64 so nothing ties with a
// clear value), and each iteration's colour targets, D32 depth and compute output are compared
// with it. A hang shows as a fence timeout (fatal) and in dmesg (run.sh counts it).
// $MESASYNTH_SEED picks the sequence (default 1).
#include "synth.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define W 512
#define H 512
#define NPIX (W * H)
#define SSBO_WORDS 65536
#define MAX_FAIL_LINES 8

enum { D32, D16, ND };
static const VkFormat DFMT[ND] = {VK_FORMAT_D32_SFLOAT, VK_FORMAT_D16_UNORM};

enum { K_DEPTH_CLEAR, K_DEPTH_LOAD, K_COLOR_DRAW, K_COLOR_EMPTY, K_COMPUTE, K_CLEAR_DEPTH_IMG,
       K_COPY_DEPTH, K_COPY_COLOR, NK };
static const char KCH[NK] = {'C', 'L', 'c', 'e', 'x', 'z', 'd', 'k'};
// Weights out of 100, in K_* order.
static const int KW[NK] = {24, 22, 16, 10, 8, 8, 6, 6};

typedef struct {
    float rect[4]; // NDC x0 y0 x1 y1
    float color[4];
    float z;
    float pad[3];
} Push;

typedef struct {
    Img col0, col1, dep[ND];
    VkRenderPass rp_clear[ND], rp_load[ND], rp_color;
    VkFramebuffer fb_clear[ND], fb_load[ND], fb_color;
    VkPipelineLayout pl;
    VkPipeline pipe_depth[ND], pipe_color;
    VkDescriptorSetLayout cdsl;
    VkPipelineLayout cpl;
    VkPipeline cpipe;
    VkDescriptorSet cds;
    Buf ssbo, rb_col0, rb_col1, rb_dep, rb_mid;
    // the model
    uint32_t *m_col0, *m_col1;
    float *m_dep[ND];
    float *mid_expect; // D32 contents at the last mid-sequence depth copy, or NULL
    uint32_t ssbo_salt;
    bool ssbo_written;
} Lrz;

// ---- deterministic randomness ------------------------------------------------------------------------
static uint64_t g_seed;
static uint32_t rnd(void)
{
    g_seed = g_seed * 6364136223846793005ull + 1442695040888963407ull;
    return (uint32_t)(g_seed >> 33);
}
static uint32_t rndn(uint32_t n) { return rnd() % n; }

static float unorm8(uint32_t c, int ch) { return (float)((c >> (8 * ch)) & 0xff) / 255.0f; }

// ---- shaders and pipelines -----------------------------------------------------------------------------
static const char *LZ_VS =
    "#version 450\n"
    "layout(push_constant) uniform PC { vec4 rect; vec4 color; float z; } pc;\n"
    "layout(location = 0) flat out vec4 col;\n"
    "void main() {\n"
    "  const vec2 c[6] = vec2[](vec2(0,0), vec2(1,0), vec2(0,1), vec2(1,0), vec2(1,1), vec2(0,1));\n"
    "  col = pc.color;\n"
    "  gl_Position = vec4(mix(pc.rect.xy, pc.rect.zw, c[gl_VertexIndex]), pc.z, 1.0);\n"
    "}\n";
static const char *LZ_FS =
    "#version 450\n"
    "layout(location = 0) flat in vec4 col;\nlayout(location = 0) out vec4 o;\n"
    "void main() { o = col; }\n";
static const char *LZ_CS =
    "#version 450\n"
    "layout(local_size_x = 64) in;\n"
    "layout(std430, binding = 0) buffer B { uint v[]; } b;\n"
    "layout(push_constant) uniform PC { uint salt; } pc;\n"
    "void main() { uint i = gl_GlobalInvocationID.x; b.v[i] = i * 3u + pc.salt; }\n";

static VkPipeline make_pipe(VkPipelineLayout pl, VkRenderPass rp, bool depth)
{
    VkPipelineShaderStageCreateInfo st[2] = {
        {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
         .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = shader("vert", LZ_VS), .pName = "main"},
        {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
         .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = shader("frag", LZ_FS), .pName = "main"},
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
        .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT};
    VkPipelineDepthStencilStateCreateInfo ds = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO,
        .depthTestEnable = depth, .depthWriteEnable = depth, .depthCompareOp = VK_COMPARE_OP_LESS};
    VkPipelineColorBlendAttachmentState cba = {.colorWriteMask = 0xF};
    VkPipelineColorBlendStateCreateInfo cb = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
        .attachmentCount = 1, .pAttachments = &cba};
    VkDynamicState dyn[] = {VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR,
                            VK_DYNAMIC_STATE_DEPTH_TEST_ENABLE, VK_DYNAMIC_STATE_DEPTH_WRITE_ENABLE,
                            VK_DYNAMIC_STATE_DEPTH_COMPARE_OP};
    VkPipelineDynamicStateCreateInfo dsi = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
        .dynamicStateCount = depth ? 5 : 2, .pDynamicStates = dyn};
    VkGraphicsPipelineCreateInfo ci = {.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
                                       .stageCount = 2, .pStages = st,
                                       .pVertexInputState = &vi, .pInputAssemblyState = &ia,
                                       .pViewportState = &vs, .pRasterizationState = &rs,
                                       .pMultisampleState = &ms, .pDepthStencilState = &ds,
                                       .pColorBlendState = &cb, .pDynamicState = &dsi,
                                       .layout = pl, .renderPass = rp};
    VkPipeline p;
    VKCHECK(vkCreateGraphicsPipelines(C.dev, VK_NULL_HANDLE, 1, &ci, NULL, &p));
    return p;
}

// ---- setup ---------------------------------------------------------------------------------------------
#define COL VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL
#define DEP VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL
#define R8 VK_FORMAT_R8G8B8A8_UNORM
#define S1 VK_SAMPLE_COUNT_1_BIT

static void lz_setup(Lrz *z)
{
    const VkImageUsageFlags XFER = VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT;
    z->col0 = img_new(W, H, R8, S1, VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | XFER);
    z->col1 = img_new(W, H, R8, S1, VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | XFER);
    z->pl = pl_new(VK_NULL_HANDLE, sizeof(Push), VK_SHADER_STAGE_VERTEX_BIT);
    for (int d = 0; d < ND; d++) {
        z->dep[d] = img_new(W, H, DFMT[d], S1, VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | XFER);
        AttSpec cc = {R8, S1, VK_ATTACHMENT_LOAD_OP_CLEAR, VK_ATTACHMENT_STORE_OP_STORE, COL, COL};
        AttSpec dc = {DFMT[d], S1, VK_ATTACHMENT_LOAD_OP_CLEAR, VK_ATTACHMENT_STORE_OP_STORE, DEP, DEP};
        AttSpec cl = cc, dl = dc;
        cl.load = dl.load = VK_ATTACHMENT_LOAD_OP_LOAD;
        z->rp_clear[d] = make_rp(1, &cc, &dc, NULL);
        z->rp_load[d] = make_rp(1, &cl, &dl, NULL);
        const Img *att[2] = {&z->col0, &z->dep[d]};
        z->fb_clear[d] = make_fb(z->rp_clear[d], 2, att, W, H);
        z->fb_load[d] = make_fb(z->rp_load[d], 2, att, W, H);
        z->pipe_depth[d] = make_pipe(z->pl, z->rp_clear[d], true);
    }
    AttSpec c1 = {R8, S1, VK_ATTACHMENT_LOAD_OP_CLEAR, VK_ATTACHMENT_STORE_OP_STORE, COL, COL};
    z->rp_color = make_rp(1, &c1, NULL, NULL);
    z->fb_color = make_fb(z->rp_color, 1, (const Img *[]){&z->col1}, W, H);
    z->pipe_color = make_pipe(z->pl, z->rp_color, false);

    VkDescriptorType t = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
    z->ssbo = buf_new(SSBO_WORDS * 4);
    z->cdsl = dsl_new(1, &t, VK_SHADER_STAGE_COMPUTE_BIT);
    z->cpl = pl_new(z->cdsl, 4, VK_SHADER_STAGE_COMPUTE_BIT);
    z->cpipe = compute_pipe(z->cpl, shader("comp", LZ_CS), NULL);
    z->cds = ds_new(z->cdsl, 1, &t, (Buf *[]){&z->ssbo});

    z->rb_col0 = buf_new(NPIX * 4);
    z->rb_col1 = buf_new(NPIX * 4);
    z->rb_dep = buf_new(NPIX * 4);
    z->rb_mid = buf_new(NPIX * 4);
    z->m_col0 = calloc(NPIX, 4);
    z->m_col1 = calloc(NPIX, 4);
    z->mid_expect = calloc(NPIX, 4);
    for (int d = 0; d < ND; d++) z->m_dep[d] = calloc(NPIX, sizeof(float));
}

// ---- recording helpers ---------------------------------------------------------------------------------
static void img_barrier(const Img *im, VkImageLayout from, VkImageLayout to)
{
    VkImageMemoryBarrier b = {.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
                              .srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT,
                              .dstAccessMask = VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT,
                              .oldLayout = from, .newLayout = to,
                              .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
                              .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
                              .image = im->i, .subresourceRange = {im->aspect, 0, 1, 0, 1}};
    vkCmdPipelineBarrier(C.cb, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                         0, 0, NULL, 0, NULL, 1, &b);
}

static void copy_to_buf(const Img *im, VkImageLayout steady, Buf *dst)
{
    img_barrier(im, steady, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL);
    VkBufferImageCopy bic = {.imageSubresource = {im->aspect, 0, 0, 1}, .imageExtent = {W, H, 1}};
    vkCmdCopyImageToBuffer(C.cb, im->i, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, dst->b, 1, &bic);
    img_barrier(im, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, steady);
}

// A pass's render area: the whole target, or a quarter of the time a random sub-rectangle.
static VkRect2D pick_area(void)
{
    if (rndn(4)) return (VkRect2D){{0, 0}, {W, H}};
    uint32_t x = rndn(W / 2), y = rndn(H / 2);
    return (VkRect2D){{(int32_t)x, (int32_t)y}, {1 + rndn(W - x), 1 + rndn(H - y)}};
}

static uint32_t pick_color(void) { return rnd() | 0xff000000u; }

static bool depth_cmp(VkCompareOp op, float z, float d)
{
    switch (op) {
    case VK_COMPARE_OP_LESS: return z < d;
    case VK_COMPARE_OP_LESS_OR_EQUAL: return z <= d;
    case VK_COMPARE_OP_GREATER: return z > d;
    case VK_COMPARE_OP_GREATER_OR_EQUAL: return z >= d;
    case VK_COMPARE_OP_ALWAYS: return true;
    default: return false;
    }
}

static const VkCompareOp OPS[] = {VK_COMPARE_OP_LESS, VK_COMPARE_OP_LESS_OR_EQUAL, VK_COMPARE_OP_GREATER,
                                  VK_COMPARE_OP_GREATER_OR_EQUAL, VK_COMPARE_OP_ALWAYS};

typedef struct {
    bool test, write;
    VkCompareOp op;
} DepthState;

// Records one quad inside `area` and applies it to the model (dep NULL for colour-only passes).
static void draw_quad(Lrz *z, VkRect2D area, uint32_t *col, float *dep, DepthState s)
{
    uint32_t x0 = rndn(W), y0 = rndn(H), x1 = x0 + 1 + rndn(W - x0), y1 = y0 + 1 + rndn(H - y0);
    float zz = (float)(2 * rndn(32) + 1) / 64.0f;
    uint32_t c = pick_color();
    Push p = {{2.0f * x0 / W - 1, 2.0f * y0 / H - 1, 2.0f * x1 / W - 1, 2.0f * y1 / H - 1},
              {unorm8(c, 0), unorm8(c, 1), unorm8(c, 2), unorm8(c, 3)}, zz, {0}};
    vkCmdPushConstants(C.cb, z->pl, VK_SHADER_STAGE_VERTEX_BIT, 0, sizeof(p), &p);
    vkCmdDraw(C.cb, 6, 1, 0, 0);

    uint32_t ax0 = area.offset.x, ay0 = area.offset.y;
    uint32_t ax1 = ax0 + area.extent.width, ay1 = ay0 + area.extent.height;
    for (uint32_t y = y0 > ay0 ? y0 : ay0; y < (y1 < ay1 ? y1 : ay1); y++)
        for (uint32_t x = x0 > ax0 ? x0 : ax0; x < (x1 < ax1 ? x1 : ax1); x++) {
            uint32_t i = y * W + x;
            if (dep && s.test) {
                if (!depth_cmp(s.op, zz, dep[i])) continue;
                if (s.write) dep[i] = zz;
            }
            col[i] = c;
        }
}

static void fill_area(uint32_t *col, float *dep, VkRect2D a, uint32_t c, float d)
{
    for (uint32_t y = a.offset.y; y < a.offset.y + a.extent.height; y++)
        for (uint32_t x = a.offset.x; x < a.offset.x + a.extent.width; x++) {
            if (col) col[y * W + x] = c;
            if (dep) dep[y * W + x] = d;
        }
}

static void set_depth_state(DepthState s)
{
    vkCmdSetDepthTestEnable(C.cb, s.test);
    vkCmdSetDepthWriteEnable(C.cb, s.write);
    vkCmdSetDepthCompareOp(C.cb, s.op);
}

static void begin_pass(VkRenderPass rp, VkFramebuffer fb, VkRect2D area, int nclear,
                       const VkClearValue *cv)
{
    VkRenderPassBeginInfo rbi = {.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
                                 .renderPass = rp, .framebuffer = fb, .renderArea = area,
                                 .clearValueCount = nclear, .pClearValues = cv};
    vkCmdBeginRenderPass(C.cb, &rbi, VK_SUBPASS_CONTENTS_INLINE);
    VkViewport vp = {0, 0, W, H, 0, 1};
    vkCmdSetViewport(C.cb, 0, 1, &vp);
    vkCmdSetScissor(C.cb, 0, 1, &area);
}

// ---- the steps -------------------------------------------------------------------------------------------
static void step_depth_pass(Lrz *z, int d, bool clear, VkRect2D area)
{
    static const float CLEARS[] = {1.0f, 0.0f, 0.5f};
    uint32_t cc = pick_color();
    float dc = CLEARS[rndn(3)];
    VkClearValue cv[2] = {{.color = {.float32 = {unorm8(cc, 0), unorm8(cc, 1), unorm8(cc, 2), unorm8(cc, 3)}}},
                          {.depthStencil = {dc, 0}}};
    begin_pass(clear ? z->rp_clear[d] : z->rp_load[d], clear ? z->fb_clear[d] : z->fb_load[d], area,
               clear ? 2 : 0, cv);
    if (clear) fill_area(z->m_col0, z->m_dep[d], area, cc, dc);
    vkCmdBindPipeline(C.cb, VK_PIPELINE_BIND_POINT_GRAPHICS, z->pipe_depth[d]);
    // Mostly one direction for the whole pass (LRZ stays valid); sometimes it changes mid-pass.
    DepthState s = {true, rndn(8) != 0, OPS[rndn(4)]};
    set_depth_state(s);
    int n = 4 + rndn(28);
    for (int i = 0; i < n; i++) {
        if (rndn(10) == 0) {
            s = (DepthState){rndn(16) != 0, rndn(3) != 0, OPS[rndn(5)]};
            set_depth_state(s);
        }
        draw_quad(z, area, z->m_col0, z->m_dep[d], s);
    }
    vkCmdEndRenderPass(C.cb);
}

static void step_color_pass(Lrz *z, bool draws, VkRect2D area)
{
    uint32_t cc = pick_color();
    VkClearValue cv = {.color = {.float32 = {unorm8(cc, 0), unorm8(cc, 1), unorm8(cc, 2), unorm8(cc, 3)}}};
    begin_pass(z->rp_color, z->fb_color, area, 1, &cv);
    fill_area(z->m_col1, NULL, area, cc, 0);
    if (draws) {
        vkCmdBindPipeline(C.cb, VK_PIPELINE_BIND_POINT_GRAPHICS, z->pipe_color);
        int n = 1 + rndn(12);
        for (int i = 0; i < n; i++) draw_quad(z, area, z->m_col1, NULL, (DepthState){0});
    }
    vkCmdEndRenderPass(C.cb);
}

static void step_compute(Lrz *z)
{
    z->ssbo_salt = rnd();
    z->ssbo_written = true;
    vkCmdBindPipeline(C.cb, VK_PIPELINE_BIND_POINT_COMPUTE, z->cpipe);
    vkCmdBindDescriptorSets(C.cb, VK_PIPELINE_BIND_POINT_COMPUTE, z->cpl, 0, 1, &z->cds, 0, NULL);
    vkCmdPushConstants(C.cb, z->cpl, VK_SHADER_STAGE_COMPUTE_BIT, 0, 4, &z->ssbo_salt);
    vkCmdDispatch(C.cb, SSBO_WORDS / 64, 1, 1);
}

static void step_clear_depth_image(Lrz *z, int d)
{
    float v = rndn(2) ? 1.0f : 0.0f;
    img_barrier(&z->dep[d], DEP, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
    VkClearDepthStencilValue cv = {v, 0};
    VkImageSubresourceRange r = {VK_IMAGE_ASPECT_DEPTH_BIT, 0, 1, 0, 1};
    vkCmdClearDepthStencilImage(C.cb, z->dep[d].i, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, &cv, 1, &r);
    img_barrier(&z->dep[d], VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, DEP);
    fill_area(NULL, z->m_dep[d], (VkRect2D){{0, 0}, {W, H}}, 0, v);
}

static void step_copy_depth(Lrz *z, int d)
{
    copy_to_buf(&z->dep[d], DEP, &z->rb_mid);
    if (d == D32) memcpy(z->mid_expect, z->m_dep[D32], NPIX * 4);
}

static void step_copy_color(Lrz *z)
{
    img_barrier(&z->col0, COL, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL);
    img_barrier(&z->col1, COL, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
    VkImageCopy ic = {.srcSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1},
                      .dstSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1},
                      .extent = {W, H, 1}};
    vkCmdCopyImage(C.cb, z->col0.i, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, z->col1.i,
                   VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &ic);
    img_barrier(&z->col0, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, COL);
    img_barrier(&z->col1, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, COL);
    memcpy(z->m_col1, z->m_col0, NPIX * 4);
}

static int pick_kind(void)
{
    int r = rndn(100), k = 0;
    while (r >= KW[k]) r -= KW[k++];
    return k;
}

// Records one step, appends its letter (and depth format) to seq.
static void record_step(Lrz *z, int k, Str *seq)
{
    int d = rndn(ND);
    switch (k) {
    case K_DEPTH_CLEAR: step_depth_pass(z, d, true, pick_area()); break;
    case K_DEPTH_LOAD: step_depth_pass(z, d, false, pick_area()); break;
    case K_COLOR_DRAW: step_color_pass(z, true, pick_area()); break;
    case K_COLOR_EMPTY: step_color_pass(z, false, pick_area()); break;
    case K_COMPUTE: step_compute(z); break;
    case K_CLEAR_DEPTH_IMG: step_clear_depth_image(z, d); break;
    case K_COPY_DEPTH: step_copy_depth(z, d); break;
    case K_COPY_COLOR: step_copy_color(z); break;
    }
    bool uses_d = k == K_DEPTH_CLEAR || k == K_DEPTH_LOAD || k == K_CLEAR_DEPTH_IMG || k == K_COPY_DEPTH;
    str_add(seq, "%c%s", KCH[k], uses_d ? (d == D32 ? "4" : "2") : "");
    barrier_all(C.cb);
}

// ---- checking --------------------------------------------------------------------------------------------
static size_t diff_u32(const uint32_t *got, const uint32_t *want, size_t n, size_t *first)
{
    size_t bad = 0;
    for (size_t i = 0; i < n; i++)
        if (got[i] != want[i] && !bad++) *first = i;
    return bad;
}

// Returns the number of wrong words this iteration; prints the first few failures in detail.
static size_t check_iteration(Lrz *z, int it, const char *seq, bool had_mid, int *fail_lines)
{
    struct { const char *what; const uint32_t *got, *want; size_t n; } c[4] = {
        {"col0", z->rb_col0.p, z->m_col0, NPIX},
        {"col1", z->rb_col1.p, z->m_col1, NPIX},
        {"D32", z->rb_dep.p, (const uint32_t *)z->m_dep[D32], NPIX},
        {"D32 mid-copy", z->rb_mid.p, (const uint32_t *)z->mid_expect, had_mid ? NPIX : 0},
    };
    size_t total = 0;
    for (int k = 0; k < 4; k++) {
        size_t first = 0, bad = diff_u32(c[k].got, c[k].want, c[k].n, &first);
        total += bad;
        if (bad && (*fail_lines)++ < MAX_FAIL_LINES)
            fail("lrz", "iteration %d [%s]: %s %zu wrong, first at (%zu,%zu) got 0x%08x want 0x%08x",
                 it, seq, c[k].what, bad, first % W, first / W, c[k].got[first], c[k].want[first]);
    }
    if (z->ssbo_written) {
        const uint32_t *v = z->ssbo.p;
        size_t bad = 0;
        for (uint32_t i = 0; i < SSBO_WORDS; i++) bad += v[i] != i * 3u + z->ssbo_salt;
        total += bad;
        if (bad && (*fail_lines)++ < MAX_FAIL_LINES)
            fail("lrz", "iteration %d [%s]: compute output %zu wrong", it, seq, bad);
    }
    return total;
}

// Defines every attachment once: layouts out of UNDEFINED, then full-area clears.
static void lz_init_contents(Lrz *z)
{
    cb_begin();
    img_barrier(&z->col0, VK_IMAGE_LAYOUT_UNDEFINED, COL);
    img_barrier(&z->col1, VK_IMAGE_LAYOUT_UNDEFINED, COL);
    for (int d = 0; d < ND; d++) img_barrier(&z->dep[d], VK_IMAGE_LAYOUT_UNDEFINED, DEP);
    VkRect2D full = {{0, 0}, {W, H}};
    VkClearValue cv[2] = {{.color = {.float32 = {0, 0, 0, 1}}}, {.depthStencil = {1.0f, 0}}};
    for (int d = 0; d < ND; d++) {
        begin_pass(z->rp_clear[d], z->fb_clear[d], full, 2, cv);
        vkCmdEndRenderPass(C.cb);
        barrier_all(C.cb);
        fill_area(NULL, z->m_dep[d], full, 0, 1.0f);
    }
    begin_pass(z->rp_color, z->fb_color, full, 1, cv);
    vkCmdEndRenderPass(C.cb);
    barrier_all(C.cb);
    fill_area(z->m_col0, NULL, full, 0xff000000u, 0);
    fill_area(z->m_col1, NULL, full, 0xff000000u, 0);
    cb_submit_wait();
}

void test_lrz(int iterations)
{
    if (C.props.vendorID != 0x5143) {
        skip("lrz", "not an Adreno");
        return;
    }
    const char *e = getenv("MESASYNTH_SEED");
    uint64_t seed = e && *e ? strtoull(e, NULL, 0) : 1;
    g_seed = seed;
    Lrz z = {0};
    lz_setup(&z);
    lz_init_contents(&z);
    info("lrz: %d iterations, seed %llu, %ux%u, D32 + D16 (letters: C clear-depth pass, L load-depth "
         "pass, c colour pass, e empty colour pass, x compute, z depth-image clear, d depth copy, "
         "k image copy; 4/2 = D32/D16)", iterations, (unsigned long long)seed, W, H);

    size_t wrong = 0;
    int bad_iters = 0, fail_lines = 0;
    double t0 = now_ms();
    for (int it = 0; it < iterations; it++) {
        Str seq = {0};
        z.ssbo_written = false;
        bool had_mid = false;
        cb_begin();
        int n = 4 + rndn(9);
        for (int s = 0; s < n; s++) {
            int k = pick_kind();
            record_step(&z, k, &seq);
            // Only the last depth copy is in rb_mid; it is checked when it was D32.
            if (k == K_COPY_DEPTH) had_mid = seq.s[seq.len - 1] == '4';
        }
        copy_to_buf(&z.col0, COL, &z.rb_col0);
        copy_to_buf(&z.col1, COL, &z.rb_col1);
        copy_to_buf(&z.dep[D32], DEP, &z.rb_dep);
        barrier_all(C.cb);
        cb_submit_wait();
        size_t w = check_iteration(&z, it, seq.s, had_mid, &fail_lines);
        wrong += w;
        bad_iters += w != 0;
        free(seq.s);
        if ((it + 1) % 100 == 0) info("lrz: %d/%d iterations, %d wrong so far", it + 1, iterations, bad_iters);
    }
    metric("lrz-iterations-per-s", iterations / ((now_ms() - t0) / 1000.0), "it/s");
    if (bad_iters)
        fail("lrz", "%d of %d iterations rendered something the model did not (%zu wrong words)",
             bad_iters, iterations, wrong);
    else
        pass("lrz", "%d iterations, every attachment and the compute output exact, no device loss",
             iterations);
}
