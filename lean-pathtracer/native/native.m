// Native glue for the Lean host: SDL2 window/input, Metal compute backend,
// and a plain-C CPU reference tracer (same algorithm, float32, GCD-parallel).
#include <lean/lean.h>
#include <SDL.h>
#include <dispatch/dispatch.h>
#include <math.h>
#include <string.h>
#import <Metal/Metal.h>
#include "metal_backend.h"
#include "upscale.h"
#include "mesh.h"
#include "analytic_light.h"

static lean_obj_res io_unit(void) { return lean_io_result_mk_ok(lean_box(0)); }
static lean_obj_res io_err(const char* msg) {
  return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(msg)));
}

// ---------------------------------------------------------------- window ---
static SDL_Window* g_win; static SDL_Renderer* g_ren; static SDL_Texture* g_tex;
static int g_w, g_h;

lean_obj_res pt_window_open(uint32_t w, uint32_t h, uint32_t scale, b_lean_obj_arg title) {
  if (SDL_Init(SDL_INIT_VIDEO) != 0) return io_err(SDL_GetError());
  g_w = (int)w; g_h = (int)h;
  g_win = SDL_CreateWindow(lean_string_cstr(title), SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED,
                           (int)(w * scale), (int)(h * scale), SDL_WINDOW_ALLOW_HIGHDPI);
  if (!g_win) return io_err(SDL_GetError());
  SDL_SetHint(SDL_HINT_RENDER_SCALE_QUALITY, "1");
  g_ren = SDL_CreateRenderer(g_win, -1, SDL_RENDERER_ACCELERATED);  // no vsync: uncapped fps
  if (!g_ren) return io_err(SDL_GetError());
  g_tex = SDL_CreateTexture(g_ren, SDL_PIXELFORMAT_ABGR8888, SDL_TEXTUREACCESS_STREAMING, g_w, g_h);
  return io_unit();
}

lean_obj_res pt_set_title(b_lean_obj_arg s) { SDL_SetWindowTitle(g_win, lean_string_cstr(s)); return io_unit(); }

static void present(const void* rgba) {
  SDL_UpdateTexture(g_tex, NULL, rgba, g_w * 4);
  SDL_RenderCopy(g_ren, g_tex, NULL, NULL);
  SDL_RenderPresent(g_ren);
}

lean_obj_res pt_present_rgba(b_lean_obj_arg bytes) {
  if (lean_sarray_size(bytes) >= (size_t)g_w * g_h * 4) present(lean_sarray_cptr(bytes));
  return io_unit();
}

// Input snapshot as a FloatArray:
// [quit, fwd, right, up, lookDx, lookDy, backend(0 none,1..3), sppDelta, reset, fast]
lean_obj_res pt_poll(void) {
  double v[10] = {0};
  static int dragging = 0;
  SDL_Event e;
  while (SDL_PollEvent(&e)) {
    switch (e.type) {
      case SDL_QUIT: v[0] = 1; break;
      case SDL_MOUSEBUTTONDOWN: dragging = 1; SDL_SetRelativeMouseMode(SDL_TRUE); break;
      case SDL_MOUSEBUTTONUP: dragging = 0; SDL_SetRelativeMouseMode(SDL_FALSE); break;
      case SDL_MOUSEMOTION: if (dragging) { v[4] += e.motion.xrel; v[5] += e.motion.yrel; } break;
      case SDL_KEYDOWN:
        switch (e.key.keysym.sym) {
          case SDLK_ESCAPE: v[0] = 1; break;
          case SDLK_1: v[6] = 1; break;
          case SDLK_2: v[6] = 2; break;
          case SDLK_3: v[6] = 3; break;
          case SDLK_RIGHTBRACKET: v[7] += 1; break;
          case SDLK_LEFTBRACKET: v[7] -= 1; break;
          case SDLK_r: v[8] = 1; break;
        }
        break;
    }
  }
  const Uint8* k = SDL_GetKeyboardState(NULL);
  v[1] = (double)k[SDL_SCANCODE_W] - k[SDL_SCANCODE_S];
  v[2] = (double)k[SDL_SCANCODE_D] - k[SDL_SCANCODE_A];
  v[3] = (double)k[SDL_SCANCODE_E] - k[SDL_SCANCODE_Q];
  v[4] += 12.0 * ((double)k[SDL_SCANCODE_RIGHT] - k[SDL_SCANCODE_LEFT]);
  v[5] += 12.0 * ((double)k[SDL_SCANCODE_DOWN] - k[SDL_SCANCODE_UP]);
  v[9] = k[SDL_SCANCODE_LSHIFT] || k[SDL_SCANCODE_RSHIFT];
  lean_object* arr = lean_alloc_sarray(sizeof(double), 10, 10);
  memcpy(lean_float_array_cptr(arr), v, sizeof v);
  return lean_io_result_mk_ok(arr);
}

