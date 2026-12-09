// mesasynth -- 0020 (ir3: allow const src1/src3 for dp2acc/dp4acc on a7xx gen2).
//
// ir3 used to refuse a const-file operand anywhere in dp2acc / dp4acc, so a packed int8 dot product
// whose weights or bias are uniform first got a mov into a register. 0020 lets src1 (the first
// packed vector) and src3 (the accumulator) read the const file where has_dp4acc_const_src is set
// (a7xx gen2: A740), never src2 and never relative (a0.x) addressing.
//
//   dot       every packed 4x8 op ir3 emits as dp*acc (udot, sudot, sdot; plain, + c, AccSat), with
//             each operand from a register, a uniform at a fixed index (const file) or a uniform at
//             a per-invocation index (relative), in every placement. Output checked exactly against
//             a CPU model on edge-heavy inputs. From the pipeline's own disassembly: how many dp*acc
//             read a const per variant, and that none reads one as src2 or relatively.
//   dot-perf  GPU time of an int8 dot loop with uniform weights and bias (the FSR 4 int8 shape),
//             plus its instruction and register counts.
#define _GNU_SOURCE
#include "synth.h"

#include <ctype.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { OP_UDOT, OP_SUDOT, OP_SDOT, NOP_ };
enum { F_PLAIN, F_ADD, F_SAT, NFORM };
static const char *OPNAME[NOP_] = {"udot", "sudot", "sdot"};
static const char *FORMNAME[NFORM] = {"plain", "add", "sat"};
// GLSL operand types per op: a, b, c and the result.
static const char *TA[NOP_] = {"uint", "int", "int"};
static const char *TB[NOP_] = {"uint", "uint", "int"};

// Placements: one letter per operand a, b, c. r = register (an SSBO value per invocation),
// c = uniform at a fixed index (ir3 puts it in the const file), x = uniform at a per-invocation
// index (relative const access, or a load).
static const char *PLACE3[] = {"rrr", "crr", "rrc", "crc", "rcr", "rcc", "ccc", "xrr", "rrx", "xrx"};
static const char *PLACE2[] = {"rr", "cr", "rc", "cc", "xr"};

#define TERMS 16      // dot products per invocation, each from its own uniform slot
#define GROUPS 64     // x 64 invocations
#define UNIFORMS 64   // uvec4 slots in the UBO: .x = a, .y = b, .z = c

static uint32_t hash32(uint32_t x)
{
    x ^= x >> 16;
    x *= 0x7feb352du;
    x ^= x >> 15;
    x *= 0x846ca68bu;
    x ^= x >> 16;
    return x;
}

// Packed vectors and accumulators that sit on the edges: most negative / positive bytes, all ones,
// and accumulators a dot product of +-65025 per lane pushes over INT_MAX / under INT_MIN / UINT_MAX.
static uint32_t edge_vec(uint32_t h)
{
    static const uint32_t v[] = {0x80808080u, 0x7f7f7f7fu, 0xffffffffu, 0x00000000u,
                                 0x01010101u, 0x80ff7f00u, 0x7f80ff01u, 0xff7f8001u};
    return v[h % 8];
}

static uint32_t edge_acc(uint32_t h)
{
    static const uint32_t v[] = {0x7fffffffu, 0x80000000u, 0xffffffffu, 0x00000000u,
                                 0x7ffc0000u, 0x80040000u, 0xfffc0000u, 0x00000001u};
    return v[h % 8];
}

static uint32_t gen(uint32_t seed, bool acc)
{
    uint32_t h = hash32(seed);
    if ((h & 3) == 0) return acc ? edge_acc(h >> 2) : edge_vec(h >> 2);
    return hash32(h ^ 0x9e3779b9u);
}

