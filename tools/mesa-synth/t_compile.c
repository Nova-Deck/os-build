// mesasynth -- 0010 (ir3/sched use-set walk) and 0011 (preamble limited to the safe constlen).
//
// Both are compiler changes that must not change results, and each claims a compile-time win:
//   0010: values with thousands of uses (a descriptor in a fully unrolled loop) no longer make the
//         scheduler quadratic. Checked with an unrolled compute shader of N loads from one SSBO.
//   0011: when the preamble candidates cannot fit the free const space, the variant stays under the
//         safe constlen, so Turnip no longer compiles a second, safe-constlen variant whenever
//         another stage uses consts. Checked with a VS that reads a UBO and an FS with N hoistable
//         uniform expressions, rendered and compared to a CPU reference.
// Every compile carries a salt so neither the disk nor the in-memory pipeline cache can hit.
#include "synth.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define REPS 3

// ---- 0010: unrolled loads ---------------------------------------------------------------------------
static char *unrolled_src(int n, uint32_t salt)
{
    Str s = {0};
    str_add(&s, "#version 450\nlayout(local_size_x = 64) in;\n"
                "layout(std430, binding = 0) buffer B { uint d[]; };\n"
                "void main() {\n  uint g = gl_GlobalInvocationID.x;\n  uint acc = g ^ %uu;\n",
            salt);
    for (int i = 0; i < n; i++)
        str_add(&s, "  acc = acc * 31u + d[(g + %uu) & 1023u];\n", (unsigned)((i * 37) % 1024));
    str_add(&s, "  d[1024u + g] = acc;\n}\n");
    return s.s;
}

static void compile_unrolled(int n)
{
    VkDescriptorType t[] = {VK_DESCRIPTOR_TYPE_STORAGE_BUFFER};
    VkDescriptorSetLayout dsl = dsl_new(1, t, VK_SHADER_STAGE_COMPUTE_BIT);
    VkPipelineLayout pl = pl_new(dsl, 0, 0);
    Buf b = buf_new((1024 + 256) * 4);
    Buf *bufs[] = {&b};
    VkDescriptorSet ds = ds_new(dsl, 1, t, bufs);
    uint32_t *d = b.p;
    double best = 1e30, sum = 0;
    size_t bad = 0;
    for (int r = 0; r < REPS; r++) {
        uint32_t salt = 0x51u + r * 1000u + n;
        char *src = unrolled_src(n, salt);
        VkShaderModule m = shader("comp", src);
        free(src);
        double ms;
        VkPipeline p = compute_pipe(pl, m, &ms);
        best = ms < best ? ms : best;
        sum += ms;
        for (int i = 0; i < 1024; i++) d[i] = i * 2654435761u ^ 0xABCD;
        memset(d + 1024, 0, 256 * 4);
        cb_begin();
        vkCmdBindPipeline(C.cb, VK_PIPELINE_BIND_POINT_COMPUTE, p);
        vkCmdBindDescriptorSets(C.cb, VK_PIPELINE_BIND_POINT_COMPUTE, pl, 0, 1, &ds, 0, NULL);
        vkCmdDispatch(C.cb, 4, 1, 1);
        cb_submit_wait();
        for (uint32_t g = 0; g < 256; g++) {
            uint32_t acc = g ^ salt;
            for (int i = 0; i < n; i++) acc = acc * 31u + d[(g + (i * 37) % 1024) & 1023];
            if (d[1024 + g] != acc) bad++;
        }
        vkDestroyPipeline(C.dev, p, NULL);
    }
    char *name = strfmt("compile-unrolled-%d", n);
    if (bad)
        fail(name, "%zu/%d results wrong", bad, 256 * REPS);
    else
        pass(name, "%d loads from one SSBO, results match, compile min %.1f ms", n, best);
    metric(name, best, "ms(min)");
    char *mname = strfmt("%s-mean", name);
    metric(mname, sum / REPS, "ms");
    free(mname);
    free(name);
    vkFreeDescriptorSets(C.dev, C.dpool, 1, &ds);
    vkDestroyPipelineLayout(C.dev, pl, NULL);
    vkDestroyDescriptorSetLayout(C.dev, dsl, NULL);
    buf_free(&b);
}

void test_compile(void)
{
    compile_unrolled(1000);
    compile_unrolled(4000);
    compile_unrolled(8000);
}

// ---- 0011: preamble over the const file -------------------------------------------------------------
#define NA 256 // uvec4 entries in the FS UBO
#define RT 64  // render target size

static const char *PRE_VS =
    "#version 450\n"
    "layout(std140, binding = 1) uniform VU { vec4 scale; vec4 off; };\n"
    "void main() {\n"
    "  vec2 p = vec2(float((gl_VertexIndex << 1) & 2), float(gl_VertexIndex & 2)) * 2.0 - 1.0;\n"
    "  gl_Position = vec4(p * scale.xy + off.xy, 0.0, 1.0);\n"
    "}\n";

