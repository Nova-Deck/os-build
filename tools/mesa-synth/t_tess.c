// mesasynth -- 0009 (tu: modify hull shader programming).
//
// On a6xx the VS runs merged into the HS wave, one fiber per control point, and PC_HS_PARAM_0
// tells the hardware how many fibers a patch gets. Before 0009 that was the TCS OUTPUT count; with
// more input than output control points the VS for the extra inputs never ran and the TCS read
// garbage from gl_in[]. 0009 programs max(input, output), and moves the write next to the
// patch-control-points state so the dynamic-state path gets it too.
//
// The check: every TCS invocation sums ALL of its gl_in[] values, so an unexecuted VS fiber shows
// up as a wrong sum. The TES writes one value per (patch, tess coord) into a buffer the CPU checks
// against a reference, so per-vertex outputs, patch outputs and cross-invocation reads after
// barrier() are all covered. Run over input x output control points, three domains, static and
// dynamic patch control points.
#include "synth.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "tess.h"

static const char *MODE[4] = {"static", "dynamic", "instanced", "rasterized"};
const int INS[NIN] = {1, 3, 4, 8, 16, 32};
const int OUTS[NOUT] = {1, 3, 4, 16, 32};
const char *DOMAINS[3] = {"quads", "triangles", "isolines"};

static const char *VS =
    "#version 450\n"
    "layout(std430, binding = 0) readonly buffer V { uint vdata[]; };\n"
    "layout(location = 0) out uint vout;\n"
    "void main() { vout = vdata[gl_VertexIndex]; gl_Position = vec4(0.0); }\n";

// The rasterized variant: the VS input comes from a vertex buffer, as in the CTS draw tests.
static const char *VS_VB =
    "#version 450\n"
    "layout(location = 0) in uint a;\n"
    "layout(location = 0) out uint vout;\n"
    "void main() { vout = a; gl_Position = vec4(0.0); }\n";

static const char *FS =
    "#version 450\nlayout(location = 0) out vec4 o;\nvoid main() { o = vec4(1.0); }\n";

static const char *head(bool gles)
{
    return gles ? "#version 320 es\nprecision highp float;\nprecision highp int;\n" : "#version 450\n";
}

static const char *obase_decl(bool gles)
{
    return gles ? "uniform highp uint obase;\n" : "layout(push_constant) uniform PC { uint obase; } pc;\n";
}

char *tcs_src(int out, int ex, bool gles)
{
    Str s = {0};
    str_add(&s, "%slayout(vertices = %d) out;\n", head(gles), out);
    str_add(&s, "layout(location = 0) in uint vin[];\nlayout(location = 0) out uint cp[];\n");
    if (ex && gles)
        for (int e = 0; e < ex; e++) str_add(&s, "layout(location = %d) out uvec4 ex%d[];\n", 1 + e, e);
    else if (ex)
        str_add(&s, "layout(location = 1) out uvec4 ex[][%d];\n", ex);
    str_add(&s, "layout(location = 20) patch out uint psum;\n%s"
                "void main() {\n"
                "  uint s = 0u;\n"
                "  for (int k = 0; k < gl_PatchVerticesIn; k++) s += vin[k] * uint(k + 1);\n"
                "  uint mine = s * 31u + uint(gl_InvocationID) * 7919u + uint(gl_PrimitiveID);\n"
                "  cp[gl_InvocationID] = mine;\n", obase_decl(gles));
    if (ex && gles)
        for (int e = 0; e < ex; e++)
            str_add(&s, "  ex%d[gl_InvocationID] = uvec4(mine + %du, mine ^ %du, %du, mine * 3u);\n", e, e, e, e);
    else if (ex)
        str_add(&s, "  for (int e = 0; e < %d; e++)\n"
                    "    ex[gl_InvocationID][e] = uvec4(mine + uint(e), mine ^ uint(e), uint(e), mine * 3u);\n",
                ex);
    str_add(&s, "  barrier();\n"
                "  if (gl_InvocationID == 0) {\n"
                "    uint t = uint(gl_PatchVerticesIn) * 1000003u;\n"
                "    for (int k = 0; k < %d; k++) t += cp[k] * uint(k + 3);\n"
                "    psum = t;\n"
                "    gl_TessLevelOuter[0] = %d.0; gl_TessLevelOuter[1] = %d.0;\n"
                "    gl_TessLevelOuter[2] = %d.0; gl_TessLevelOuter[3] = %d.0;\n"
                "    gl_TessLevelInner[0] = %d.0; gl_TessLevelInner[1] = %d.0;\n"
                "  }\n}\n",
            out, L, L, L, L, L, L);
    return s.s;
}

