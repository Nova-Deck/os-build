// mesasynth -- 0008 (tu: enable 8-bit storage on a6xx gen3).
//
// 0008 gives storage buffers a third, R8_UINT descriptor on GPUs without isam.v and switches the
// descriptor index math from a shift to a multiply by 3. What can go wrong: the wrong descriptor
// (a byte store landing as a dword, clobbering its neighbours), the wrong index for any binding
// after the first, a pool too small for the bigger descriptor. Each check below targets one of
// those, with several bindings so the index math is exercised past binding 0.
#include "synth.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void test_features(void)
{
    info("device %s (0x%04x), driver %s %s, api %u.%u.%u", C.props.deviceName, C.props.deviceID,
         C.driver.driverName, C.driver.driverInfo, VK_API_VERSION_MAJOR(C.props.apiVersion),
         VK_API_VERSION_MINOR(C.props.apiVersion), VK_API_VERSION_PATCH(C.props.apiVersion));
    info("storageBuffer8BitAccess=%u uniformAndStorageBuffer8BitAccess=%u storagePushConstant8=%u "
         "shaderInt8=%u storageBuffer16BitAccess=%u",
         C.f12.storageBuffer8BitAccess, C.f12.uniformAndStorageBuffer8BitAccess,
         C.f12.storagePushConstant8, C.f12.shaderInt8, C.f11.storageBuffer16BitAccess);
    info("tessellationShader=%u vertexPipelineStoresAndAtomics=%u patchControlPointsDynamic=%u "
         "maxTessellationPatchSize=%u",
         C.f2.features.tessellationShader, C.f2.features.vertexPipelineStoresAndAtomics,
         C.has_eds2 ? C.eds2.extendedDynamicState2PatchControlPoints : 0,
         C.props.limits.maxTessellationPatchSize);
    if (C.f12.storageBuffer8BitAccess)
        pass("features-8bit", "storageBuffer8BitAccess exposed (DXVK 3 can load)");
    else
        fail("features-8bit", "storageBuffer8BitAccess missing: DXVK 3 refuses this device");
}

// ---- helpers ----------------------------------------------------------------------------------------
static uint32_t hash32(uint32_t x)
{
    x ^= x >> 16;
    x *= 0x7feb352du;
    x ^= x >> 15;
    x *= 0x846ca68bu;
    x ^= x >> 16;
    return x;
}

static void fill_bytes(Buf *b, uint32_t seed)
{
    uint8_t *p = b->p;
    for (VkDeviceSize i = 0; i < b->n; i++) p[i] = (uint8_t)hash32((uint32_t)i * 2654435761u + seed);
}

// Compare and report; returns the mismatch count.
static size_t check_bytes(const char *name, const uint8_t *got, const uint8_t *want, size_t n)
{
    size_t bad = 0, first = SIZE_MAX;
    for (size_t i = 0; i < n; i++)
        if (got[i] != want[i]) {
            if (first == SIZE_MAX) first = i;
            bad++;
        }
    if (bad)
        fail(name, "%zu/%zu bytes wrong, first at %zu: got 0x%02x want 0x%02x", bad, n, first,
             got[first], want[first]);
    return bad;
}

typedef struct {
    VkDescriptorSetLayout dsl;
    VkPipelineLayout pl;
    VkPipeline p;
    VkDescriptorSet ds;
} CPipe;

static CPipe cpipe(const char *src, int n, const VkDescriptorType *types, Buf **bufs, uint32_t pc)
{
    CPipe c;
    c.dsl = dsl_new(n, types, VK_SHADER_STAGE_COMPUTE_BIT);
    c.pl = pl_new(c.dsl, pc, VK_SHADER_STAGE_COMPUTE_BIT);
    c.p = compute_pipe(c.pl, shader("comp", src), NULL);
    c.ds = ds_new(c.dsl, n, types, bufs);
    return c;
}