// ------------------------------------------------------------- shared ------
typedef struct { float a[4], c[4], n[4], col[4], emit[4]; } Prim;   // 20 floats, matches Lean stride
typedef struct { float pos[4], fwd[4], right[4], up[4]; } Cam;
typedef struct { uint32_t w, h, seed, accum, spp, count, maxDepth, light; float tanHalf, aspect, p0, p1; } Uni;

static Prim* g_scene; static uint32_t g_count; static int g_rw, g_rh;
static float g_hist = 0;  // accumulation history cap in samples (0 = unlimited)
static uint32_t g_nlights = 0;  // NEE: the scene lists its lights first; NEE picks one uniformly
static int g_no_nee = 0;  // 1 disables NEE in C and Metal (Transport: countNextHit false .diffuse = true)
static int g_analytic = 0;  // H49: analytic unshadowed + stochastic shadow ratio (C only, default off)
static int g_cull = 0;      // H39: coplanar light grid culling (C only, default off)

lean_obj_res pt_set_history(double samples) { g_hist = (float)samples; mb_set_history((float)samples); return io_unit(); }
// ---- H39: coplanar ceiling-light grid ----
static float g_ln[3]; static float g_lD;
static int g_lcoplanar = 0;  // # prefix lights in the coplanar set (0 = none: plain loops)
static int g_lnx = 0, g_lnz = 0;
static float g_lx0 = 0, g_lz0 = 0, g_lcx = 1, g_lcz = 1;
static int *g_lstart = 0;    // (nx*nz+1) prefix sums over cells
static int *g_llist = 0;     // coplanar light indices per cell
static void h39_build(void);
static void load_scene(b_lean_obj_arg scene);
lean_obj_res pt_c_set_scene(b_lean_obj_arg scene) { load_scene(scene); return io_unit(); }

lean_obj_res pt_metal_set_options(uint32_t ris, uint32_t spatial, uint32_t flags) {
  mb_set_options(ris, spatial, flags); return io_unit();
}
lean_obj_res pt_metal_set_scene(b_lean_obj_arg scene) {
  size_t n = lean_sarray_size(scene);
  double *d = lean_float_array_cptr(scene);
  float *f = malloc(sizeof(float) * (n ? n : 1));
  for (size_t i = 0; i < n; ++i) f[i] = (float)d[i];
  mb_set_scene(f, (uint32_t)(n / 20));
  free(f);
  return io_unit();
}

lean_obj_res pt_metal_set_movers(b_lean_obj_arg b) {
  size_t n = lean_sarray_size(b);
  double *d = lean_float_array_cptr(b);
  float f[256];
  if (n > 256) n = 256;
  for (size_t i = 0; i < n; ++i) f[i] = (float)d[i];
  mb_set_movers(f, (uint32_t)(n / 4));
  return io_unit();
}

lean_obj_res pt_metal_set_bvh(uint32_t on) { mb_set_bvh((int)on); return io_unit(); }
lean_obj_res pt_metal_set_lightgrid(uint32_t on) { mb_set_lightgrid((int)on); return io_unit(); }

lean_obj_res pt_set_no_nee(uint32_t v) { g_no_nee = v ? 1 : 0; mb_set_nee(!g_no_nee); return io_unit(); }

// H49/H39 flags (C backend only).
lean_obj_res pt_c_set_analytic(uint32_t v) { g_analytic = v ? 1 : 0; return io_unit(); }
lean_obj_res pt_c_set_cull(uint32_t v) { g_cull = v ? 1 : 0; return io_unit(); }