static uint32_t ref(int op, int form, uint32_t a, uint32_t b, uint32_t c)
{
    int64_t dot = 0;
    for (int k = 0; k < 4; k++) {
        int32_t ak = (a >> (8 * k)) & 0xff, bk = (b >> (8 * k)) & 0xff;
        if (op != OP_UDOT) ak = (int8_t)ak;
        if (op == OP_SDOT) bk = (int8_t)bk;
        dot += (int64_t)ak * bk;
    }
    if (form == F_PLAIN) return (uint32_t)dot;
    if (form == F_ADD) return (uint32_t)dot + c;
    if (op == OP_UDOT) {
        uint64_t s = (uint64_t)dot + c;
        return s > UINT32_MAX ? UINT32_MAX : (uint32_t)s;
    }
    int64_t s = dot + (int32_t)c;
    return (uint32_t)(int32_t)(s > INT32_MAX ? INT32_MAX : s < INT32_MIN ? INT32_MIN : s);
}

// GLSL for operand k (0 a, 1 b, 2 c) of term j, placed as p, as a uint.
static char *operand(char p, int j, int k)
{
    static const char comp[] = "xyz";
    switch (p) {
    case 'c': return strfmt("w[%d].%c", j, comp[k]);
    case 'x': return strfmt("w[(d + %du) & %du].%c", j, UNIFORMS - 1, comp[k]);
    default: return strfmt("v[(i * %du + %du) * 3u + %du]", TERMS, j, k);
    }
}

static char *dot_source(int op, int form, const char *place)
{
    Str s = {0};
    str_add(&s, "#version 450\n#extension GL_EXT_integer_dot_product : require\n"
                "layout(local_size_x = 64) in;\n"
                "layout(std430, binding = 0) readonly buffer In { uint v[]; };\n"
                "layout(std430, binding = 1) writeonly buffer Out { uint o[]; };\n"
                "layout(std140, binding = 2) uniform U { uvec4 w[%d]; };\n"
                "layout(std430, binding = 3) readonly buffer Idx { uint idx[]; };\n"
                "void main() {\n"
                "    uint i = gl_GlobalInvocationID.x;\n"
                "    uint d = idx[i];\n",
            UNIFORMS);
    for (int j = 0; j < TERMS; j++) {
        char *a = operand(place[0], j, 0), *b = operand(place[1], j, 1);
        char *c = form == F_PLAIN ? strdup("0u") : operand(place[2], j, 2);
        const char *tc = TA[op]; // the accumulator has the result type: uint for udot, else int
        if (form == F_PLAIN)
            str_add(&s, "    o[i * %du + %du] = uint(dotPacked4x8EXT(%s(%s), %s(%s)));\n", TERMS, j,
                    TA[op], a, TB[op], b);
        else if (form == F_ADD)
            str_add(&s, "    o[i * %du + %du] = uint(dotPacked4x8EXT(%s(%s), %s(%s)) + %s(%s));\n",
                    TERMS, j, TA[op], a, TB[op], b, tc, c);
        else
            str_add(&s, "    o[i * %du + %du] = uint(dotPacked4x8AccSatEXT(%s(%s), %s(%s), %s(%s)));\n",
                    TERMS, j, TA[op], a, TB[op], b, tc, c);
        free(a);
        free(b);
        free(c);
    }
    str_add(&s, "}\n");
    return s.s;
}

// ---- disassembly -----------------------------------------------------------------------------------
typedef struct {
    int dp;        // dp2acc / dp4acc instructions
    int const_src; // ... of them reading at least one operand from the const file
    int bad_src2;  // ... reading src2 from the const file (never allowed)
    int bad_rel;   // ... reading a const relatively (0020 does not allow it)
    int inst, mov, regs, constlen;
    bool have_ir, have_stats;
} Asm;

static bool is_const_operand(const char *op)
{
    while (*op == ' ' || *op == '(') { // (r), (neg), (sat) prefixes
        if (*op == '(') {
            const char *e = strchr(op, ')');
            if (!e) break;
            op = e + 1;
        } else {
            op++;
        }
    }
    return op[0] == 'c' && (isdigit((unsigned char)op[1]) || op[1] == '<');
}

