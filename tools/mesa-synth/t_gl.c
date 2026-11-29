// mesasynth -- 0007 (freedreno/a6xx: demote UBWC images that shaders write).
//
// Before a7xx, a shader store into a UBWC image is slow, so 0007 decompresses such a texture the
// first time it is bound for writing. Decompressing a live texture is where it can go wrong: the
// rendered content must survive, and every view of the texture that was set up while it was UBWC
// (the FBO attachment, sampler views) must follow the new layout. So per format:
//   1. render a pattern into the texture through an FBO (this makes it UBWC and compressed)
//   2. compute: imageStore a second pattern into a checkerboard of 8x8 blocks   (the demotion)
//   3. read back through the FBO: the untouched blocks still show pattern 1
//   4. draw into one quadrant through the SAME FBO, read back
//   5. sample the texture with texelFetch into another target, read back
//   6. a second imageStore pass over the other blocks, read back
// plus a timing of the Megabonk-shaped store (a 16-layer RGBA16F array, a layer per thread) that
// motivated the patch. FD_MESA_DEBUG=perf prints the demotion itself; run.sh greps for it.
#define _GNU_SOURCE
#include "synth.h"
#include "tess.h"

#define EGL_EGL_PROTOTYPES 0
#define GL_GLES_PROTOTYPES 0
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl32.h>

#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define GL_FUNCS(X)                                                                                \
    X(PFNGLGENTEXTURESPROC, glGenTextures) X(PFNGLBINDTEXTUREPROC, glBindTexture)                  \
    X(PFNGLTEXSTORAGE2DPROC, glTexStorage2D) X(PFNGLTEXSTORAGE3DPROC, glTexStorage3D)              \
    X(PFNGLTEXPARAMETERIPROC, glTexParameteri) X(PFNGLDELETETEXTURESPROC, glDeleteTextures)        \
    X(PFNGLGENFRAMEBUFFERSPROC, glGenFramebuffers) X(PFNGLBINDFRAMEBUFFERPROC, glBindFramebuffer)  \
    X(PFNGLFRAMEBUFFERTEXTURE2DPROC, glFramebufferTexture2D)                                       \
    X(PFNGLFRAMEBUFFERTEXTURELAYERPROC, glFramebufferTextureLayer)                                 \
    X(PFNGLCHECKFRAMEBUFFERSTATUSPROC, glCheckFramebufferStatus)                                   \
    X(PFNGLDELETEFRAMEBUFFERSPROC, glDeleteFramebuffers) X(PFNGLVIEWPORTPROC, glViewport)          \
    X(PFNGLSCISSORPROC, glScissor) X(PFNGLENABLEPROC, glEnable) X(PFNGLDISABLEPROC, glDisable)     \
    X(PFNGLCREATESHADERPROC, glCreateShader) X(PFNGLSHADERSOURCEPROC, glShaderSource)              \
    X(PFNGLCOMPILESHADERPROC, glCompileShader) X(PFNGLGETSHADERIVPROC, glGetShaderiv)              \
    X(PFNGLGETSHADERINFOLOGPROC, glGetShaderInfoLog) X(PFNGLCREATEPROGRAMPROC, glCreateProgram)    \
    X(PFNGLATTACHSHADERPROC, glAttachShader) X(PFNGLLINKPROGRAMPROC, glLinkProgram)                \
    X(PFNGLGETPROGRAMIVPROC, glGetProgramiv) X(PFNGLGETPROGRAMINFOLOGPROC, glGetProgramInfoLog)    \
    X(PFNGLUSEPROGRAMPROC, glUseProgram) X(PFNGLDELETEPROGRAMPROC, glDeleteProgram)                \
    X(PFNGLDRAWARRAYSPROC, glDrawArrays) X(PFNGLGENVERTEXARRAYSPROC, glGenVertexArrays)            \
    X(PFNGLBINDVERTEXARRAYPROC, glBindVertexArray) X(PFNGLBINDIMAGETEXTUREPROC, glBindImageTexture) \
    X(PFNGLDISPATCHCOMPUTEPROC, glDispatchCompute) X(PFNGLMEMORYBARRIERPROC, glMemoryBarrier)      \
    X(PFNGLREADPIXELSPROC, glReadPixels) X(PFNGLFINISHPROC, glFinish) X(PFNGLGETERRORPROC, glGetError) \
    X(PFNGLUNIFORM1IPROC, glUniform1i) X(PFNGLGETUNIFORMLOCATIONPROC, glGetUniformLocation)        \
    X(PFNGLACTIVETEXTUREPROC, glActiveTexture) X(PFNGLGETSTRINGPROC, glGetString)                  \
    X(PFNGLPATCHPARAMETERIPROC, glPatchParameteri) X(PFNGLGENBUFFERSPROC, glGenBuffers)            \
    X(PFNGLBINDBUFFERPROC, glBindBuffer) X(PFNGLBUFFERDATAPROC, glBufferData)                      \
    X(PFNGLBUFFERSUBDATAPROC, glBufferSubData) X(PFNGLBINDBUFFERBASEPROC, glBindBufferBase)        \
    X(PFNGLMAPBUFFERRANGEPROC, glMapBufferRange) X(PFNGLUNMAPBUFFERPROC, glUnmapBuffer)            \
    X(PFNGLVERTEXATTRIBIPOINTERPROC, glVertexAttribIPointer)                                      \
    X(PFNGLENABLEVERTEXATTRIBARRAYPROC, glEnableVertexAttribArray)                                \
    X(PFNGLUNIFORM1UIPROC, glUniform1ui) X(PFNGLGETINTEGERVPROC, glGetIntegerv)                    \
    X(PFNGLDRAWARRAYSINSTANCEDPROC, glDrawArraysInstanced)