static void load_scene(b_lean_obj_arg scene) {
  size_t n = lean_sarray_size(scene);
  double* src = lean_float_array_cptr(scene);
  g_count = (uint32_t)(n / 20);
  free(g_scene);
  g_scene = malloc(sizeof(Prim) * g_count);
  float* dst = (float*)g_scene;
  for (size_t i = 0; i < g_count * 20; ++i) dst[i] = (float)src[i];
  g_nlights = 0;  // length of the emissive prefix (same rule as Fast.countLights)
  while (g_nlights < g_count && (g_scene[g_nlights].emit[0] != 0 || g_scene[g_nlights].emit[1] != 0 ||
                                 g_scene[g_nlights].emit[2] != 0))
    ++g_nlights;
  h39_build();
}

// H39 grid: built when ALL prefix lights are disks sharing one plane.
// Otherwise g_lcoplanar stays 0 and every loop runs the plain full scan.
static void h39_build(void) {
  free(g_lstart); free(g_llist); g_lstart = 0; g_llist = 0;
  g_lcoplanar = 0; g_lnx = g_lnz = 0;
  if (g_nlights == 0) return;
  for (uint32_t k = 0; k < g_nlights; ++k) {
    if (g_scene[k].a[0] != 2.0f) return;
    if (k > 0) {
      if (g_scene[k].n[0] != g_scene[0].n[0] || g_scene[k].n[1] != g_scene[0].n[1] ||
          g_scene[k].n[2] != g_scene[0].n[2]) return;
      float d0 = g_scene[0].n[0]*g_scene[0].c[0]+g_scene[0].n[1]*g_scene[0].c[1]+g_scene[0].n[2]*g_scene[0].c[2];
      float dk = g_scene[k].n[0]*g_scene[k].c[0]+g_scene[k].n[1]*g_scene[k].c[1]+g_scene[k].n[2]*g_scene[k].c[2];
      if (dk != d0) return;
    }
  }
  g_ln[0] = g_scene[0].n[0]; g_ln[1] = g_scene[0].n[1]; g_ln[2] = g_scene[0].n[2];
  g_lD = g_ln[0]*g_scene[0].c[0] + g_ln[1]*g_scene[0].c[1] + g_ln[2]*g_scene[0].c[2];
  float x0 = 1e30f, x1 = -1e30f, z0 = 1e30f, z1 = -1e30f;
  for (uint32_t k = 0; k < g_nlights; ++k) {
    float r = g_scene[k].a[2];
    if (g_scene[k].c[0]-r < x0) x0 = g_scene[k].c[0]-r;
    if (g_scene[k].c[0]+r > x1) x1 = g_scene[k].c[0]+r;
    if (g_scene[k].c[2]-r < z0) z0 = g_scene[k].c[2]-r;
    if (g_scene[k].c[2]+r > z1) z1 = g_scene[k].c[2]+r;
  }
  int n = g_nlights <= 1 ? 1 : (g_nlights <= 8 ? 4 : (g_nlights <= 32 ? 8 : 16));
  g_lnx = n; g_lnz = n; g_lx0 = x0; g_lz0 = z0;
  g_lcx = (x1-x0)/n + 1e-6f; g_lcz = (z1-z0)/n + 1e-6f;
  int nc = n*n;
  int *cnt = calloc((size_t)nc, sizeof(int));
  if (!cnt) return;
  for (uint32_t k = 0; k < g_nlights; ++k) {
    float r = g_scene[k].a[2] + 1e-4f;
    int ix0 = (int)((g_scene[k].c[0]-r-x0)/g_lcx), ix1 = (int)((g_scene[k].c[0]+r-x0)/g_lcx);
    int iz0 = (int)((g_scene[k].c[2]-r-z0)/g_lcz), iz1 = (int)((g_scene[k].c[2]+r-z0)/g_lcz);
    if (ix0 < 0) ix0 = 0; if (iz0 < 0) iz0 = 0;
    if (ix1 >= n) ix1 = n-1; if (iz1 >= n) iz1 = n-1;
    for (int iz = iz0; iz <= iz1; ++iz) for (int ix = ix0; ix <= ix1; ++ix) cnt[iz*n+ix]++;
  }
  g_lstart = malloc(sizeof(int)*((size_t)nc+1));
  if (!g_lstart) { free(cnt); return; }
  g_lstart[0] = 0;
  for (int c = 0; c < nc; ++c) g_lstart[c+1] = g_lstart[c] + cnt[c];
  g_llist = malloc(sizeof(int)*(size_t)g_lstart[nc]);
  if (!g_llist && g_lstart[nc] > 0) { free(cnt); free(g_lstart); g_lstart = 0; return; }
  for (uint32_t k = 0; k < g_nlights; ++k) {
    float r = g_scene[k].a[2] + 1e-4f;
    int ix0 = (int)((g_scene[k].c[0]-r-x0)/g_lcx), ix1 = (int)((g_scene[k].c[0]+r-x0)/g_lcx);
    int iz0 = (int)((g_scene[k].c[2]-r-z0)/g_lcz), iz1 = (int)((g_scene[k].c[2]+r-z0)/g_lcz);
    if (ix0 < 0) ix0 = 0; if (iz0 < 0) iz0 = 0;
    if (ix1 >= n) ix1 = n-1; if (iz1 >= n) iz1 = n-1;
    for (int iz = iz0; iz <= iz1; ++iz) for (int ix = ix0; ix <= ix1; ++ix) {
      int c = iz*n+ix;
      g_llist[g_lstart[c] + (--cnt[c])] = (int)k;
    }
  }
  free(cnt);
  g_lcoplanar = (int)g_nlights;
}

