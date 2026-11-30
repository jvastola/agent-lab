#import <Metal/Metal.h>
#include <stdio.h>
#include <string.h>
#include "metal_backend.h"

typedef struct { float a[4], c[4], n[4], col[4], emit[4]; } Prim;   // 20 floats, matches Lean stride
typedef struct { float pos[4], fwd[4], right[4], up[4]; } Cam;
typedef struct { uint32_t w, h, seed, accum, spp, count, maxDepth, light; float tanHalf, aspect, p0, p1;
                 uint32_t ris, spatial, flags, nmov; } Uni;   // must match kernel.metal

static id<MTLDevice> g_dev;
static id<MTLCommandQueue> g_q;
static id<MTLComputePipelineState> g_pso;
static id<MTLBuffer> g_scene, g_accum, g_out, g_ids, g_movers;
// H46 temporal reprojection (flags bit 1): ping-pong accumulator and per-pixel hit records.
static id<MTLBuffer> g_accum2, g_gpos[2], g_gnrm[2];
static Cam g_prevCam;
static int g_cur = 0;     // index of the CURRENT frame's geometry buffers (accumulator: 0 = g_accum, 1 = g_accum2)
static int g_reproj_prev = 0;
static uint32_t g_nmov = 0;
static uint32_t g_w, g_h, g_count;
static uint32_t g_nlights = 0;   // NEE: the scene lists its lights first
static char g_err[512];
static int g_nee = 1;
static float g_hist = 0;
// H50 (MetalFX): opt-in auxiliary outputs; mode 0 = off (image identical to before).
typedef struct { Cam prev; float jx, jy; uint32_t mode; float zfar; } AuxC;   // must match kernel.metal
static AuxC g_aux;
static id<MTLTexture> g_ctex, g_dtex, g_mtex;   // color RGBA8, depth R32F, motion RG16F (input size)
static uint32_t g_ris = 0, g_spatial = 0, g_flags = 1;

void mb_set_options(uint32_t ris, uint32_t spatial, uint32_t flags) { g_ris = ris; g_spatial = spatial; g_flags = flags; }

void mb_set_history(float samples) { g_hist = samples; }

void mb_set_nee(int on) { g_nee = on; }

// ---- BVH over bounded primitives (H119) -----------------------------------------------
// Spheres and disks get exact AABBs; planes (unbounded) go to a separate list. Median split
// on the widest centroid axis, leaves of <= 4. Children are adjacent (left, left + 1).
// Node w-lanes hold uint bits: inner → (left, 0), leaf → (first, count). Rebuilt on every
// scene change (cheap for a few thousand primitives; animation rebuilds per frame).
typedef struct { float bmin[4], bmax[4]; } BNodeC;
typedef struct { uint32_t nodes, nplanes, on, pad; } BInfoC;
static id<MTLBuffer> g_bnodes, g_bidx, g_bplanes;
static BInfoC g_binfo = {0, 0, 1, 0};
static int g_bvh_on = 1;
static uint32_t g_bvh_bounded = 0;   // bounded primitives in the BVH
static BNodeC *b_nodes; static uint32_t b_nn; static uint32_t *b_idx;
static float (*b_lo)[3], (*b_hi)[3], (*b_cen)[3];
static int b_axis;

void mb_set_bvh(int on) { g_bvh_on = on; }

static int b_cmp(const void *x, const void *y) {
  float a = b_cen[*(const uint32_t *)x][b_axis], b = b_cen[*(const uint32_t *)y][b_axis];
  return (a > b) - (a < b);
}

static void b_build(uint32_t ni, uint32_t first, uint32_t cnt) {
  BNodeC *nd = &b_nodes[ni];
  float lo[3] = {1e30f, 1e30f, 1e30f}, hi[3] = {-1e30f, -1e30f, -1e30f};
  float clo[3] = {1e30f, 1e30f, 1e30f}, chi[3] = {-1e30f, -1e30f, -1e30f};
  for (uint32_t i = first; i < first + cnt; ++i) {
    uint32_t k = b_idx[i];
    for (int a = 0; a < 3; ++a) {
      lo[a] = fminf(lo[a], b_lo[k][a]); hi[a] = fmaxf(hi[a], b_hi[k][a]);
      clo[a] = fminf(clo[a], b_cen[k][a]); chi[a] = fmaxf(chi[a], b_cen[k][a]);
    }
  }
  for (int a = 0; a < 3; ++a) { nd->bmin[a] = lo[a]; nd->bmax[a] = hi[a]; }
  int axis = 0;
  for (int a = 1; a < 3; ++a) if (chi[a] - clo[a] > chi[axis] - clo[axis]) axis = a;
  if (cnt <= 4 || chi[axis] - clo[axis] <= 0.0f) {
    memcpy(&nd->bmin[3], &first, 4); memcpy(&nd->bmax[3], &cnt, 4);
    return;
  }
  b_axis = axis;
  qsort(&b_idx[first], cnt, sizeof(uint32_t), b_cmp);
  uint32_t left = b_nn; b_nn += 2;
  uint32_t zero = 0;
  memcpy(&nd->bmin[3], &left, 4); memcpy(&nd->bmax[3], &zero, 4);
  uint32_t mid = cnt / 2;
  b_build(left, first, mid);
  b_build(left + 1, first + mid, cnt - mid);
}