#define DECL_GL(t, n) static t n;
GL_FUNCS(DECL_GL)
#undef DECL_GL

#define SZ 512

static bool gl_init(void)
{
    static int state; // 0 not tried, 1 up, -1 unavailable
    if (state) return state > 0;
    state = -1;
    void *egl = dlopen("libEGL.so.1", RTLD_NOW);
    void *gles = dlopen("libGLESv2.so.2", RTLD_NOW);
    if (!egl || !gles) {
        skip("gl-ubwc", "libEGL/libGLESv2 not found");
        return false;
    }
    PFNEGLGETPROCADDRESSPROC gpa = (PFNEGLGETPROCADDRESSPROC)dlsym(egl, "eglGetProcAddress");
    PFNEGLGETPLATFORMDISPLAYEXTPROC getdpy =
        (PFNEGLGETPLATFORMDISPLAYEXTPROC)gpa("eglGetPlatformDisplayEXT");
    PFNEGLINITIALIZEPROC init = (PFNEGLINITIALIZEPROC)gpa("eglInitialize");
    PFNEGLBINDAPIPROC bindapi = (PFNEGLBINDAPIPROC)gpa("eglBindAPI");
    PFNEGLCHOOSECONFIGPROC choose = (PFNEGLCHOOSECONFIGPROC)gpa("eglChooseConfig");
    PFNEGLCREATECONTEXTPROC mkctx = (PFNEGLCREATECONTEXTPROC)gpa("eglCreateContext");
    PFNEGLMAKECURRENTPROC cur = (PFNEGLMAKECURRENTPROC)gpa("eglMakeCurrent");
    EGLDisplay dpy = getdpy(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, NULL);
    EGLint maj, min;
    if (!dpy || !init(dpy, &maj, &min)) die("EGL surfaceless init failed");
    bindapi(EGL_OPENGL_ES_API);
    EGLint cattr[] = {EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT, EGL_SURFACE_TYPE, 0, EGL_NONE};
    EGLConfig cfg;
    EGLint ncfg = 0;
    choose(dpy, cattr, &cfg, 1, &ncfg);
    EGLint xattr[] = {EGL_CONTEXT_MAJOR_VERSION, 3, EGL_CONTEXT_MINOR_VERSION, 2, EGL_NONE};
    EGLContext ctx = mkctx(dpy, ncfg ? cfg : NULL, EGL_NO_CONTEXT, xattr);
    if (ctx == EGL_NO_CONTEXT || !cur(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx))
        die("GLES 3.2 surfaceless context failed");
#define LOAD_GL(t, n)                                                                              \
    n = (t)dlsym(gles, #n);                                                                        \
    if (!n) n = (t)gpa(#n);                                                                        \
    if (!n) die("missing %s", #n);
    GL_FUNCS(LOAD_GL)
#undef LOAD_GL
    info("GL: %s / %s", (const char *)glGetString(GL_RENDERER), (const char *)glGetString(GL_VERSION));
    state = 1;
    return true;
}

static GLuint compile(GLenum type, const char *src)
{
    GLuint s = glCreateShader(type);
    glShaderSource(s, 1, &src, NULL);
    glCompileShader(s);
    GLint ok;
    glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[4096];
        glGetShaderInfoLog(s, sizeof(log), NULL, log);
        die("GLSL compile failed:\n%s\n%s", src, log);
    }
    return s;
}

static GLuint program_tess(const char *vs, const char *tcs, const char *tes, const char *fs,
                           const char *cs)
{
    GLuint p = glCreateProgram();
    if (vs) glAttachShader(p, compile(GL_VERTEX_SHADER, vs));
    if (tcs) glAttachShader(p, compile(GL_TESS_CONTROL_SHADER, tcs));
    if (tes) glAttachShader(p, compile(GL_TESS_EVALUATION_SHADER, tes));
    if (fs) glAttachShader(p, compile(GL_FRAGMENT_SHADER, fs));
    if (cs) glAttachShader(p, compile(GL_COMPUTE_SHADER, cs));
    glLinkProgram(p);
    GLint ok;
    glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) {
        char log[4096];
        glGetProgramInfoLog(p, sizeof(log), NULL, log);
        die("GL link failed: %s", log);
    }
    return p;
}

static GLuint program(const char *vs, const char *fs, const char *cs)
{
    return program_tess(vs, NULL, NULL, fs, cs);
}

// ---- formats ------------------------------------------------------------------------------------------
typedef struct {
    const char *name;  // image format qualifier
    GLenum internal;
    int kind;          // 0 unorm, 1 float, 2 uint
    int comps;
} Fmt;

static const Fmt FMTS[] = {
    {"rgba8", GL_RGBA8, 0, 4},     {"rgba16f", GL_RGBA16F, 1, 4}, {"r32f", GL_R32F, 1, 1},
    {"r32ui", GL_R32UI, 2, 1},     {"rgba8ui", GL_RGBA8UI, 2, 4},
};

// The three patterns as exact values per channel (representable in every format above).
static uint32_t pat(int which, int x, int y, int c)
{
    uint32_t v = which == 1 ? (uint32_t)(x * 7 + y * 3 + c * 61)
               : which == 2 ? (uint32_t)(x * 5 + y * 11 + c * 29 + 100)
                            : (uint32_t)(x * 3 + y * 13 + c * 17 + 50);
    return v & 255u; // 0..255: exact in unorm8 (as v/255), half, float and uint
}

static const char *pat_glsl(int which)
{
    return which == 1 ? "uvec4((p.x*7+p.y*3)&255, (p.x*7+p.y*3+61)&255, (p.x*7+p.y*3+122)&255, (p.x*7+p.y*3+183)&255)"
         : which == 2 ? "uvec4((p.x*5+p.y*11+100)&255, (p.x*5+p.y*11+129)&255, (p.x*5+p.y*11+158)&255, (p.x*5+p.y*11+187)&255)"
                      : "uvec4((p.x*3+p.y*13+50)&255, (p.x*3+p.y*13+67)&255, (p.x*3+p.y*13+84)&255, (p.x*3+p.y*13+101)&255)";
}

// GLSL expression turning the uvec4 `u` into what the format stores.
static const char *store_type(const Fmt *f) { return f->kind == 2 ? "uvec4" : "vec4"; }
static char *conv(const Fmt *f)
{
    return strdup(f->kind == 0 ? "vec4(u) / 255.0" : f->kind == 1 ? "vec4(u)" : "u");
}

static const char *VS_FULL =
    "#version 320 es\n"
    "void main() { vec2 p = vec2(float((gl_VertexID << 1) & 2), float(gl_VertexID & 2)) * 2.0 - 1.0;\n"
    "  gl_Position = vec4(p, 0.0, 1.0); }\n";

static GLuint draw_prog(const Fmt *f, int which)
{
    char *c = conv(f);
    char *fs = strfmt("#version 320 es\nprecision highp float; precision highp int;\n"
                      "layout(location = 0) out highp %s o;\n"
                      "void main() { ivec2 p = ivec2(gl_FragCoord.xy); uvec4 u = %s; o = %s; }\n",
                      store_type(f), pat_glsl(which), c);
    GLuint p = program(VS_FULL, fs, NULL);
    free(fs);
    free(c);
    return p;
}

static GLuint store_prog(const Fmt *f, int which, int parity)
{
    char *c = conv(f);
    const char *img = f->kind == 2 ? "uimage2D" : "image2D";
    char *cs = strfmt("#version 320 es\nprecision highp float; precision highp int;\n"
                      "layout(local_size_x = 8, local_size_y = 8) in;\n"
                      "layout(%s, binding = 0) writeonly uniform highp %s img;\n"
                      "void main() { ivec2 p = ivec2(gl_GlobalInvocationID.xy);\n"
                      "  if ((((p.x >> 3) + (p.y >> 3)) & 1) != %d) return;\n"
                      "  uvec4 u = %s; imageStore(img, p, %s); }\n",
                      f->name, img, parity, pat_glsl(which), c);
    GLuint p = program(NULL, NULL, cs);
    free(cs);
    free(c);
    return p;
}

// Reads the attachment of the bound read FBO as uints 0..255 per channel.
static void read_back(const Fmt *f, uint32_t *out)
{
    size_t n = (size_t)SZ * SZ * 4;
    if (f->kind == 0) {
        uint8_t *b = malloc(n);
        glReadPixels(0, 0, SZ, SZ, GL_RGBA, GL_UNSIGNED_BYTE, b);
        for (size_t i = 0; i < n; i++) out[i] = b[i];
        free(b);
    } else if (f->kind == 1) {
        float *b = malloc(n * 4);
        glReadPixels(0, 0, SZ, SZ, GL_RGBA, GL_FLOAT, b);
        for (size_t i = 0; i < n; i++) out[i] = (uint32_t)lrintf(b[i]);
        free(b);
    } else {
        glReadPixels(0, 0, SZ, SZ, GL_RGBA_INTEGER, GL_UNSIGNED_INT, out);
    }
}

// expected[] holds which pattern (1..3) each pixel should show.
static size_t compare(const char *name, const Fmt *f, const uint32_t *got, const uint8_t *which)
{
    size_t bad = 0, first = SIZE_MAX;
    for (int y = 0; y < SZ; y++)
        for (int x = 0; x < SZ; x++)
            for (int c = 0; c < f->comps; c++) {
                size_t i = ((size_t)y * SZ + x) * 4 + c;
                if (got[i] != pat(which[y * SZ + x], x, y, c)) {
                    if (first == SIZE_MAX) first = i;
                    bad++;
                }
            }
    if (bad) {
        size_t px = first / 4;
        int x = px % SZ, y = px / SZ;
        fail(name, "%zu wrong channels, first (%d,%d).%zu got %u want %u (pattern %d)", bad, x, y,
             first % 4, got[first], pat(which[px], x, y, first % 4), which[px]);
    }
    return bad;
}

static void dispatch_store(GLuint tex, const Fmt *f, GLuint prog)
{
    glUseProgram(prog);
    glBindImageTexture(0, tex, 0, GL_FALSE, 0, GL_WRITE_ONLY, f->internal);
    glDispatchCompute(SZ / 8, SZ / 8, 1);
    glMemoryBarrier(GL_ALL_BARRIER_BITS);
}

static void gl_format(const Fmt *f, GLuint vao)
{
    GLuint tex, fb, tex2, fb2;
    glGenTextures(1, &tex);
    glBindTexture(GL_TEXTURE_2D, tex);
    glTexStorage2D(GL_TEXTURE_2D, 1, f->internal, SZ, SZ);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glGenFramebuffers(1, &fb);
    glBindFramebuffer(GL_FRAMEBUFFER, fb);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
        skip(f->name, "not renderable");
        return;
    }
    glBindVertexArray(vao);
    glViewport(0, 0, SZ, SZ);
    uint8_t *which = malloc(SZ * SZ);
    uint32_t *got = malloc((size_t)SZ * SZ * 4 * 4);
    size_t bad = 0;
    char *name;

    // 1. render pattern 1
    GLuint p1 = draw_prog(f, 1);
    glUseProgram(p1);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    memset(which, 1, SZ * SZ);

    // 2+3. store pattern 2 into the even blocks, read back through the FBO
    GLuint s2 = store_prog(f, 2, 0);
    dispatch_store(tex, f, s2);
    for (int y = 0; y < SZ; y++)
        for (int x = 0; x < SZ; x++)
            if ((((x >> 3) + (y >> 3)) & 1) == 0) which[y * SZ + x] = 2;
    glBindFramebuffer(GL_FRAMEBUFFER, fb);
    read_back(f, got);
    name = strfmt("gl-ubwc-%s-store", f->name);
    bad += compare(name, f, got, which);
    free(name);

    // 4. draw pattern 3 into the bottom-left quadrant through the same FBO
    GLuint p3 = draw_prog(f, 3);
    glUseProgram(p3);
    glEnable(GL_SCISSOR_TEST);
    glScissor(0, 0, SZ / 2, SZ / 2);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    glDisable(GL_SCISSOR_TEST);
    for (int y = 0; y < SZ / 2; y++)
        for (int x = 0; x < SZ / 2; x++) which[y * SZ + x] = 3;
    read_back(f, got);
    name = strfmt("gl-ubwc-%s-fbo-after", f->name);
    bad += compare(name, f, got, which);
    free(name);

    // 5. sample it with texelFetch into a second target of the same format
    glGenTextures(1, &tex2);
    glBindTexture(GL_TEXTURE_2D, tex2);
    glTexStorage2D(GL_TEXTURE_2D, 1, f->internal, SZ, SZ);
    glGenFramebuffers(1, &fb2);
    glBindFramebuffer(GL_FRAMEBUFFER, fb2);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex2, 0);
    char *fs = strfmt("#version 320 es\nprecision highp float; precision highp int;\n"
                      "uniform highp %s t;\nlayout(location = 0) out highp %s o;\n"
                      "void main() { o = texelFetch(t, ivec2(gl_FragCoord.xy), 0); }\n",
                      f->kind == 2 ? "usampler2D" : "sampler2D", store_type(f));
    GLuint ps = program(VS_FULL, fs, NULL);
    free(fs);
    glUseProgram(ps);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, tex);
    glUniform1i(glGetUniformLocation(ps, "t"), 0);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    read_back(f, got);
    name = strfmt("gl-ubwc-%s-sample-after", f->name);
    bad += compare(name, f, got, which);
    free(name);

    // 6. second store over the odd blocks, read back through the first FBO
    GLuint s3 = store_prog(f, 2, 1);
    dispatch_store(tex, f, s3);
    for (int y = 0; y < SZ; y++)
        for (int x = 0; x < SZ; x++)
            if ((((x >> 3) + (y >> 3)) & 1) == 1) which[y * SZ + x] = 2;
    glBindFramebuffer(GL_FRAMEBUFFER, fb);
    read_back(f, got);
    name = strfmt("gl-ubwc-%s-store2", f->name);
    bad += compare(name, f, got, which);
    free(name);

    GLenum err = glGetError();
    name = strfmt("gl-ubwc-%s", f->name);
    if (err != GL_NO_ERROR)
        fail(name, "GL error 0x%x", err);
    else if (!bad)
        pass(name, "render -> imageStore -> FBO read, FBO draw, texelFetch, imageStore: all exact");
    free(name);
    glDeleteProgram(p1);
    glDeleteProgram(p3);
    glDeleteProgram(s2);
    glDeleteProgram(s3);
    glDeleteProgram(ps);
    glDeleteFramebuffers(1, &fb);
    glDeleteFramebuffers(1, &fb2);
    glDeleteTextures(1, &tex);
    glDeleteTextures(1, &tex2);
    free(which);
    free(got);
}