static void load_cam(b_lean_obj_arg cam, Cam* c, Uni* u) {
  double* s = lean_float_array_cptr(cam);
  for (int i = 0; i < 3; ++i) {
    c->pos[i] = s[i]; c->fwd[i] = s[3 + i]; c->right[i] = s[6 + i]; c->up[i] = s[9 + i];
  }
  c->pos[3] = c->fwd[3] = c->right[3] = c->up[3] = 0;
  u->tanHalf = s[12]; u->aspect = s[13]; u->p0 = 0;
}

// ---------------------------------------------------------------- metal ----
// Implementation lives in metal_backend.m, shared with the sdl-host viewer helper.
lean_obj_res pt_metal_init(b_lean_obj_arg src, b_lean_obj_arg scene, uint32_t w, uint32_t h) {
  size_t n = lean_sarray_size(scene);
  double *d = lean_float_array_cptr(scene);
  float *f = malloc(sizeof(float) * (n ? n : 1));
  for (size_t i = 0; i < n; ++i) f[i] = (float)d[i];
  const char *err = mb_init(lean_string_cstr(src), f, (uint32_t)(n / 20), w, h);
  free(f);
  g_rw = (int)w; g_rh = (int)h;  // readRGBA sizes its copy from these
  return err ? io_err(err) : io_unit();
}

lean_obj_res pt_metal_render(b_lean_obj_arg cam, uint32_t accum, uint32_t seed, uint32_t spp, uint32_t depth, double clamp_max) {
  double *s = lean_float_array_cptr(cam);
  float c[14];
  for (int i = 0; i < 14; ++i) c[i] = (float)s[i];
  mb_render(c, accum, seed, spp, depth, (float)clamp_max);
  return io_unit();
}

lean_obj_res pt_present_metal(void) { present(mb_output()); return io_unit(); }

// ------------------------------------------------------------- C (CPU) -----
static float* g_caccum; static uint32_t* g_cout;

static inline uint32_t pcg(uint32_t s) {
  uint32_t st = s * 747796405u + 2891336453u;
  uint32_t w = ((st >> ((st >> 28u) + 4u)) ^ st) * 277803737u;
  return (w >> 22u) ^ w;
}
// 24 random bits: exact in float32 and always < 1 (the 32-bit form rounds 128 values up to 1.0)
static inline float to_unit(uint32_t x) { return (float)(x >> 8) * (1.0f / 16777216.0f); }
static inline float dot3(const float* a, float x, float y, float z) { return a[0] * x + a[1] * y + a[2] * z; }

static inline float c_isect(const Prim* p, const float o[3], const float d[3]) {
  const float eps = 1e-3f;
  if (p->a[0] == 0.0f) {
    float oc[3] = {o[0] - p->c[0], o[1] - p->c[1], o[2] - p->c[2]};
    float r = p->a[2], b = oc[0] * d[0] + oc[1] * d[1] + oc[2] * d[2];
    float disc = b * b - (oc[0] * oc[0] + oc[1] * oc[1] + oc[2] * oc[2] - r * r);
    if (disc < 0) return 0;
    float sq = sqrtf(disc), t = -b - sq;
    if (t > eps) return t;
    t = -b + sq; return t > eps ? t : 0;
  }
  float denom = dot3(p->n, d[0], d[1], d[2]);
  if (fabsf(denom) < 1e-9f) return 0;
  float dd = p->a[0] == 1.0f ? p->a[3] : dot3(p->n, p->c[0], p->c[1], p->c[2]);
  float t = (dd - dot3(p->n, o[0], o[1], o[2])) / denom;
  if (t <= eps) return 0;
  if (p->a[0] == 1.0f) return t;
  float q[3] = {o[0] + t * d[0] - p->c[0], o[1] + t * d[1] - p->c[1], o[2] + t * d[2] - p->c[2]};
  return q[0] * q[0] + q[1] * q[1] + q[2] * q[2] < p->a[2] * p->a[2] ? t : 0;
}

