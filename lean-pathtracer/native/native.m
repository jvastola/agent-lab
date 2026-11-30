// Native glue for the Lean host: SDL2 window/input, Metal compute backend,
// and a plain-C CPU reference tracer (same algorithm, float32, GCD-parallel).
#include <lean/lean.h>
#include <SDL.h>
#include <dispatch/dispatch.h>
#include <math.h>
#include <string.h>
#import <Metal/Metal.h>
#include "metal_backend.h"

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

lean_obj_res pt_set_history(double samples) { g_hist = (float)samples; mb_set_history((float)samples); return io_unit(); }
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

lean_obj_res pt_set_no_nee(uint32_t v) { g_no_nee = v ? 1 : 0; mb_set_nee(!g_no_nee); return io_unit(); }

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
      for (uint32_t k = 0; k < u->count; ++k) {
        float t = c_isect(&g_scene[k], o, d);
        if (t > 0 && t < best) { best = t; bk = (int)k; }
      }
      if (bk < 0) break;
      const Prim* p = &g_scene[bk];
      float hp[3], n[3];
      for (int i = 0; i < 3; ++i) hp[i] = o[i] + best * d[i];
      for (int i = 0; i < 3; ++i) n[i] = p->a[0] == 0 ? (hp[i] - p->c[i]) / p->a[2] : p->n[i];
      if (n[0] * d[0] + n[1] * d[1] + n[2] * d[2] > 0) for (int i = 0; i < 3; ++i) n[i] = -n[i];
      for (int i = 0; i < 3; ++i) { if (spec || p->a[1] == 1.0f) L[i] += T[i] * p->emit[i]; T[i] *= p->col[i]; }
      if (T[0] + T[1] + T[2] == 0) break;
      for (int i = 0; i < 3; ++i) o[i] = hp[i] + n[i] * 1e-2f;
      if (p->a[1] == 1.0f) {
        float dn = 2 * (d[0] * n[0] + d[1] * n[1] + d[2] * n[2]);
        for (int i = 0; i < 3; ++i) d[i] -= dn * n[i];
        spec = 1;  // NEE can't sample light through a mirror, so the next BSDF hit must count
      } else {
        uint32_t a1 = pcg(rng), a2 = pcg(a1);
        uint32_t b1 = pcg(a2), b2 = pcg(b1), b3 = pcg(b2); rng = b3;
        uint32_t nl = g_no_nee ? 0 : g_nlights;
        spec = nl == 0;  // Transport.countNextHit nee .diffuse = !nee
        if (nl > 0 && p->emit[0] == 0 && p->emit[1] == 0 && p->emit[2] == 0) {
          uint32_t li = (uint32_t)(to_unit(b3) * (float)nl);
          if (li > nl - 1) li = nl - 1;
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
            float sbest = 0; int shit = 0;
            for (uint32_t k = 0; k < u->count; ++k) {
              float t = c_isect(&g_scene[k], o, wd);
              if (t > 0 && (!shit || t < sbest)) { sbest = t; shit = 1; }
            }
            if (!shit || sbest >= dist - 1e-3f) {
              // area pdf 1/(pi R^2), BRDF 1/pi, light chosen with prob 1/nl: weight cs*cl*R^2/d^2 * nl
              float g = cs * (-cn) / d2 * q->a[2] * q->a[2] * (float)nl;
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