char *tes_src(int out, int ex, int dom, bool gles)
{
    Str s = {0};
    str_add(&s, "%slayout(%s, equal_spacing, ccw) in;\n", head(gles), DOMAINS[dom]);
    str_add(&s, "layout(location = 0) in uint cp[];\n");
    if (ex && gles)
        for (int e = 0; e < ex; e++) str_add(&s, "layout(location = %d) in uvec4 ex%d[];\n", 1 + e, e);
    else if (ex)
        str_add(&s, "layout(location = 1) in uvec4 ex[][%d];\n", ex);
    str_add(&s, "layout(location = 20) patch in uint psum;\n"
                "layout(std430, binding = 1) buffer O { uint outv[]; };\n%s"
                "void main() {\n"
                "  uint acc = psum;\n"
                "  for (int k = 0; k < %d; k++) acc = acc * 17u + cp[k];\n",
            obase_decl(gles), out);
    if (ex && gles)
        for (int e = 0; e < ex; e++)
            str_add(&s, "  for (int k = 0; k < %d; k++) acc += ex%d[k].x ^ ex%d[k].w;\n", out, e, e);
    else if (ex)
        str_add(&s, "  for (int k = 0; k < %d; k++)\n"
                    "    for (int e = 0; e < %d; e++) acc += ex[k][e].x ^ ex[k][e].w;\n",
                out, ex);
    str_add(&s, "  uint base = %s + uint(gl_PrimitiveID) * %du;\n", gles ? "obase" : "pc.obase", GRID);
    if (dom == 1) {
        str_add(&s, "  outv[base] = acc;\n");
    } else {
        str_add(&s, "  uint i = uint(round(gl_TessCoord.x * %d.0));\n"
                    "  uint j = uint(round(gl_TessCoord.y * %d.0));\n"
                    "  outv[base + i * %du + j] = acc + i * 131u + j * 7u;\n",
                L, L, L + 1);
    }
    str_add(&s, "  gl_Position = vec4(gl_TessCoord.xy * 2.0 - 1.0, 0.0, 1.0);\n}\n");
    return s.s;
}

// MESASYNTH_FILTER=<substring>: run only the configs whose name contains it (frees `name`).
bool wanted(char *name)
{
    const char *f = getenv("MESASYNTH_FILTER");
    bool ok = !f || !*f || strstr(name, f);
    free(name);
    return ok;
}

uint32_t tess_patches(void)
{
    static uint32_t n;
    if (n) return n;
    n = PATCHES_DEFAULT;
    const char *s = getenv("MESASYNTH_PATCHES");
    if (s && *s) {
        char *end;
        long v = strtol(s, &end, 10);
        if (*end || v < 1 || v > PATCHES_MAX)
            fprintf(stderr, "MESASYNTH_PATCHES=%s is not 1..%d, using %u\n", s, PATCHES_MAX, n);
        else
            n = (uint32_t)v;
    }
    return n;
}

uint32_t vdata_at(uint32_t v) { return (v * 2654435761u) ^ (v >> 3) ^ 0x1234u; }

// Reference for one patch; writes into the region `o` (GRID entries), sentinel elsewhere.
static void ref_patch(uint32_t *o, int in, int out, int ex, int dom, uint32_t p)
{
    uint32_t s = 0, cp[32], acc;
    for (int k = 0; k < in; k++) s += vdata_at(p * in + k) * (uint32_t)(k + 1);
    for (int inv = 0; inv < out; inv++) cp[inv] = s * 31u + (uint32_t)inv * 7919u + p;
    uint32_t t = (uint32_t)in * 1000003u;
    for (int k = 0; k < out; k++) t += cp[k] * (uint32_t)(k + 3);
    acc = t;
    for (int k = 0; k < out; k++) acc = acc * 17u + cp[k];
    for (int k = 0; k < out; k++)
        for (int e = 0; e < ex; e++) acc += (cp[k] + e) ^ (cp[k] * 3u);
    if (dom == 1) {
        o[0] = acc;
        return;
    }
    int jmax = dom == 0 ? L : L - 1; // isolines: v = j / L for j < L lines
    for (int i = 0; i <= L; i++)
        for (int j = 0; j <= jmax; j++) o[i * (L + 1) + j] = acc + i * 131u + j * 7u;
}