// H39: closest coplanar-light hit via one plane test + grid lookup.
// The grid only selects candidates; every candidate goes through the identical
// c_isect, so results are bit-identical to the full scan.
static inline void h39_lights(const float o[3], const float d[3], float *best, int *bk) {
  float denom = g_ln[0]*d[0] + g_ln[1]*d[1] + g_ln[2]*d[2];
  if (fabsf(denom) < 1e-9f) return;
  float t = (g_lD - (g_ln[0]*o[0] + g_ln[1]*o[1] + g_ln[2]*o[2])) / denom;
  if (t <= 1e-3f) return;
  float qx = o[0] + t*d[0], qz = o[2] + t*d[2];
  int ix = (int)((qx - g_lx0) / g_lcx), iz = (int)((qz - g_lz0) / g_lcz);
  if (ix < 0) ix = 0; else if (ix >= g_lnx) ix = g_lnx - 1;
  if (iz < 0) iz = 0; else if (iz >= g_lnz) iz = g_lnz - 1;
  int c = iz * g_lnx + ix;
  for (int e = g_lstart[c]; e < g_lstart[c+1]; ++e) {
    uint32_t k = (uint32_t)g_llist[e];
    float tt = c_isect(&g_scene[k], o, d);
    if (tt > 0 && tt < *best) { *best = tt; *bk = (int)k; }
  }
}

// H39: shadow test (1 = occluded before dist). Non-lights scanned with early
// exit, coplanar lights via the grid; boolean-identical to the full scan.
static inline int h39_shadowed(const float o[3], const float wd[3], float dist, uint32_t count) {
  float lim = dist - 1e-3f;
  for (uint32_t k = (uint32_t)g_lcoplanar; k < count; ++k) {
    float t = c_isect(&g_scene[k], o, wd);
    if (t > 0 && t < lim) return 1;
  }
  float denom = g_ln[0]*wd[0] + g_ln[1]*wd[1] + g_ln[2]*wd[2];
  if (fabsf(denom) < 1e-9f) return 0;
  float t = (g_lD - (g_ln[0]*o[0] + g_ln[1]*o[1] + g_ln[2]*o[2])) / denom;
  if (t <= 1e-3f) return 0;
  float qx = o[0] + t*wd[0], qz = o[2] + t*wd[2];
  int ix = (int)((qx - g_lx0) / g_lcx), iz = (int)((qz - g_lz0) / g_lcz);
  if (ix < 0) ix = 0; else if (ix >= g_lnx) ix = g_lnx - 1;
  if (iz < 0) iz = 0; else if (iz >= g_lnz) iz = g_lnz - 1;
  int c = iz * g_lnx + ix;
  for (int e = g_lstart[c]; e < g_lstart[c+1]; ++e) {
    uint32_t k = (uint32_t)g_llist[e];
    float tt = c_isect(&g_scene[k], o, wd);
    if (tt > 0 && tt < lim) return 1;
  }
  return 0;
}