static char *pre_fs(int nc, uint32_t salt)
{
    Str s = {0};
    str_add(&s, "#version 450\n"
                "layout(std140, binding = 0) uniform U { uvec4 a[%d]; };\n"
                "layout(location = 0) out uint o;\n"
                "void main() {\n"
                "  uint x = uint(gl_FragCoord.x), y = uint(gl_FragCoord.y);\n"
                "  uint acc = ((x * 2654435761u) ^ y) ^ %uu;\n",
            NA, salt);
    for (int i = 0; i < nc; i++)
        str_add(&s,
                "  { uvec4 q = a[%d]; uint c = (((q.x + %uu) * 2654435761u) ^ ((q.y >> %uu) * 40503u)) ^ "
                "((q.z * (q.w | 1u)) + %uu); acc = ((acc ^ c) * 16777619u) + (x >> %uu); }\n",
                i % NA, (unsigned)i, (unsigned)(i % 13), (unsigned)(i * 977u), (unsigned)(i & 3));
    str_add(&s, "  o = acc;\n}\n");
    return s.s;
}

static uint32_t pre_ref(const uint32_t *a, int nc, uint32_t salt, uint32_t x, uint32_t y)
{
    uint32_t acc = ((x * 2654435761u) ^ y) ^ salt;
    for (int i = 0; i < nc; i++) {
        const uint32_t *q = a + (i % NA) * 4;
        uint32_t c = (((q[0] + (uint32_t)i) * 2654435761u) ^ ((q[1] >> (i % 13)) * 40503u)) ^
                     ((q[2] * (q[3] | 1u)) + (uint32_t)i * 977u);
        acc = ((acc ^ c) * 16777619u) + (x >> (i & 3));
    }
    return acc;
}

typedef struct {
    VkRenderPass rp;
    VkFramebuffer fb;
    Img rt;
    Buf ubo, vubo, rb;
    VkDescriptorSetLayout dsl;
    VkPipelineLayout pl;
    VkDescriptorSet ds;
} PreEnv;

static void pre_env(PreEnv *e)
{
    e->rt = img_new(RT, RT, VK_FORMAT_R32_UINT, VK_SAMPLE_COUNT_1_BIT,
                    VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT);
    VkAttachmentDescription ad = {.format = VK_FORMAT_R32_UINT,
                                  .samples = VK_SAMPLE_COUNT_1_BIT,
                                  .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
                                  .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
                                  .stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE,
                                  .stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE,
                                  .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
                                  .finalLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL};
    VkAttachmentReference ar = {0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
    VkSubpassDescription sd = {.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS,
                               .colorAttachmentCount = 1,
                               .pColorAttachments = &ar};
    VkSubpassDependency dep = {0, VK_SUBPASS_EXTERNAL,
                               VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
                               VK_PIPELINE_STAGE_TRANSFER_BIT,
                               VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT, 0};
    VkRenderPassCreateInfo rpci = {.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
                                   .attachmentCount = 1,
                                   .pAttachments = &ad,
                                   .subpassCount = 1,
                                   .pSubpasses = &sd,
                                   .dependencyCount = 1,
                                   .pDependencies = &dep};
    VKCHECK(vkCreateRenderPass(C.dev, &rpci, NULL, &e->rp));
    VkFramebufferCreateInfo fci = {.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
                                   .renderPass = e->rp,
                                   .attachmentCount = 1,
                                   .pAttachments = &e->rt.v,
                                   .width = RT,
                                   .height = RT,
                                   .layers = 1};
    VKCHECK(vkCreateFramebuffer(C.dev, &fci, NULL, &e->fb));

    e->ubo = buf_new(NA * 16);
    uint32_t *a = e->ubo.p;
    for (int i = 0; i < NA * 4; i++) a[i] = (uint32_t)i * 0x9E3779B9u ^ 0x7F4A7C15u;
    e->vubo = buf_new(32);
    float *v = e->vubo.p;
    v[0] = v[1] = 1.0f;
    v[2] = v[3] = 0.0f;
    v[4] = v[5] = v[6] = v[7] = 0.0f;
    e->rb = buf_new(RT * RT * 4);
    VkDescriptorType t[] = {VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER};
    e->dsl = dsl_new(2, t, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT);
    e->pl = pl_new(e->dsl, 0, 0);
    Buf *bufs[] = {&e->ubo, &e->vubo};
    e->ds = ds_new(e->dsl, 2, t, bufs);
}

static VkPipeline pre_pipe(PreEnv *e, VkShaderModule fs, double *ms)
{
    VkPipelineShaderStageCreateInfo st[2] = {
        {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
         .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = shader("vert", PRE_VS), .pName = "main"},
        {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
         .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = fs, .pName = "main"},
    };
    VkPipelineVertexInputStateCreateInfo vi = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO};
    VkPipelineInputAssemblyStateCreateInfo ia = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
        .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST};
    VkViewport vp = {0, 0, RT, RT, 0, 1};
    VkRect2D sc = {{0, 0}, {RT, RT}};
    VkPipelineViewportStateCreateInfo vs = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
        .viewportCount = 1, .pViewports = &vp, .scissorCount = 1, .pScissors = &sc};
    VkPipelineRasterizationStateCreateInfo rs = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .lineWidth = 1.0f};
    VkPipelineMultisampleStateCreateInfo ms_ = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
        .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT};
    VkPipelineColorBlendAttachmentState cba = {.colorWriteMask = 0xF};
    VkPipelineColorBlendStateCreateInfo cb = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
        .attachmentCount = 1, .pAttachments = &cba};
    VkGraphicsPipelineCreateInfo ci = {.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
                                       .stageCount = 2, .pStages = st,
                                       .pVertexInputState = &vi, .pInputAssemblyState = &ia,
                                       .pViewportState = &vs, .pRasterizationState = &rs,
                                       .pMultisampleState = &ms_, .pColorBlendState = &cb,
                                       .layout = e->pl, .renderPass = e->rp};
    VkPipeline p;
    double t0 = now_ms();
    VKCHECK(vkCreateGraphicsPipelines(C.dev, VK_NULL_HANDLE, 1, &ci, NULL, &p));
    *ms = now_ms() - t0;
    return p;
}