static void cpipe_run(CPipe *c, const void *pc, uint32_t pc_size, uint32_t groups)
{
    cb_begin();
    vkCmdBindPipeline(C.cb, VK_PIPELINE_BIND_POINT_COMPUTE, c->p);
    vkCmdBindDescriptorSets(C.cb, VK_PIPELINE_BIND_POINT_COMPUTE, c->pl, 0, 1, &c->ds, 0, NULL);
    if (pc_size) vkCmdPushConstants(C.cb, c->pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, pc_size, pc);
    vkCmdDispatch(C.cb, groups, 1, 1);
    cb_submit_wait();
}

static void cpipe_free(CPipe *c)
{
    vkDestroyPipeline(C.dev, c->p, NULL);
    vkDestroyPipelineLayout(C.dev, c->pl, NULL);
    vkFreeDescriptorSets(C.dev, C.dpool, 1, &c->ds);
    vkDestroyDescriptorSetLayout(C.dev, c->dsl, NULL);
}

static const VkDescriptorType SSBO = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
static const VkDescriptorType UBO = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;

// ---- arithmetic over 8-bit inputs from SSBO, UBO and push constants ---------------------------------
static void int8_arith(bool ubo8, bool pc8)
{
    const uint32_t N = 1u << 20;
    Str s = {0};
    str_add(&s, "#version 450\n#extension GL_EXT_shader_8bit_storage : require\n"
                "layout(local_size_x = 64) in;\n"
                "layout(std430, binding = 0) readonly buffer A { uint8_t a[]; };\n"
                "layout(std430, binding = 1) readonly buffer B { int8_t b[]; };\n"
                "layout(std430, binding = 2) writeonly buffer O { uint8_t o[]; };\n"
                "layout(std140, binding = 3) uniform K { %s k[16]; };\n",
            ubo8 ? "u8vec4" : "uvec4");
    if (pc8)
        str_add(&s, "layout(push_constant) uniform PC { uint8_t p0; int8_t s0; uint8_t p2; "
                    "uint8_t p3; uint n; } pc;\n");
    else
        str_add(&s, "layout(push_constant) uniform PC { uint p0; int s0; uint p2; uint p3; uint n; } pc;\n");
    str_add(&s, "void main() {\n"
                "  uint i = gl_GlobalInvocationID.x;\n"
                "  if (i >= pc.n) return;\n"
                "  uint v = uint(a[i]) * 3u + uint(int(b[i]) + 128);\n"
                "  v += uint(k[i & 15u].y) * 5u + uint(k[i & 15u].w);\n"
                "  v += uint(pc.p0) * (i & 7u) + uint(int(pc.s0) + 128) + uint(pc.p3);\n"
                "  o[i] = uint8_t(v);\n"
                "}\n");

    Buf a = buf_new(N), b = buf_new(N), o = buf_new(N), k = buf_new(16 * 16);
    fill_bytes(&a, 1);
    fill_bytes(&b, 2);
    memset(o.p, 0, N);
    // std140 array: 16-byte stride for both u8vec4 and uvec4.
    uint8_t kv[16][4];
    for (int j = 0; j < 16; j++)
        for (int c = 0; c < 4; c++) {
            kv[j][c] = (uint8_t)hash32(j * 4 + c + 77);
            if (ubo8)
                ((uint8_t *)k.p)[j * 16 + c] = kv[j][c];
            else
                ((uint32_t *)k.p)[j * 4 + c] = kv[j][c];
        }
    uint8_t p0 = 0xC3, p3 = 0x5A;
    int8_t s0 = -77;
    uint32_t pcw[5];
    uint32_t pc_size;
    if (pc8) {
        uint8_t *pb = (uint8_t *)pcw;
        pb[0] = p0;
        pb[1] = (uint8_t)s0;
        pb[2] = 0x11;
        pb[3] = p3;
        pcw[1] = N;
        pc_size = 8;
    } else {
        pcw[0] = p0;
        pcw[1] = (uint32_t)(int32_t)s0;
        pcw[2] = 0x11;
        pcw[3] = p3;
        pcw[4] = N;
        pc_size = 20;
    }

    VkDescriptorType t[] = {SSBO, SSBO, SSBO, UBO};
    Buf *bufs[] = {&a, &b, &o, &k};
    CPipe c = cpipe(s.s, 4, t, bufs, pc_size);
    cpipe_run(&c, pcw, pc_size, N / 64);

    uint8_t *want = malloc(N);
    const uint8_t *pa = a.p;
    const int8_t *pbb = b.p;
    for (uint32_t i = 0; i < N; i++) {
        uint32_t v = pa[i] * 3u + (uint32_t)(pbb[i] + 128);
        v += kv[i & 15][1] * 5u + kv[i & 15][3];
        v += p0 * (i & 7u) + (uint32_t)(s0 + 128) + p3;
        want[i] = (uint8_t)v;
    }
    char *name = strfmt("int8-arith%s%s", ubo8 ? "-ubo8" : "", pc8 ? "-pc8" : "");
    if (!check_bytes(name, o.p, want, N)) pass(name, "%u bytes", N);
    free(name);
    free(want);
    free(s.s);
    cpipe_free(&c);
    buf_free(&a);
    buf_free(&b);
    buf_free(&o);
    buf_free(&k);
}