static void c_pixel(const Cam* cam, const Uni* u, uint32_t x, uint32_t y) {
  uint32_t pix = y * u->w + x;
  float sum[3] = {0, 0, 0};
  for (uint32_t s = 0; s < u->spp; ++s) {
    uint32_t rng = pcg(pix ^ pcg(u->seed + s * 7919u));
    uint32_t r1 = pcg(rng), r2 = pcg(r1); rng = r2;
    float sx = (((float)x + to_unit(r1)) / u->w * 2 - 1) * u->aspect * u->tanHalf;
    float sy = (1 - ((float)y + to_unit(r2)) / u->h * 2) * u->tanHalf;
    float o[3] = {cam->pos[0], cam->pos[1], cam->pos[2]}, d[3];
    for (int i = 0; i < 3; ++i) d[i] = cam->fwd[i] + sx * cam->right[i] + sy * cam->up[i];
    float il = 1 / sqrtf(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
    for (int i = 0; i < 3; ++i) d[i] *= il;
    float T[3] = {1, 1, 1}, L[3] = {0, 0, 0}; int spec = 1;
    for (uint32_t depth = 0; depth < u->maxDepth; ++depth) {
      float best = 1e30f; int bk = -1;
      uint32_t ks = (g_cull && g_lcoplanar > 0) ? (uint32_t)g_lcoplanar : 0;
      for (uint32_t k = ks; k < u->count; ++k) {
        float t = c_isect(&g_scene[k], o, d);
        if (t > 0 && t < best) { best = t; bk = (int)k; }
      }
      if (g_cull && g_lcoplanar > 0) h39_lights(o, d, &best, &bk);
      float meshN[3] = {0, 0, 0}; float meshT = best; // bk -2: mesh wins; no-op without a mesh (wB, H52)
      if (mesh_hit(o, d, &meshT, meshN)) { best = meshT; bk = -2; }
      if (bk == -1) break; // miss; bk -2 is a mesh hit, handled below like an analytic primitive
      const Prim* p = bk >= 0 ? &g_scene[bk] : NULL;
      float hp[3], n[3];
      for (int i = 0; i < 3; ++i) hp[i] = o[i] + best * d[i];
      float mecol[3]; int memir = 0;
      if (bk == -2) mesh_material(mecol, &memir);
      for (int i = 0; i < 3; ++i)
        n[i] = bk >= 0 ? (p->a[0] == 0 ? (hp[i] - p->c[i]) / p->a[2] : p->n[i]) : meshN[i];
      if (n[0] * d[0] + n[1] * d[1] + n[2] * d[2] > 0) for (int i = 0; i < 3; ++i) n[i] = -n[i];
      int isMir = bk >= 0 ? p->a[1] == 1.0f : memir;
      int emZero = bk >= 0 ? (p->emit[0] == 0 && p->emit[1] == 0 && p->emit[2] == 0) : 1;
      for (int i = 0; i < 3; ++i) {
        float em = bk >= 0 ? p->emit[i] : 0.0f;
        float co = bk >= 0 ? p->col[i] : mecol[i];
        if (spec || isMir) L[i] += T[i] * em;
        T[i] *= co;
      }
      if (T[0] + T[1] + T[2] == 0) break;
      for (int i = 0; i < 3; ++i) o[i] = hp[i] + n[i] * 1e-2f;
      if (isMir) {
        float dn = 2 * (d[0] * n[0] + d[1] * n[1] + d[2] * n[2]);
        for (int i = 0; i < 3; ++i) d[i] -= dn * n[i];
        spec = 1;  // NEE can't sample light through a mirror, so the next BSDF hit must count
      } else {
        uint32_t a1 = pcg(rng), a2 = pcg(a1);
        uint32_t b1 = pcg(a2), b2 = pcg(b1), b3 = pcg(b2); rng = b3;
        uint32_t nl = g_no_nee ? 0 : g_nlights;
        spec = nl == 0;  // Transport.countNextHit nee .diffuse = !nee
        if (nl > 0 && emZero) {
          // H49 (analytic on): stratified light choice instead of the random
          // pick: per-pixel phase + round-robin over the in-frame sample
          // index (distinct lights within a frame even when spp < nl, full
          // coverage when spp >= nl). Removes light-choice variance at zero
          // extra cost; unbiased in the spp x rounds mean.
          uint32_t li;
          if (g_analytic) {
            // Per-pixel phase, constant over s within this frame: true
            // stratification (round-robin light coverage per pixel, distinct
            // lights within a frame even when spp < nl). Varies per
            // (seed, accum) so the spp x rounds mean stays unbiased.
            // (A per-sample phase would just permute a uniform pick and keep
            // light-choice variance; the phase must be fixed per pixel.)
            uint32_t off = pcg(pix ^ pcg(u->seed + u->accum * 7919u)) % nl;
            // Strided round-robin: contiguous blocks would sample a correlated
            // cluster (adjacent lights share position/hue), so step by S with
            // gcd(S,nl)=1 to spread the spp picks across all lights.
            uint32_t S = 7; if (nl % 7 == 0) S = 5; if (nl % 5 == 0) S = 3; if (nl % 3 == 0) S = 1;
            if (S != 1) { if (nl % S == 0) S = 1; }
            li = (uint32_t)(((uint64_t)off + (uint64_t)s * S) % nl);
          }
          else { li = (uint32_t)(to_unit(b3) * (float)nl); if (li > nl - 1) li = nl - 1; }
          const Prim* q = &g_scene[li];
          float rr = q->a[2] * sqrtf(to_unit(b1));
          float ph = 6.2831853f * to_unit(b2);
          float lax = fabsf(q->n[0]) > 0.1f ? 0 : 1, lay = fabsf(q->n[0]) > 0.1f ? 1 : 0;
          float lu[3] = {lay * q->n[2], -lax * q->n[2], lax * q->n[1] - lay * q->n[0]};
          float ul2 = 1 / sqrtf(lu[0] * lu[0] + lu[1] * lu[1] + lu[2] * lu[2]);
          for (int i = 0; i < 3; ++i) lu[i] *= ul2;
          float lv[3] = {q->n[1] * lu[2] - q->n[2] * lu[1], q->n[2] * lu[0] - q->n[0] * lu[2], q->n[0] * lu[1] - q->n[1] * lu[0]};
          float cp = cosf(ph) * rr, sp = sinf(ph) * rr;
          float lp[3] = {q->c[0] + cp * lu[0] + sp * lv[0], q->c[1] + cp * lu[1] + sp * lv[1], q->c[2] + cp * lu[2] + sp * lv[2]};
          float w[3] = {lp[0] - o[0], lp[1] - o[1], lp[2] - o[2]};
          float d2 = w[0] * w[0] + w[1] * w[1] + w[2] * w[2], dist = sqrtf(d2);
          float cs = (n[0] * w[0] + n[1] * w[1] + n[2] * w[2]) / dist;
          float cn = (q->n[0] * w[0] + q->n[1] * w[1] + q->n[2] * w[2]) / dist;
          if (cs > 0 && cn < 0) {
            float wd[3] = {w[0] / dist, w[1] / dist, w[2] / dist};
            int vis;
            if (g_cull && g_lcoplanar > 0) vis = !h39_shadowed(o, wd, dist, u->count);
            else {
              float sbest = 0; int shit = 0;
              for (uint32_t k = 0; k < u->count; ++k) {
                float t = c_isect(&g_scene[k], o, wd);
                if (t > 0 && (!shit || t < sbest)) { sbest = t; shit = 1; }
              }
              vis = !shit || sbest >= dist - 1e-3f;
            }
            if (vis && mesh_occluded(o, wd, dist - 1e-3f)) vis = 0;  // wB: meshes cast shadows
            if (vis) {
              // area pdf 1/(pi R^2), BRDF 1/pi, light chosen with prob 1/nl: weight cs*cl*R^2/d^2 * nl
              float g = cs * (-cn) / d2 * q->a[2] * q->a[2] * (float)nl;
              if (g_analytic) {
                // H49: same sample, same shadow ray; swap the noisy point
                // estimate for the closed-form unshadowed irradiance G/pi
                // (Heitz et al. 2018 ratio with K=1: binary visibility).
                // G<0 (horizon fail) keeps the classic weight.
                float G = h49_disk_G(q->c[0], q->c[1], q->c[2],
                                     q->n[0], q->n[1], q->n[2], q->a[2],
                                     o[0], o[1], o[2], n[0], n[1], n[2]);
                if (G >= 0.0f) g = (G / 3.14159265f) * (float)nl;
              }
              for (int i = 0; i < 3; ++i) L[i] += T[i] * q->emit[i] * g;
            }
          }
        }
        float phi = 6.2831853f * to_unit(a1), u2 = to_unit(a2), sq = sqrtf(u2);
        float ax = fabsf(n[0]) > 0.1f ? 0 : 1, ay = fabsf(n[0]) > 0.1f ? 1 : 0;
        float uu[3] = {ay * n[2], -ax * n[2], ax * n[1] - ay * n[0]};
        float ul = 1 / sqrtf(uu[0] * uu[0] + uu[1] * uu[1] + uu[2] * uu[2]);
        for (int i = 0; i < 3; ++i) uu[i] *= ul;
        float vv[3] = {n[1] * uu[2] - n[2] * uu[1], n[2] * uu[0] - n[0] * uu[2], n[0] * uu[1] - n[1] * uu[0]};
        float a = cosf(phi) * sq, b = sinf(phi) * sq, c = sqrtf(1 - u2);
        for (int i = 0; i < 3; ++i) d[i] = a * uu[i] + b * vv[i] + c * n[i];
      }
    }
    for (int i = 0; i < 3; ++i) sum[i] += L[i];
  }
  float* acc = &g_caccum[pix * 4];
  if (u->accum == 0) acc[0] = acc[1] = acc[2] = acc[3] = 0;
  if (g_hist > 0 && acc[3] > g_hist) { float f = g_hist / acc[3]; for (int i = 0; i < 4; ++i) acc[i] *= f; }  // history cap (animation)
  for (int i = 0; i < 3; ++i) acc[i] += sum[i];
  acc[3] += u->spp;
  uint32_t px = 0xFF000000u;
  for (int i = 0; i < 3; ++i) {
    float c = acc[i] / acc[3]; c = c < 0 ? 0 : c > 1 ? 1 : c;
    px |= (uint32_t)(sqrtf(c) * 255 + 0.5f) << (8 * i);
  }
  g_cout[pix] = px;
}

lean_obj_res pt_c_init(b_lean_obj_arg scene, uint32_t w, uint32_t h) {
  load_scene(scene);
  mesh_clear(); // analytic-only unless the caller sets a mesh afterwards
  g_rw = (int)w; g_rh = (int)h;
  free(g_caccum); free(g_cout);
  g_caccum = calloc((size_t)w * h * 4, sizeof(float));
  g_cout = calloc((size_t)w * h, sizeof(uint32_t));
  return io_unit();
}

lean_obj_res pt_c_render(b_lean_obj_arg cam, uint32_t accum, uint32_t seed, uint32_t spp, uint32_t depth) {
  __block Cam c; __block Uni u = {(uint32_t)g_rw, (uint32_t)g_rh, seed, accum, spp, g_count, depth, g_nlights, 0, 0, 0, 0};
  load_cam(cam, &c, &u);
  dispatch_apply((size_t)g_rh, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t y) {
    for (uint32_t x = 0; x < u.w; ++x) c_pixel(&c, &u, x, (uint32_t)y);
  });
  return io_unit();
}