// ---- timing: the Megabonk shape -------------------------------------------------------------------
static void gl_timing(GLuint vao)
{
    const int W = 1024, H = 1024, LAYERS = 16, ITERS = 30;
    GLuint tex, fb;
    glGenTextures(1, &tex);
    glBindTexture(GL_TEXTURE_2D_ARRAY, tex);
    glTexStorage3D(GL_TEXTURE_2D_ARRAY, 1, GL_RGBA16F, W, H, LAYERS);
    // Render every layer first so the texture starts out UBWC and compressed.
    glGenFramebuffers(1, &fb);
    glBindFramebuffer(GL_FRAMEBUFFER, fb);
    GLuint p1 = draw_prog(&FMTS[1], 1);
    glUseProgram(p1);
    glBindVertexArray(vao);
    glViewport(0, 0, W, H);
    for (int l = 0; l < LAYERS; l++) {
        glFramebufferTextureLayer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, tex, 0, l);
        glDrawArrays(GL_TRIANGLES, 0, 3);
    }
    glFinish();
    // One thread per texel column, writing its layer: z = layer.
    const char *cs = "#version 320 es\nprecision highp float; precision highp int;\n"
                     "layout(local_size_x = 64) in;\n"
                     "layout(rgba16f, binding = 0) writeonly uniform highp image2DArray img;\n"
                     "void main() { ivec3 p = ivec3(gl_GlobalInvocationID.x % 1024u,\n"
                     "  gl_GlobalInvocationID.x / 1024u, gl_GlobalInvocationID.z);\n"
                     "  imageStore(img, p, vec4(float(p.x & 255), float(p.y & 255), float(p.z), 1.0)); }\n";
    GLuint pc = program(NULL, NULL, cs);
    glUseProgram(pc);
    glBindImageTexture(0, tex, 0, GL_TRUE, 0, GL_WRITE_ONLY, GL_RGBA16F);
    double t0 = now_ms();
    glDispatchCompute(W * H / 64, 1, LAYERS);
    glFinish();
    metric("gl-ubwc-store-first", now_ms() - t0, "ms");
    t0 = now_ms();
    for (int i = 0; i < ITERS; i++) {
        glDispatchCompute(W * H / 64, 1, LAYERS);
        glMemoryBarrier(GL_SHADER_IMAGE_ACCESS_BARRIER_BIT);
    }
    glFinish();
    metric("gl-ubwc-store-rgba16f-1024x1024x16", (now_ms() - t0) / ITERS, "ms");
    glDeleteProgram(p1);
    glDeleteProgram(pc);
    glDeleteFramebuffers(1, &fb);
    glDeleteTextures(1, &tex);
}