// ---- byte stores scattered so neighbours in one dword come from far-apart invocations ---------------
static void int8_scatter(void)
{
    const uint32_t N = 1u << 22;
    const char *src =
        "#version 450\n#extension GL_EXT_shader_8bit_storage : require\n"
        "layout(local_size_x = 64) in;\n"
        "layout(std430, binding = 0) readonly buffer Pad { uint pad[]; };\n"
        "layout(std430, binding = 1) writeonly buffer O { uint8_t o[]; };\n"
        "layout(push_constant) uniform PC { uint n; } pc;\n"
        "void main() {\n"
        "  uint i = gl_GlobalInvocationID.x;\n"
        "  o[(i * 2654435761u) & (pc.n - 1u)] = uint8_t(i * 7u + 3u + pad[0]);\n"
        "}\n";
    Buf pad = buf_new(16), o = buf_new(N);
    memset(pad.p, 0, 16);
    VkDescriptorType t[] = {SSBO, SSBO};
    Buf *bufs[] = {&pad, &o};
    CPipe c = cpipe(src, 2, t, bufs, 4);
    uint8_t *want = malloc(N);
    for (uint32_t i = 0; i < N; i++) want[(i * 2654435761u) & (N - 1)] = (uint8_t)(i * 7u + 3u);
    size_t bad = 0;
    for (int rep = 0; rep < 4; rep++) {
        memset(o.p, 0xEE, N);
        cpipe_run(&c, &N, 4, N / 64);
        bad += check_bytes("int8-scatter", o.p, want, N);
    }
    if (!bad) pass("int8-scatter", "4 x %u bytes, adjacent bytes from distant invocations", N);
    free(want);
    cpipe_free(&c);
    buf_free(&pad);
    buf_free(&o);
}

// ---- every third byte written: the two between must survive ----------------------------------------
static void int8_sparse(void)
{
    const uint32_t N = 3u << 20;
    const char *src =
        "#version 450\n#extension GL_EXT_shader_8bit_storage : require\n"
        "layout(local_size_x = 64) in;\n"
        "layout(std430, binding = 0) readonly buffer Pad { uint pad[]; };\n"
        "layout(std430, binding = 1) readonly buffer Pad2 { uint pad2[]; };\n"
        "layout(std430, binding = 2) buffer O { uint8_t o[]; };\n"
        "void main() {\n"
        "  uint i = gl_GlobalInvocationID.x;\n"
        "  o[3u * i + 1u] = uint8_t((i ^ (i >> 8)) + pad[0] + pad2[0]);\n"
        "}\n";
    Buf pad = buf_new(16), pad2 = buf_new(16), o = buf_new(N);
    memset(pad.p, 0, 16);
    memset(pad2.p, 0, 16);
    memset(o.p, 0xA5, N);
    VkDescriptorType t[] = {SSBO, SSBO, SSBO};
    Buf *bufs[] = {&pad, &pad2, &o};
    CPipe c = cpipe(src, 3, t, bufs, 0);
    cpipe_run(&c, NULL, 0, (N / 3) / 64);
    uint8_t *want = malloc(N);
    memset(want, 0xA5, N);
    for (uint32_t i = 0; i < N / 3; i++) want[3 * i + 1] = (uint8_t)(i ^ (i >> 8));
    if (!check_bytes("int8-sparse", o.p, want, N))
        pass("int8-sparse", "%u bytes, binding 2, neighbours of each byte store intact", N);
    free(want);
    cpipe_free(&c);
    buf_free(&pad);
    buf_free(&pad2);
    buf_free(&o);
}