lean_obj_res pt_present_c(void) { present(g_cout); return io_unit(); }

lean_obj_res pt_read_rgba(uint32_t backend) {
  size_t n = (size_t)g_rw * g_rh * 4;
  lean_object* arr = lean_alloc_sarray(1, n, n);
  const void* src = backend == 1 ? mb_output() : (const void*)g_cout;
  if (src) memcpy(lean_sarray_cptr(arr), src, n); else memset(lean_sarray_cptr(arr), 0, n);
  return lean_io_result_mk_ok(arr);
}

// ------------------------------------------------- MetalFX upscaling (H50) --
lean_obj_res pt_up_supported(void) { return lean_io_result_mk_ok(lean_box_uint32(up_supported())); }

lean_obj_res pt_up_resize(uint32_t w, uint32_t h) {
  const char *err = mb_resize(w, h);
  g_rw = (int)w; g_rh = (int)h;
  return err ? io_err(err) : io_unit();
}

lean_obj_res pt_up_aux(uint32_t mode, double jx, double jy, b_lean_obj_arg prev) {
  float c[14];
  int have = lean_sarray_size(prev) >= 14;
  if (have) { double *s = lean_float_array_cptr(prev); for (int i = 0; i < 14; ++i) c[i] = (float)s[i]; }
  mb_set_aux(mode, (float)jx, (float)jy, have ? c : NULL);
  return io_unit();
}

lean_obj_res pt_up_create(uint32_t kind, uint32_t iw, uint32_t ih, uint32_t ow, uint32_t oh) {
  const char *err = up_create((int)kind, iw, ih, ow, oh);
  return err ? io_err(err) : io_unit();
}

lean_obj_res pt_up_run(double jx, double jy, double sx, double sy, uint32_t reset) {
  const char *err = up_run((float)jx, (float)jy, (float)sx, (float)sy, (int)reset);
  return err ? io_err(err) : io_unit();
}

lean_obj_res pt_up_read(uint32_t w, uint32_t h) {
  size_t n = (size_t)w * h * 4;
  lean_object* arr = lean_alloc_sarray(1, n, n);
  const void* src = up_output();
  if (src) memcpy(lean_sarray_cptr(arr), src, n); else memset(lean_sarray_cptr(arr), 0, n);
  return lean_io_result_mk_ok(arr);
}

// Triangle-mesh path (C backend only); see native/mesh.h.
#include "mesh.c"