typedef struct {
    VkRenderPass rp, rp_rast;
    VkFramebuffer fb, fb_rast;
    Img rt;
    VkDescriptorSetLayout dsl;
    VkPipelineLayout pl;
    VkDescriptorSet ds;
    Buf vdata, out;
} TessEnv;

static VkPipeline tess_pipe(TessEnv *e, VkShaderModule tcs, VkShaderModule tes, int in, bool dyn,
                            bool rast)
{
    VkPipelineShaderStageCreateInfo st[4] = {
        {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
         .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = shader("vert", rast ? VS_VB : VS),
         .pName = "main"},
        {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
         .stage = VK_SHADER_STAGE_TESSELLATION_CONTROL_BIT, .module = tcs, .pName = "main"},
        {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
         .stage = VK_SHADER_STAGE_TESSELLATION_EVALUATION_BIT, .module = tes, .pName = "main"},
        {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
         .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = shader("frag", FS), .pName = "main"},
    };
    VkVertexInputBindingDescription vb = {0, 4, VK_VERTEX_INPUT_RATE_VERTEX};
    VkVertexInputAttributeDescription va = {0, 0, VK_FORMAT_R32_UINT, 0};
    VkPipelineVertexInputStateCreateInfo vi = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
        .vertexBindingDescriptionCount = rast ? 1 : 0, .pVertexBindingDescriptions = &vb,
        .vertexAttributeDescriptionCount = rast ? 1 : 0, .pVertexAttributeDescriptions = &va};
    VkViewport vp = {0, 0, 16, 16, 0, 1};
    VkRect2D sc = {{0, 0}, {16, 16}};
    VkPipelineViewportStateCreateInfo vps = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
        .viewportCount = 1, .pViewports = &vp, .scissorCount = 1, .pScissors = &sc};
    VkPipelineMultisampleStateCreateInfo ms = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
        .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT};
    VkPipelineColorBlendAttachmentState cba = {.colorWriteMask = 0xF};
    VkPipelineColorBlendStateCreateInfo cbs = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
        .attachmentCount = 1, .pAttachments = &cba};
    VkPipelineInputAssemblyStateCreateInfo ia = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
        .topology = VK_PRIMITIVE_TOPOLOGY_PATCH_LIST};
    VkPipelineTessellationStateCreateInfo ts = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_TESSELLATION_STATE_CREATE_INFO,
        .patchControlPoints = dyn ? 1 : in};
    VkPipelineRasterizationStateCreateInfo rs = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
        .rasterizerDiscardEnable = !rast,
        .lineWidth = 1.0f};
    VkDynamicState ds[] = {VK_DYNAMIC_STATE_PATCH_CONTROL_POINTS_EXT};
    VkPipelineDynamicStateCreateInfo dsi = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
        .dynamicStateCount = 1,
        .pDynamicStates = ds};
    VkGraphicsPipelineCreateInfo ci = {.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
                                       .stageCount = rast ? 4 : 3,
                                       .pStages = st,
                                       .pViewportState = rast ? &vps : NULL,
                                       .pMultisampleState = rast ? &ms : NULL,
                                       .pColorBlendState = rast ? &cbs : NULL,
                                       .pVertexInputState = &vi,
                                       .pInputAssemblyState = &ia,
                                       .pTessellationState = &ts,
                                       .pRasterizationState = &rs,
                                       .pDynamicState = dyn ? &dsi : NULL,
                                       .layout = e->pl,
                                       .renderPass = rast ? e->rp_rast : e->rp};
    VkPipeline p;
    VKCHECK(vkCreateGraphicsPipelines(C.dev, VK_NULL_HANDLE, 1, &ci, NULL, &p));
    return p;
}

// Checks region r (GRID * PATCHES entries) against the reference; returns wrong slot count.
size_t check_region(const char *name, const uint32_t *got, int in, int out, int ex, int dom)
{
    uint32_t want[GRID];
    size_t bad = 0;
    long first = -1;
    uint32_t fg = 0, fw = 0;
    for (uint32_t p = 0; p < PATCHES; p++) {
        for (int i = 0; i < GRID; i++) want[i] = 0xFFFFFFFFu;
        ref_patch(want, in, out, ex, dom, p);
        for (int i = 0; i < GRID; i++)
            if (got[p * GRID + i] != want[i]) {
                if (first < 0) {
                    first = p * GRID + i;
                    fg = got[p * GRID + i];
                    fw = want[i];
                }
                bad++;
            }
    }
    if (bad)
        fail(name, "%zu/%u slots wrong, first patch %ld slot %ld: got 0x%08x want 0x%08x", bad,
             PATCHES * GRID, first / GRID, first % GRID, fg, fw);
    return bad;
}