// ---- Coplanar light grid (H121, port of H39 native.m) -------------------------------------
// When every prefix light is a disk in one plane, a 2D grid holds them and the BVH / linear
// scan skip them (kernel.metal, LG). Cells as in H39: nx = nz = 4/8/16 by light count; a light
// is listed in every cell its bounds (radius + margin) touch. The grid only selects candidates.
typedef struct { float n[4], g[4], d[4]; uint32_t ui[4]; } LGC;   // = kernel LG, 64 bytes
static LGC g_lgc;
static id<MTLBuffer> g_lgstart, g_lglist;
static int g_lg_flag = 1;     // mb_set_lightgrid
static int g_lg_active = 0;   // grid in use: the prefix lights are skipped by BVH and linear scan

static float lg_dot(const Prim *p) { return p->n[0] * p->c[0] + p->n[1] * p->c[1] + p->n[2] * p->c[2]; }
static int lg_clamp(int v, uint32_t n) { return v < 0 ? 0 : (v >= (int)n ? (int)n - 1 : v); }

static void build_lightgrid(const float *prims, uint32_t count) {
  const Prim *p = (const Prim *)prims;
  uint32_t nl = g_nlights;
  int ok = nl > 0 && nl <= count;
  for (uint32_t k = 0; k < nl && ok; ++k) {
    if (p[k].a[0] != 2.0f) ok = 0;   // disks only
    if (k > 0 && (p[k].n[0] != p[0].n[0] || p[k].n[1] != p[0].n[1] || p[k].n[2] != p[0].n[2] ||
                  lg_dot(&p[k]) != lg_dot(&p[0])))
      ok = 0;                        // one plane only
  }
  memset(&g_lgc, 0, sizeof g_lgc);
  g_lg_active = 0;
  if (!ok) {   // fall back: the prefix lights stay in the BVH / linear scan
    uint32_t zero = 0;
    g_lgstart = [g_dev newBufferWithBytes:&zero length:4 options:MTLResourceStorageModeShared];
    g_lglist = [g_dev newBufferWithBytes:&zero length:4 options:MTLResourceStorageModeShared];
    return;
  }
  float x0 = 1e30f, x1 = -1e30f, z0 = 1e30f, z1 = -1e30f;
  for (uint32_t k = 0; k < nl; ++k) {
    float r = p[k].a[2];
    x0 = fminf(x0, p[k].c[0] - r); x1 = fmaxf(x1, p[k].c[0] + r);
    z0 = fminf(z0, p[k].c[2] - r); z1 = fmaxf(z1, p[k].c[2] + r);
  }
  uint32_t n = nl <= 1 ? 1 : (nl <= 8 ? 4 : (nl <= 32 ? 8 : 16));
  float cx = (x1 - x0) / n + 1e-6f, cz = (z1 - z0) / n + 1e-6f;
  uint32_t nc = n * n;
  uint32_t *cnt = calloc(nc, sizeof(uint32_t));
  uint32_t *fill = calloc(nc, sizeof(uint32_t));
  uint32_t *start = malloc(sizeof(uint32_t) * (nc + 1));
  int *rg = malloc(sizeof(int) * 4 * nl);   // per light: ix0, ix1, iz0, iz1
  for (uint32_t k = 0; k < nl; ++k) {
    float r = p[k].a[2] + 1e-3f;   // margin against rounding in the kernel's cell lookup
    int *q = rg + 4 * k;
    q[0] = lg_clamp((int)floorf((p[k].c[0] - r - x0) / cx), n);
    q[1] = lg_clamp((int)floorf((p[k].c[0] + r - x0) / cx), n);
    q[2] = lg_clamp((int)floorf((p[k].c[2] - r - z0) / cz), n);
    q[3] = lg_clamp((int)floorf((p[k].c[2] + r - z0) / cz), n);
    for (int iz = q[2]; iz <= q[3]; ++iz)
      for (int ix = q[0]; ix <= q[1]; ++ix) cnt[iz * n + ix]++;
  }
  start[0] = 0;
  for (uint32_t c = 0; c < nc; ++c) start[c + 1] = start[c] + cnt[c];
  uint32_t *list = malloc(sizeof(uint32_t) * (start[nc] ? start[nc] : 1));
  for (uint32_t k = 0; k < nl; ++k) {
    int *q = rg + 4 * k;
    for (int iz = q[2]; iz <= q[3]; ++iz)
      for (int ix = q[0]; ix <= q[1]; ++ix) {
        uint32_t c = (uint32_t)(iz * n + ix);
        list[start[c] + fill[c]++] = k;
      }
  }
  g_lgstart = [g_dev newBufferWithBytes:start length:sizeof(uint32_t) * (nc + 1) options:MTLResourceStorageModeShared];
  g_lglist = [g_dev newBufferWithBytes:list length:sizeof(uint32_t) * (start[nc] ? start[nc] : 1) options:MTLResourceStorageModeShared];
  free(cnt); free(fill); free(start); free(list); free(rg);
  for (int a = 0; a < 3; ++a) g_lgc.n[a] = p[0].n[a];
  g_lgc.d[0] = lg_dot(&p[0]);
  g_lgc.g[0] = x0; g_lgc.g[1] = z0; g_lgc.g[2] = cx; g_lgc.g[3] = cz;
  g_lg_active = g_lg_flag ? 1 : 0;
  g_lgc.ui[0] = n; g_lgc.ui[1] = n; g_lgc.ui[2] = nl; g_lgc.ui[3] = (uint32_t)g_lg_active;
}