static void scan_line(Asm *a, const char *line)
{
    const char *m = strstr(line, "dp4acc");
    if (!m) m = strstr(line, "dp2acc");
    if (!m) return;
    a->dp++;
    const char *ops = strchr(m, ' ');
    if (!ops) return;
    // dst, src1, src2, src3
    char buf[256];
    snprintf(buf, sizeof(buf), "%s", ops);
    char *f[4] = {0};
    int n = 0;
    char *save = NULL;
    for (char *t = strtok_r(buf, ",", &save); t && n < 4; t = strtok_r(NULL, ",", &save)) f[n++] = t;
    if (n < 4) return;
    bool any = false;
    for (int k = 1; k < 4; k++) {
        if (!is_const_operand(f[k])) continue;
        any = true;
        if (k == 2) a->bad_src2++;
        if (strchr(f[k], '<') || strstr(f[k], "a0.")) a->bad_rel++;
    }
    if (any) a->const_src++;
}

// MESASYNTH_DUMP=<dir> also writes each variant's IR3 assembly to <dir>/<name>.txt.
static Asm disasm(VkPipeline p, const char *name)
{
    Asm a = {0};
    if (!C.has_exec_props) return a;
    VkPipelineExecutableInfoKHR ei = {.sType = VK_STRUCTURE_TYPE_PIPELINE_EXECUTABLE_INFO_KHR,
                                      .pipeline = p, .executableIndex = 0};
    uint32_t n = 0;
    VKCHECK(vkGetPipelineExecutableInternalRepresentationsKHR(C.dev, &ei, &n, NULL));
    VkPipelineExecutableInternalRepresentationKHR *r = calloc(n, sizeof(*r));
    for (uint32_t i = 0; i < n; i++)
        r[i].sType = VK_STRUCTURE_TYPE_PIPELINE_EXECUTABLE_INTERNAL_REPRESENTATION_KHR;
    VKCHECK(vkGetPipelineExecutableInternalRepresentationsKHR(C.dev, &ei, &n, r));
    for (uint32_t i = 0; i < n; i++) {
        if (!r[i].isText || !strstr(r[i].name, "IR3 Assembly")) continue;
        // r[i].dataSize came back from the call above; entries left at pData = NULL only report it.
        char *text = calloc(1, r[i].dataSize + 1);
        r[i].pData = text;
        VkResult res = vkGetPipelineExecutableInternalRepresentationsKHR(C.dev, &ei, &n, r);
        if (res != VK_SUCCESS && res != VK_INCOMPLETE) die("internal representations -> %d", res);
        a.have_ir = true;
        const char *dir = getenv("MESASYNTH_DUMP");
        if (dir) {
            char *path = strfmt("%s/%s.txt", dir, name);
            FILE *f = fopen(path, "w");
            if (f) {
                fputs(text, f);
                fclose(f);
            }
            free(path);
        }
        char *save = NULL;
        for (char *line = strtok_r(text, "\n", &save); line; line = strtok_r(NULL, "\n", &save))
            scan_line(&a, line);
        free(text);
        break;
    }
    free(r);

    VKCHECK(vkGetPipelineExecutableStatisticsKHR(C.dev, &ei, &n, NULL));
    VkPipelineExecutableStatisticKHR *st = calloc(n, sizeof(*st));
    for (uint32_t i = 0; i < n; i++) st[i].sType = VK_STRUCTURE_TYPE_PIPELINE_EXECUTABLE_STATISTIC_KHR;
    VKCHECK(vkGetPipelineExecutableStatisticsKHR(C.dev, &ei, &n, st));
    for (uint32_t i = 0; i < n; i++) {
        int v = (int)st[i].value.u64;
        if (!strcmp(st[i].name, "Instruction Count")) a.inst = v;
        else if (!strcmp(st[i].name, "MOV Count")) a.mov = v;
        else if (!strcmp(st[i].name, "Registers used")) a.regs = v;
        else if (!strcmp(st[i].name, "Const file size")) a.constlen = v;
    }
    a.have_stats = n > 0;
    free(st);
    return a;
}