static void record_draw(TessEnv *e, VkPipeline p, int in, uint32_t obase, bool dyn, int instances)
{
    if (dyn) vkCmdSetPatchControlPointsEXT(C.cb, in);
    vkCmdPushConstants(C.cb, e->pl,
                       VK_SHADER_STAGE_TESSELLATION_CONTROL_BIT |
                           VK_SHADER_STAGE_TESSELLATION_EVALUATION_BIT,
                       0, 4, &obase);
    vkCmdDraw(C.cb, in * PATCHES, instances, 0, 0);
    (void)p;
}

static void begin_rp(TessEnv *e, VkPipeline p, bool rast)
{
    VkClearValue cv = {.color = {.float32 = {0, 0, 0, 0}}};
    VkRenderPassBeginInfo rbi = {.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
                                 .renderPass = rast ? e->rp_rast : e->rp,
                                 .framebuffer = rast ? e->fb_rast : e->fb,
                                 .clearValueCount = rast ? 1 : 0,
                                 .pClearValues = &cv,
                                 .renderArea = {{0, 0}, {16, 16}}};
    vkCmdBeginRenderPass(C.cb, &rbi, VK_SUBPASS_CONTENTS_INLINE);
    vkCmdBindPipeline(C.cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p);
    vkCmdBindDescriptorSets(C.cb, VK_PIPELINE_BIND_POINT_GRAPHICS, e->pl, 0, 1, &e->ds, 0, NULL);
    if (rast) {
        VkDeviceSize off = 0;
        vkCmdBindVertexBuffers(C.cb, 0, 1, &e->vdata.b, &off);
    }
}