void test_gl_ubwc(void)
{
    if (!gl_init()) return;
    GLuint vao;
    glGenVertexArrays(1, &vao);
    for (size_t i = 0; i < sizeof(FMTS) / sizeof(FMTS[0]); i++) gl_format(&FMTS[i], vao);
    gl_timing(vao);
}

// ---- 0015: the GL half of 0009 -------------------------------------------------------------------------
// The tess matrix of t_tess.c (same shaders, same CPU reference) through freedreno: the VS input from
// a vertex buffer, GL_PATCH_VERTICES set per draw, every input count drawn back to back with one
// program, then again instanced.
static const char *GLTESS_VS =
    "#version 320 es\n"
    "layout(location = 0) in highp uint a;\n"
    "layout(location = 0) out highp uint vout;\n"
    "void main() { vout = a; gl_Position = vec4(0.0); }\n";

// GLES programs must have one; it never runs under GL_RASTERIZER_DISCARD.
static const char *GLTESS_FS =
    "#version 320 es\nprecision mediump float;\nlayout(location = 0) out vec4 o;\n"
    "void main() { o = vec4(1.0); }\n";

void test_gl_tess(void)
{
    if (!gl_init()) return;
    GLint ssbo_tes = 0;
    glGetIntegerv(GL_MAX_TESS_EVALUATION_SHADER_STORAGE_BLOCKS, &ssbo_tes);
    if (ssbo_tes < 1) {
        skip("gl-tess", "no SSBO in the TES (GL_MAX_TESS_EVALUATION_SHADER_STORAGE_BLOCKS=%d)", ssbo_tes);
        return;
    }
    const size_t region = (size_t)PATCHES * GRID, total = region * NIN;
    GLuint vao, vbo, obo;
    glGenVertexArrays(1, &vao);
    glBindVertexArray(vao);
    uint32_t *vd = malloc(32 * PATCHES * 4);
    for (uint32_t v = 0; v < 32 * PATCHES; v++) vd[v] = vdata_at(v);
    glGenBuffers(1, &vbo);
    glBindBuffer(GL_ARRAY_BUFFER, vbo);
    glBufferData(GL_ARRAY_BUFFER, 32 * PATCHES * 4, vd, GL_STATIC_DRAW);
    glVertexAttribIPointer(0, 1, GL_UNSIGNED_INT, 4, NULL);
    glEnableVertexAttribArray(0);
    free(vd);
    uint32_t *sentinel = malloc(total * 4);
    memset(sentinel, 0xFF, total * 4);
    glGenBuffers(1, &obo);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, obo);
    glBufferData(GL_SHADER_STORAGE_BUFFER, total * 4, sentinel, GL_DYNAMIC_READ);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 1, obo);
    // A surfaceless context has no default framebuffer, and a draw without a complete one is
    // GL_INVALID_FRAMEBUFFER_OPERATION even with the rasterizer discarded.
    GLuint rt, fb;
    glGenTextures(1, &rt);
    glBindTexture(GL_TEXTURE_2D, rt);
    glTexStorage2D(GL_TEXTURE_2D, 1, GL_RGBA8, 16, 16);
    glGenFramebuffers(1, &fb);
    glBindFramebuffer(GL_FRAMEBUFFER, fb);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, rt, 0);
    glViewport(0, 0, 16, 16);
    glEnable(GL_RASTERIZER_DISCARD);

    int configs[2][3] = {{0}}, failed[2][3] = {{0}};
    for (int oi = 0; oi < NOUT; oi++) {
        int out = OUTS[oi];
        for (int ex = 0; ex <= (out >= 16 ? 4 : 0); ex += 4)
            for (int dom = 0; dom < 3; dom++)
                for (int inst = 0; inst < 2; inst++) {
                    if (!wanted(strfmt("gltess-%s out=%d ex=%d %s", inst ? "instanced" : "single", out,
                                       ex, DOMAINS[dom])))
                        continue;
                    char *tcs = tcs_src(out, ex, true), *tes = tes_src(out, ex, dom, true);
                    GLuint prog = program_tess(GLTESS_VS, tcs, tes, GLTESS_FS, NULL);
                    free(tcs);
                    free(tes);
                    glUseProgram(prog);
                    GLint loc = glGetUniformLocation(prog, "obase");
                    glBindBuffer(GL_SHADER_STORAGE_BUFFER, obo);
                    glBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, total * 4, sentinel);
                    for (int ii = 0; ii < NIN; ii++) {
                        glUniform1ui(loc, (GLuint)(ii * region));
                        glPatchParameteri(GL_PATCH_VERTICES, INS[ii]);
                        if (inst)
                            glDrawArraysInstanced(GL_PATCHES, 0, INS[ii] * PATCHES, 3);
                        else
                            glDrawArrays(GL_PATCHES, 0, INS[ii] * PATCHES);
                    }
                    GLenum derr = glGetError();
                    if (derr != GL_NO_ERROR) die("gl-tess: GL error 0x%x after the draws", derr);
                    glMemoryBarrier(GL_ALL_BARRIER_BITS);
                    const uint32_t *got =
                        glMapBufferRange(GL_SHADER_STORAGE_BUFFER, 0, total * 4, GL_MAP_READ_BIT);
                    if (!got) die("glMapBufferRange failed: 0x%x", glGetError());
                    for (int ii = 0; ii < NIN; ii++) {
                        char *name = strfmt("gltess-%s in=%d out=%d ex=%d %s", inst ? "instanced" : "single",
                                            INS[ii], out, ex, DOMAINS[dom]);
                        configs[inst][dom]++;
                        if (check_region(name, got + ii * region, INS[ii], out, ex, dom)) failed[inst][dom]++;
                        free(name);
                    }
                    glUnmapBuffer(GL_SHADER_STORAGE_BUFFER);
                    glDeleteProgram(prog);
                }
    }
    glDisable(GL_RASTERIZER_DISCARD);
    glDeleteFramebuffers(1, &fb);
    glDeleteTextures(1, &rt);
    GLenum err = glGetError();
    if (err != GL_NO_ERROR) fail("gl-tess", "GL error 0x%x", err);
    for (int m = 0; m < 2; m++)
        for (int dom = 0; dom < 3; dom++) {
            if (!configs[m][dom]) continue;
            char *name = strfmt("gl-tess-%s-%s", m ? "instanced" : "single", DOMAINS[dom]);
            if (failed[m][dom])
                fail(name, "%d/%d configs wrong", failed[m][dom], configs[m][dom]);
            else
                pass(name, "%d configs (in 1..32 x out 1..32, %d patches)", configs[m][dom], PATCHES);
            free(name);
        }
    free(sentinel);
}