static VkPipeline dot_pipe(VkPipelineLayout pl, VkShaderModule m)
{
    VkComputePipelineCreateInfo ci = {
        .sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
        .flags = C.has_exec_props ? VK_PIPELINE_CREATE_CAPTURE_INTERNAL_REPRESENTATIONS_BIT_KHR |
                                        VK_PIPELINE_CREATE_CAPTURE_STATISTICS_BIT_KHR
                                  : 0,
        .stage = {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
                  .stage = VK_SHADER_STAGE_COMPUTE_BIT, .module = m, .pName = "main"},
        .layout = pl};
    VkPipeline p;
    VKCHECK(vkCreateComputePipelines(C.dev, VK_NULL_HANDLE, 1, &ci, NULL, &p));
    return p;
}

static bool need_dot(const char *name)
{
    if (!C.f13.shaderIntegerDotProduct) {
        skip(name, "shaderIntegerDotProduct not exposed");
        return false;
    }
    if (!C.has_exec_props) info("%s: no VK_KHR_pipeline_executable_properties, no disassembly", name);
    return true;
}

static const VkDescriptorType DOT_TYPES[4] = {
    VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
    VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER};

void test_dot(void)
{
    if (!need_dot("dot")) return;
    const uint32_t inv = GROUPS * 64, terms = inv * TERMS;
    Buf in = buf_new((VkDeviceSize)terms * 3 * 4), out = buf_new((VkDeviceSize)terms * 4);
    Buf ubo = buf_new(UNIFORMS * 16), idx = buf_new(inv * 4);
    uint32_t *v = in.p, *w = ubo.p, *ix = idx.p;
    for (uint32_t t = 0; t < terms; t++)
        for (int k = 0; k < 3; k++) v[t * 3 + k] = gen(t * 3 + k, k == 2);
    for (int u = 0; u < UNIFORMS; u++)
        for (int k = 0; k < 4; k++) w[u * 4 + k] = gen(0x40000000u + u * 4 + k, k == 2);
    for (uint32_t i = 0; i < inv; i++) ix[i] = hash32(i ^ 0x5bd1e995u) % UNIFORMS;

    VkDescriptorSetLayout dsl = dsl_new(4, DOT_TYPES, VK_SHADER_STAGE_COMPUTE_BIT);
    VkPipelineLayout pl = pl_new(dsl, 0, 0);
    Buf *bufs[4] = {&in, &out, &ubo, &idx};
    VkDescriptorSet ds = ds_new(dsl, 4, DOT_TYPES, bufs);

    int variants = 0, bad_variants = 0, const_hits = 0, illegal = 0;
    for (int op = 0; op < NOP_; op++)
        for (int form = 0; form < NFORM; form++) {
            int np = form == F_PLAIN ? 5 : 10;
            for (int pi = 0; pi < np; pi++) {
                const char *place = form == F_PLAIN ? PLACE2[pi] : PLACE3[pi];
                char *src = dot_source(op, form, place);
                VkPipeline p = dot_pipe(pl, shader("comp", src));
                free(src);
                char *name = strfmt("dot-%s-%s-%s", OPNAME[op], FORMNAME[form], place);
                Asm a = disasm(p, name);

                memset(out.p, 0xcd, out.n);
                cb_begin();
                vkCmdBindPipeline(C.cb, VK_PIPELINE_BIND_POINT_COMPUTE, p);
                vkCmdBindDescriptorSets(C.cb, VK_PIPELINE_BIND_POINT_COMPUTE, pl, 0, 1, &ds, 0, NULL);
                vkCmdDispatch(C.cb, GROUPS, 1, 1);
                cb_submit_wait();

                uint32_t bad = 0, first = UINT32_MAX;
                const uint32_t *o = out.p;
                for (uint32_t i = 0; i < inv; i++)
                    for (int j = 0; j < TERMS; j++) {
                        uint32_t t = i * TERMS + j, opv[3];
                        for (int k = 0; k < 3; k++) {
                            char pk = k < (int)strlen(place) ? place[k] : 'r';
                            opv[k] = pk == 'c'   ? w[j * 4 + k]
                                     : pk == 'x' ? w[((ix[i] + j) & (UNIFORMS - 1)) * 4 + k]
                                                 : v[t * 3 + k];
                        }
                        uint32_t want = ref(op, form, opv[0], opv[1], opv[2]);
                        if (o[t] != want) {
                            if (first == UINT32_MAX) {
                                first = t;
                                info("dot %s-%s-%s term %u: a=%08x b=%08x c=%08x got %08x want %08x",
                                     OPNAME[op], FORMNAME[form], place, t, opv[0], opv[1], opv[2], o[t], want);
                            }
                            bad++;
                        }
                    }
                if (a.have_ir)
                    info("%s: %d dp*acc, %d read a const, inst %d mov %d regs %d constlen %d", name,
                         a.dp, a.const_src, a.inst, a.mov, a.regs, a.constlen);
                if (bad) {
                    fail(name, "%u of %u wrong", bad, terms);
                    bad_variants++;
                }
                if (a.bad_src2 || a.bad_rel) {
                    fail(name, "dp*acc with a const src2 (%d) or a relative const (%d)", a.bad_src2, a.bad_rel);
                    illegal++;
                }
                const_hits += a.const_src;
                variants++;
                free(name);
                vkDestroyPipeline(C.dev, p, NULL);
            }
        }
    if (!bad_variants && !illegal)
        pass("dot", "%d variants x %u terms exact; %d dp*acc read a const operand, none as src2 or relatively",
             variants, terms, const_hits);
    metric("dot-const-operands", const_hits, "instructions");
    vkDestroyPipelineLayout(C.dev, pl, NULL);
    vkDestroyDescriptorSetLayout(C.dev, dsl, NULL);
    buf_free(&in);
    buf_free(&out);
    buf_free(&ubo);
    buf_free(&idx);
}