static size_t pre_render_check(PreEnv *e, VkPipeline p, int nc, uint32_t salt, long *first)
{
    cb_begin();
    VkClearValue cv = {.color = {.uint32 = {0xDEADBEEFu, 0, 0, 0}}};
    VkRenderPassBeginInfo rbi = {.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
                                 .renderPass = e->rp, .framebuffer = e->fb,
                                 .renderArea = {{0, 0}, {RT, RT}},
                                 .clearValueCount = 1, .pClearValues = &cv};
    vkCmdBeginRenderPass(C.cb, &rbi, VK_SUBPASS_CONTENTS_INLINE);
    vkCmdBindPipeline(C.cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p);
    vkCmdBindDescriptorSets(C.cb, VK_PIPELINE_BIND_POINT_GRAPHICS, e->pl, 0, 1, &e->ds, 0, NULL);
    vkCmdDraw(C.cb, 3, 1, 0, 0);
    vkCmdEndRenderPass(C.cb);
    VkBufferImageCopy bic = {.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1},
                             .imageExtent = {RT, RT, 1}};
    vkCmdCopyImageToBuffer(C.cb, e->rt.i, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, e->rb.b, 1, &bic);
    barrier_all(C.cb);
    cb_submit_wait();
    const uint32_t *got = e->rb.p, *a = e->ubo.p;
    size_t bad = 0;
    *first = -1;
    for (uint32_t y = 0; y < RT; y++)
        for (uint32_t x = 0; x < RT; x++)
            if (got[y * RT + x] != pre_ref(a, nc, salt, x, y)) {
                if (*first < 0) *first = y * RT + x;
                bad++;
            }
    return bad;
}

void test_preamble(void)
{
    static const int NCS[] = {32, 256, 1024, 2048};
    PreEnv e;
    pre_env(&e);
    for (size_t k = 0; k < sizeof(NCS) / sizeof(NCS[0]); k++) {
        int nc = NCS[k];
        double best = 1e30, sum = 0;
        size_t bad = 0;
        long first = -1;
        for (int r = 0; r < REPS; r++) {
            uint32_t salt = 0x1000u + r * 7919u + nc;
            char *src = pre_fs(nc, salt);
            VkShaderModule fs = shader("frag", src);
            free(src);
            double ms;
            VkPipeline p = pre_pipe(&e, fs, &ms);
            best = ms < best ? ms : best;
            sum += ms;
            long f;
            size_t b = pre_render_check(&e, p, nc, salt, &f);
            if (b && first < 0) first = f;
            bad += b;
            vkDestroyPipeline(C.dev, p, NULL);
        }
        char *name = strfmt("preamble-nc%d", nc);
        if (bad)
            fail(name, "%zu/%d pixels wrong, first at (%ld,%ld)", bad, RT * RT * REPS,
                 first % RT, first / RT);
        else
            pass(name, "%d hoistable uniform expressions, VS reads a UBO, %dx%d exact, compile min %.1f ms",
                 nc, RT, RT, best);
        metric(name, best, "ms(min)");
        char *mname = strfmt("%s-mean", name);
        metric(mname, sum / REPS, "ms");
        free(mname);
        free(name);
    }
}