static void tess_env(TessEnv *e)
{
    VkSubpassDescription sd = {.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS};
    VkRenderPassCreateInfo rpci = {.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
                                   .subpassCount = 1,
                                   .pSubpasses = &sd};
    VKCHECK(vkCreateRenderPass(C.dev, &rpci, NULL, &e->rp));
    VkFramebufferCreateInfo fci = {.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
                                   .renderPass = e->rp,
                                   .width = 16,
                                   .height = 16,
                                   .layers = 1};
    VKCHECK(vkCreateFramebuffer(C.dev, &fci, NULL, &e->fb));

    e->rt = img_new(16, 16, VK_FORMAT_R8G8B8A8_UNORM, VK_SAMPLE_COUNT_1_BIT,
                    VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT);
    VkAttachmentDescription ad = {0, VK_FORMAT_R8G8B8A8_UNORM, VK_SAMPLE_COUNT_1_BIT,
                                  VK_ATTACHMENT_LOAD_OP_CLEAR, VK_ATTACHMENT_STORE_OP_STORE,
                                  VK_ATTACHMENT_LOAD_OP_DONT_CARE, VK_ATTACHMENT_STORE_OP_DONT_CARE,
                                  VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
    VkAttachmentReference ar = {0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
    VkSubpassDescription sd2 = {.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS,
                                .colorAttachmentCount = 1, .pColorAttachments = &ar};
    VkRenderPassCreateInfo rpci2 = {.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
                                    .attachmentCount = 1, .pAttachments = &ad,
                                    .subpassCount = 1, .pSubpasses = &sd2};
    VKCHECK(vkCreateRenderPass(C.dev, &rpci2, NULL, &e->rp_rast));
    VkFramebufferCreateInfo fci2 = {.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
                                    .renderPass = e->rp_rast, .attachmentCount = 1,
                                    .pAttachments = &e->rt.v, .width = 16, .height = 16, .layers = 1};
    VKCHECK(vkCreateFramebuffer(C.dev, &fci2, NULL, &e->fb_rast));
    VkDescriptorType t[] = {VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER};
    e->dsl = dsl_new(2, t, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_TESSELLATION_EVALUATION_BIT);
    e->pl = pl_new(e->dsl, 4,
                   VK_SHADER_STAGE_TESSELLATION_CONTROL_BIT |
                       VK_SHADER_STAGE_TESSELLATION_EVALUATION_BIT);
    e->vdata = buf_new(32 * PATCHES * 4);
    for (uint32_t v = 0; v < 32 * PATCHES; v++) ((uint32_t *)e->vdata.p)[v] = vdata_at(v);
    e->out = buf_new((size_t)NIN * PATCHES * GRID * 4);
    Buf *bufs[] = {&e->vdata, &e->out};
    e->ds = ds_new(e->dsl, 2, t, bufs);
}

void test_tess(void)
{
    if (!C.f2.features.tessellationShader || !C.f2.features.vertexPipelineStoresAndAtomics) {
        skip("tess", "tessellationShader / vertexPipelineStoresAndAtomics missing");
        return;
    }
    bool dyn_ok = C.has_eds2 && C.eds2.extendedDynamicState2PatchControlPoints;
    if (!dyn_ok) skip("tess-dynamic", "extendedDynamicState2PatchControlPoints not exposed");

    TessEnv e;
    tess_env(&e);
    const size_t region = (size_t)PATCHES * GRID;
    int configs[4][3] = {{0}}, failed[4][3] = {{0}};

    for (int oi = 0; oi < NOUT; oi++) {
        int out = OUTS[oi];
        for (int ex = 0; ex <= (out >= 16 ? 4 : 0); ex += 4) {
            char *tcss = tcs_src(out, ex, false);
            VkShaderModule tcs = shader("tesc", tcss);
            free(tcss);
            for (int dom = 0; dom < 3; dom++) {
                char *tess = tes_src(out, ex, dom, false);
                VkShaderModule tes = shader("tese", tess);
                free(tess);

                // static: one pipeline per input count; one instance, then three (the CTS hang
                // that found 0009, misc_draw.triangles_instances, is instanced). Instances repeat
                // the same patches, so they write the same values.
                for (int ii = 0; ii < NIN; ii++) {
                    int in = INS[ii];
                    for (int m = 0; m < 4; m += m ? 1 : 2) { // 0 static, 2 instanced, 3 rasterized+instanced
                        bool rast = m == 3;
                        if (!wanted(strfmt("tess-%s in=%d out=%d ex=%d %s", MODE[m], in, out, ex,
                                           DOMAINS[dom])))
                            continue;
                        VkPipeline p = tess_pipe(&e, tcs, tes, in, false, rast);
                        memset(e.out.p, 0xFF, e.out.n);
                        cb_begin();
                        begin_rp(&e, p, rast);
                        record_draw(&e, p, in, 0, false, m ? 3 : 1);
                        vkCmdEndRenderPass(C.cb);
                        cb_submit_wait();
                        char *name = strfmt("tess-%s in=%d out=%d ex=%d %s", MODE[m], in, out, ex,
                                            DOMAINS[dom]);
                        configs[m][dom]++;
                        if (check_region(name, e.out.p, in, out, ex, dom)) failed[m][dom]++;
                        free(name);
                        vkDestroyPipeline(C.dev, p, NULL);
                    }
                }

                // dynamic: one pipeline, every input count back to back in one render pass
                if (!dyn_ok || !wanted(strfmt("tess-dynamic out=%d ex=%d %s", out, ex, DOMAINS[dom])))
                    continue;
                VkPipeline p = tess_pipe(&e, tcs, tes, 0, true, false);
                memset(e.out.p, 0xFF, e.out.n);
                cb_begin();
                begin_rp(&e, p, false);
                for (int ii = 0; ii < NIN; ii++) record_draw(&e, p, INS[ii], ii * region, true, 1);
                vkCmdEndRenderPass(C.cb);
                cb_submit_wait();
                for (int ii = 0; ii < NIN; ii++) {
                    char *name =
                        strfmt("tess-dynamic in=%d out=%d ex=%d %s", INS[ii], out, ex, DOMAINS[dom]);
                    configs[1][dom]++;
                    if (check_region(name, (uint32_t *)e.out.p + ii * region, INS[ii], out, ex, dom))
                        failed[1][dom]++;
                    free(name);
                }
                vkDestroyPipeline(C.dev, p, NULL);
            }
        }
    }
    for (int m = 0; m < 4; m++)
        for (int dom = 0; dom < 3; dom++) {
            if (!configs[m][dom]) continue;
            char *name = strfmt("tess-%s-%s", MODE[m], DOMAINS[dom]);
            if (failed[m][dom])
                fail(name, "%d/%d configs wrong", failed[m][dom], configs[m][dom]);
            else
                pass(name, "%d configs (in 1..32 x out 1..32, %u patches)", configs[m][dom], PATCHES);
            free(name);
        }
}