static void build_bvh(const float *prims, uint32_t count) {
  typedef struct { float a[4], c[4], n[4], col[4], emit[4]; } P;
  const P *p = (const P *)prims;
  uint32_t nb = 0, np = 0;
  uint32_t *planes = malloc(sizeof(uint32_t) * (count + 1));
  free(b_idx); free(b_lo); free(b_hi); free(b_cen); free(b_nodes);
  b_idx = malloc(sizeof(uint32_t) * (count + 1));
  b_lo = malloc(sizeof(float[3]) * (count + 1)); b_hi = malloc(sizeof(float[3]) * (count + 1));
  b_cen = malloc(sizeof(float[3]) * (count + 1));
  for (uint32_t k = 0; k < count; ++k) {
    if (g_lg_active && k < g_nlights) continue;   // H121: lights live in the grid
    float kind = p[k].a[0], r = p[k].a[2];
    if (kind == 1.0f) { planes[np++] = k; continue; }
    for (int a = 0; a < 3; ++a) {
      float ext = kind == 0.0f ? r : r * sqrtf(fmaxf(0.0f, 1.0f - p[k].n[a] * p[k].n[a]));
      ext += 1e-3f;   // never a zero-thickness box (disks are flat)
      b_lo[k][a] = p[k].c[a] - ext; b_hi[k][a] = p[k].c[a] + ext; b_cen[k][a] = p[k].c[a];
    }
    b_idx[nb++] = k;
  }
  b_nodes = malloc(sizeof(BNodeC) * (2 * nb + 2));
  b_nn = 0;
  if (nb > 0) { b_nn = 1; b_build(0, 0, nb); }
  g_bnodes = [g_dev newBufferWithBytes:b_nodes length:sizeof(BNodeC) * (b_nn ? b_nn : 1) options:MTLResourceStorageModeShared];
  g_bidx = [g_dev newBufferWithBytes:b_idx length:sizeof(uint32_t) * (nb ? nb : 1) options:MTLResourceStorageModeShared];
  g_bplanes = [g_dev newBufferWithBytes:planes length:sizeof(uint32_t) * (np ? np : 1) options:MTLResourceStorageModeShared];
  g_binfo.nodes = b_nn; g_binfo.nplanes = np; g_bvh_bounded = nb;
  free(planes);
}

static void cam_from(Cam *c, const float cam[14]) {
  for (int i = 0; i < 3; ++i) {
    c->pos[i] = cam[i]; c->fwd[i] = cam[3 + i]; c->right[i] = cam[6 + i]; c->up[i] = cam[9 + i];
  }
  c->pos[3] = c->fwd[3] = c->right[3] = c->up[3] = 0;
}

