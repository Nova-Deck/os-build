// mesasynth -- the tessellation check's shapes, shader generators and CPU reference, shared by the
// Vulkan test (t_tess.c, 0009) and the GLES one (t_gl.c, 0015).
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define L 3         // tess level, integer equal_spacing: quads give an exact (L+1)^2 grid
// Patches per draw: 257 by default, more than one wave holds and odd to leave a partial wave.
// MESASYNTH_PATCHES=<n> overrides it, to find where a fault starts as a draw grows (#164).
#define PATCHES_DEFAULT 257
#define PATCHES_MAX 4096
#define PATCHES tess_patches()
#define GRID ((L + 1) * (L + 1))
#define NIN 6
#define NOUT 5

extern const int INS[NIN], OUTS[NOUT];
extern const char *DOMAINS[3];

char *tcs_src(int out, int ex, bool gles);
char *tes_src(int out, int ex, int dom, bool gles);
uint32_t vdata_at(uint32_t v);
// Checks one draw's region (PATCHES * GRID entries) against the reference, FAILs with the first
// difference; returns the number of wrong slots.
size_t check_region(const char *name, const uint32_t *got, int in, int out, int ex, int dom);
bool wanted(char *name); // MESASYNTH_FILTER match; frees name
uint32_t tess_patches(void); // PATCHES: MESASYNTH_PATCHES, or PATCHES_DEFAULT