// ---- std430 struct with 8-bit members at odd offsets ------------------------------------------------
// struct S { uint8_t a; uint b; uint8_t c; uint8_t d; u8vec3 e; }  ->  a@0 b@4 c@8 d@9 e@12, stride 16
static void int8_struct(void)
{
    const uint32_t M = 1u << 18;
    const char *src =
        "#version 450\n#extension GL_EXT_shader_8bit_storage : require\n"
        "layout(local_size_x = 64) in;\n"
        "struct S { uint8_t a; uint b; uint8_t c; uint8_t d; u8vec3 e; };\n"
        "layout(std430, binding = 0) readonly buffer In { S s[]; };\n"
        "layout(std430, binding = 1) writeonly buffer Out { S t[]; };\n"
        "void main() {\n"
        "  uint i = gl_GlobalInvocationID.x;\n"
        "  t[i].a = uint8_t(uint(s[i].a) + uint(s[i].c));\n"
        "  t[i].b = s[i].b ^ (uint(s[i].d) << 8);\n"
        "  t[i].c = uint8_t(uint(s[i].e.x) ^ uint(s[i].e.z));\n"
        "  t[i].d = s[i].e.y;\n"
        "  t[i].e.x = s[i].a;\n"
        "  t[i].e.y = s[i].c;\n"
        "  t[i].e.z = s[i].d;\n"
        "}\n";
    Buf in = buf_new(M * 16), out = buf_new(M * 16);
    fill_bytes(&in, 9);
    memset(out.p, 0, M * 16);
    VkDescriptorType t[] = {SSBO, SSBO};
    Buf *bufs[] = {&in, &out};
    CPipe c = cpipe(src, 2, t, bufs, 0);
    cpipe_run(&c, NULL, 0, M / 64);
    uint8_t *want = calloc(M, 16);
    const uint8_t *si = in.p;
    for (uint32_t i = 0; i < M; i++) {
        const uint8_t *x = si + i * 16;
        uint8_t *y = want + i * 16;
        uint32_t b;
        memcpy(&b, x + 4, 4);
        y[0] = (uint8_t)(x[0] + x[8]);
        b ^= (uint32_t)x[9] << 8;
        memcpy(y + 4, &b, 4);
        y[8] = x[12] ^ x[14];
        y[9] = x[13];
        y[12] = x[0];
        y[13] = x[8];
        y[14] = x[9];
    }
    // Padding bytes are not ours to check: a struct store may legally write them.
    uint8_t *got = out.p;
    for (uint32_t i = 0; i < M; i++) {
        static const int pad_off[] = {1, 2, 3, 10, 11, 15};
        for (int j = 0; j < 6; j++) got[i * 16 + pad_off[j]] = want[i * 16 + pad_off[j]] = 0;
    }
    if (!check_bytes("int8-struct", got, want, (size_t)M * 16))
        pass("int8-struct", "%u structs, 8-bit members at offsets 0/8/9/12-14", M);
    free(want);
    cpipe_free(&c);
    buf_free(&in);
    buf_free(&out);
}

void test_int8(void)
{
    if (!C.f12.storageBuffer8BitAccess) {
        skip("int8", "storageBuffer8BitAccess not exposed");
        return;
    }
    int8_arith(false, false);
    if (C.f12.uniformAndStorageBuffer8BitAccess) int8_arith(true, false);
    else skip("int8-arith-ubo8", "uniformAndStorageBuffer8BitAccess not exposed");
    if (C.f12.storagePushConstant8) int8_arith(C.f12.uniformAndStorageBuffer8BitAccess, true);
    else skip("int8-arith-pc8", "storagePushConstant8 not exposed");
    int8_scatter();
    int8_sparse();
    int8_struct();
}