static id<MTLTexture> make_tex(MTLPixelFormat f, uint32_t w, uint32_t h) {
  MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
  d.storageMode = MTLStorageModePrivate;
  d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
  return [g_dev newTextureWithDescriptor:d];
}

static void alloc_targets(uint32_t w, uint32_t h) {
  g_w = w; g_h = h;
  g_accum = [g_dev newBufferWithLength:(size_t)w * h * 16 options:MTLResourceStorageModePrivate];
  g_out = [g_dev newBufferWithLength:(size_t)w * h * 4 options:MTLResourceStorageModeShared];
  g_ids = [g_dev newBufferWithLength:(size_t)w * h * 4 options:MTLResourceStorageModePrivate];
  g_ctex = make_tex(MTLPixelFormatRGBA8Unorm, w, h);
  g_dtex = make_tex(MTLPixelFormatR32Float, w, h);
  g_mtex = make_tex(MTLPixelFormatRG16Float, w, h);
  // H46 reprojection buffers live here too, so a resize (upscaling renders at a different
  // resolution) reallocates every per-pixel buffer together
  g_accum2 = [g_dev newBufferWithLength:(size_t)w * h * 16 options:MTLResourceStorageModePrivate];
  for (int i = 0; i < 2; ++i) {
    g_gpos[i] = [g_dev newBufferWithLength:(size_t)w * h * 16 options:MTLResourceStorageModePrivate];
    g_gnrm[i] = [g_dev newBufferWithLength:(size_t)w * h * 16 options:MTLResourceStorageModePrivate];
  }
  g_cur = 0; g_reproj_prev = 0;
}

const char *mb_resize(uint32_t w, uint32_t h) {
  if (!g_dev) return "mb_resize before mb_init";
  @autoreleasepool { alloc_targets(w, h); }
  return NULL;
}

void mb_set_aux(uint32_t mode, float jx, float jy, const float prev_cam[14]) {
  g_aux.mode = mode; g_aux.jx = jx; g_aux.jy = jy; g_aux.zfar = 400.0f;
  if (prev_cam) cam_from(&g_aux.prev, prev_cam);
}

void *mb_device(void) { return (__bridge void *)g_dev; }
void *mb_queue(void) { return (__bridge void *)g_q; }
void *mb_color_tex(void) { return (__bridge void *)g_ctex; }
void *mb_depth_tex(void) { return (__bridge void *)g_dtex; }
void *mb_motion_tex(void) { return (__bridge void *)g_mtex; }

const char *mb_init(const char *kernel_src, const float *prims, uint32_t count, uint32_t w, uint32_t h) {
  @autoreleasepool {
    g_dev = MTLCreateSystemDefaultDevice();
    if (!g_dev) return "no Metal device";
    NSError *err = nil;
    MTLCompileOptions *opts = [MTLCompileOptions new];
    opts.mathMode = MTLMathModeFast;
    id<MTLLibrary> lib = [g_dev newLibraryWithSource:[NSString stringWithUTF8String:kernel_src]
                                             options:opts error:&err];
    if (!lib) { snprintf(g_err, sizeof g_err, "%s", err.localizedDescription.UTF8String); return g_err; }
    g_pso = [g_dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"trace"] error:&err];
    if (!g_pso) { snprintf(g_err, sizeof g_err, "%s", err.localizedDescription.UTF8String); return g_err; }
    g_q = [g_dev newCommandQueue];
    g_count = count;
    memset(&g_aux, 0, sizeof g_aux);
    const Prim *p = (const Prim *)prims;
    g_nlights = 0;  // length of the emissive prefix (same rule as Fast.countLights)
    while (g_nlights < count && (p[g_nlights].emit[0] != 0 || p[g_nlights].emit[1] != 0 || p[g_nlights].emit[2] != 0))
      ++g_nlights;
    g_scene = [g_dev newBufferWithBytes:prims length:sizeof(Prim) * count options:MTLResourceStorageModeShared];
    build_lightgrid(prims, count);
    build_bvh(prims, count);
    alloc_targets(w, h);
    g_movers = [g_dev newBufferWithLength:16 * 64 options:MTLResourceStorageModeShared];
  }
  return NULL;
}