// ---- dot-perf --------------------------------------------------------------------------------------
// One int8 "layer" per round: 16 packed activations in registers, 64 weights and 4 biases uniform,
// so every dp4acc has a uniform src1 and the first of each output a uniform src3. The activations
// are rewritten from the outputs each round, so nothing can be hoisted out of the loop.
#define PERF_ROUNDS 1536 // about 10 ms on an A740 at 680 MHz; MESASYNTH_DOT_ROUNDS overrides
#define PERF_GROUPS 1024
#define PERF_REPS 15

static const char *PERF_CS =
    "#version 450\n#extension GL_EXT_integer_dot_product : require\n"
    "layout(local_size_x = 64) in;\n"
    "layout(std430, binding = 0) readonly buffer In { uint v[]; };\n"
    "layout(std430, binding = 1) writeonly buffer Out { uint o[]; };\n"
    "layout(std140, binding = 2) uniform U { uvec4 w[16]; ivec4 bias; };\n"
    "layout(std430, binding = 3) readonly buffer Idx { uint idx[]; };\n"
    "layout(push_constant) uniform PC { uint rounds; } pc;\n"
    "void main() {\n"
    "    uint i = gl_GlobalInvocationID.x;\n"
    "    uint x[16];\n"
    "    for (int k = 0; k < 16; k++) x[k] = v[(i * 16u + uint(k)) & 0xffffu];\n"
    "    for (uint r = 0u; r < pc.rounds; r++) {\n"
    "        int acc[4];\n"
    "        for (int n = 0; n < 4; n++) {\n"
    "            acc[n] = bias[n];\n"
    "            for (int k = 0; k < 16; k++)\n"
    "                acc[n] = dotPacked4x8AccSatEXT(int(w[k][n]), x[k], acc[n]);\n"
    "        }\n"
    "        for (int k = 0; k < 16; k++) x[k] = (x[k] >> 7) ^ uint(acc[k & 3]);\n"
    "    }\n"
    "    uint h = 0u;\n"
    "    for (int k = 0; k < 16; k++) h = h * 31u + x[k];\n"
    "    o[i] = h;\n"
    "}\n";

static int cmp_double(const void *a, const void *b)
{
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}

void test_dot_perf(void)
{
    if (!need_dot("dot-perf")) return;
    const uint32_t inv = PERF_GROUPS * 64;
    Buf in = buf_new(65536 * 4), out = buf_new(inv * 4), ubo = buf_new(17 * 16), idx = buf_new(4);
    for (uint32_t t = 0; t < 65536; t++) ((uint32_t *)in.p)[t] = hash32(t);
    for (int u = 0; u < 17 * 4; u++) ((uint32_t *)ubo.p)[u] = hash32(0x1234567u + u);
    for (int n = 0; n < 4; n++) ((int32_t *)ubo.p)[64 + n] = (int32_t)(hash32(n) % 2001) - 1000;

    VkDescriptorSetLayout dsl = dsl_new(4, DOT_TYPES, VK_SHADER_STAGE_COMPUTE_BIT);
    VkPipelineLayout pl = pl_new(dsl, 4, VK_SHADER_STAGE_COMPUTE_BIT);
    Buf *bufs[4] = {&in, &out, &ubo, &idx};
    VkDescriptorSet ds = ds_new(dsl, 4, DOT_TYPES, bufs);
    VkPipeline p = dot_pipe(pl, shader("comp", PERF_CS));
    Asm a = disasm(p, "dot-perf");
    if (a.have_ir)
        info("dot-perf: %d dp*acc, %d read a const, inst %d mov %d regs %d constlen %d", a.dp,
             a.const_src, a.inst, a.mov, a.regs, a.constlen);

    VkQueryPoolCreateInfo qci = {.sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
                                 .queryType = VK_QUERY_TYPE_TIMESTAMP, .queryCount = 2};
    VkQueryPool qp;
    VKCHECK(vkCreateQueryPool(C.dev, &qci, NULL, &qp));
    double ms[PERF_REPS];
    const char *re = getenv("MESASYNTH_DOT_ROUNDS");
    uint32_t rounds = re && atoi(re) > 0 ? (uint32_t)atoi(re) : PERF_ROUNDS, first_hash = 0;
    for (int rep = 0; rep < PERF_REPS; rep++) {
        cb_begin();
        vkCmdResetQueryPool(C.cb, qp, 0, 2);
        vkCmdBindPipeline(C.cb, VK_PIPELINE_BIND_POINT_COMPUTE, p);
        vkCmdBindDescriptorSets(C.cb, VK_PIPELINE_BIND_POINT_COMPUTE, pl, 0, 1, &ds, 0, NULL);
        vkCmdPushConstants(C.cb, pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, 4, &rounds);
        vkCmdWriteTimestamp(C.cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, qp, 0);
        vkCmdDispatch(C.cb, PERF_GROUPS, 1, 1);
        vkCmdWriteTimestamp(C.cb, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, qp, 1);
        cb_submit_wait();
        uint64_t ts[2];
        VKCHECK(vkGetQueryPoolResults(C.dev, qp, 0, 2, sizeof(ts), ts, 8,
                                      VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WAIT_BIT));
        ms[rep] = (double)(ts[1] - ts[0]) * C.props.limits.timestampPeriod / 1e6;
        // A checksum of the outputs: both drivers must compute the same thing.
        uint32_t h = 0;
        for (uint32_t i = 0; i < inv; i++) h = h * 33u + ((uint32_t *)out.p)[i];
        if (rep == 0) first_hash = h;
        else if (h != first_hash) fail("dot-perf", "output changed between runs (%08x vs %08x)", h, first_hash);
    }
    qsort(ms, PERF_REPS, sizeof(double), cmp_double);
    info("dot-perf: %u invocations x %u rounds x 64 dp4acc, output hash %08x, min %.3f max %.3f ms",
         inv, rounds, first_hash, ms[0], ms[PERF_REPS - 1]);
    metric("dot-perf-ms", ms[PERF_REPS / 2], "ms");
    if (a.have_stats) {
        metric("dot-perf-inst", a.inst, "instructions");
        metric("dot-perf-regs", a.regs, "registers");
    }
    vkDestroyQueryPool(C.dev, qp, NULL);
    vkDestroyPipeline(C.dev, p, NULL);
    vkDestroyPipelineLayout(C.dev, pl, NULL);
    vkDestroyDescriptorSetLayout(C.dev, dsl, NULL);
    buf_free(&in);
    buf_free(&out);
    buf_free(&ubo);
    buf_free(&idx);
}