void mb_render(const float cam[14], uint32_t accum, uint32_t seed, uint32_t spp, uint32_t depth, float clamp_max) {
  @autoreleasepool {
    Cam c;
    cam_from(&c, cam);
    Uni u = {g_w, g_h, seed, accum, spp, g_count, depth, (g_nee ? g_nlights : 0u), cam[12], cam[13], g_hist, clamp_max,
             g_ris, g_spatial, g_flags, g_nmov};
    // Reprojection: read last frame's accumulator (A or B), write the other; the first frame
    // after switching on (or any accum == 0) starts fresh, so stale buffers are never read.
    int reproj = (g_flags & 2u) != 0;
    id<MTLBuffer> accIn = g_accum, accOut = g_accum;
    if (reproj) {
      if (!g_reproj_prev) accum = 0;
      accIn = (g_cur == 0) ? g_accum : g_accum2;      // last frame's output
      accOut = (g_cur == 0) ? g_accum2 : g_accum;
      u.accum = accum;
    }
    id<MTLCommandBuffer> cb = [g_q commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:g_pso];
    [enc setBuffer:g_scene offset:0 atIndex:0];
    [enc setBytes:&c length:sizeof c atIndex:1];
    [enc setBytes:&u length:sizeof u atIndex:2];
    [enc setBuffer:accOut offset:0 atIndex:3];
    [enc setBuffer:g_out offset:0 atIndex:4];
    [enc setBuffer:g_ids offset:0 atIndex:5];
    [enc setBuffer:g_movers offset:0 atIndex:6];
    // On the GPU a linear scan is perfectly coherent (every thread tests the same primitive),
    // while BVH traversal diverges. H119 measured: 1007 prims 3.2x faster, 140 prims 1.25x,
    // 44 prims 0.65x (slower). So the BVH is used only from 100 bounded primitives up.
    BInfoC bi = g_binfo; bi.on = (g_bvh_on && g_bvh_bounded >= 100) ? 1u : 0u;
    [enc setBytes:&bi length:sizeof bi atIndex:7];
    [enc setBuffer:g_bnodes offset:0 atIndex:8];
    [enc setBuffer:g_bidx offset:0 atIndex:9];
    [enc setBuffer:g_bplanes offset:0 atIndex:10];
    [enc setBytes:&g_lgc length:sizeof g_lgc atIndex:11];
    [enc setBuffer:g_lgstart offset:0 atIndex:12];
    [enc setBuffer:g_lglist offset:0 atIndex:13];
    [enc setBuffer:accIn offset:0 atIndex:14];
    [enc setBytes:&g_prevCam length:sizeof g_prevCam atIndex:15];
    int nxt = 1 - g_cur;   // this frame's records go to the other slot than last frame's
    [enc setBuffer:g_gpos[nxt] offset:0 atIndex:16];
    [enc setBuffer:g_gnrm[nxt] offset:0 atIndex:17];
    [enc setBuffer:g_gpos[g_cur] offset:0 atIndex:18];
    [enc setBuffer:g_gnrm[g_cur] offset:0 atIndex:19];
    [enc setBytes:&g_aux length:sizeof g_aux atIndex:20];
    [enc setTexture:g_ctex atIndex:0];
    [enc setTexture:g_dtex atIndex:1];
    [enc setTexture:g_mtex atIndex:2];
    [enc dispatchThreads:MTLSizeMake(g_w, g_h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    g_prevCam = c;
    if (reproj) g_cur = nxt;   // the record slot just written becomes "previous"
    g_reproj_prev = reproj;
  }
}

void mb_set_scene(const float *prims, uint32_t count) {
  @autoreleasepool {
    const Prim *p = (const Prim *)prims;
    if (count != g_count || !g_scene)
      g_scene = [g_dev newBufferWithLength:sizeof(Prim) * (count ? count : 1) options:MTLResourceStorageModeShared];
    memcpy(g_scene.contents, prims, sizeof(Prim) * count);
    g_count = count;
    g_nlights = 0;
    while (g_nlights < count && (p[g_nlights].emit[0] != 0 || p[g_nlights].emit[1] != 0 || p[g_nlights].emit[2] != 0))
      ++g_nlights;
    build_lightgrid(prims, count);
    build_bvh(prims, count);
  }
}

void mb_set_movers(const float *bounds, uint32_t n) {
  if (n > 64) n = 64;
  if (g_movers && n) memcpy(g_movers.contents, bounds, 16 * n);
  g_nmov = n;
}

// H121: light grid on (default) or off. Toggling rebuilds the grid and the BVH (lights move
// between the grid and the BVH / linear scan).
void mb_set_lightgrid(int on) {
  g_lg_flag = on ? 1 : 0;
  if (!g_scene || g_count == 0) return;
  build_lightgrid((const float *)g_scene.contents, g_count);
  build_bvh((const float *)g_scene.contents, g_count);
}

const void *mb_output(void) { return g_out ? g_out.contents : NULL; }
