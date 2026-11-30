// Rasterized G-buffer (H47/H48). Objective-C, plain C API (see raster.h).
//
// Metal path: one render pass draws every primitive as a screen-space quad
// (planes: one fullscreen triangle); the fragment shader solves the exact
// ray-primitive intersection and discards misses, with d = t/(t+1000) + Less
// resolving overlaps in primitive order. The compute baseline casts the
// pixel-center ray and takes the closest hit. CPU fallback (backend 1):
// software raster over the same quads (per-bbox exact solve + depth test)
// and a plain center-ray loop, sharing the projection/intersection code.
#import <Metal/Metal.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include "raster.h"
#include "lean/lean.h"

typedef struct { float a[4], c[4], n[4], col[4], emit[4]; } RPrim; // 20 floats, matches Lean stride
// Must match `struct Cam { float4 pos, fwd, right, up; }` in raster.metal: four float4 = 64 bytes.
// (Bug fixed 2026-11-29: this was float[3] x4 + 2 floats = 56 bytes, so the GPU read every vector
// at a shifted offset and the last 8 bytes from uninitialized memory: nondeterministic results.)
typedef struct { float pos[4], fwd[4], right[4], up[4]; float tanHalf, aspect; } RCam;
typedef struct { float pos[4], fwd[4], right[4], up[4]; } RCamGPU;
_Static_assert(sizeof(RCamGPU) == 64, "RCamGPU must match Metal struct Cam (4 x float4)");
typedef struct { uint32_t w, h, count; float tanHalf, aspect; } RUni;
typedef struct { float ndc[2]; uint32_t prim, pad; } RVert; // 16 bytes
_Static_assert(sizeof(RVert) == 16, "RVert must match the 16-byte vertex descriptor stride");

static uint32_t g_w, g_h, g_count;
static RPrim *g_scene;
static uint32_t *g_ids[2];
static float *g_depths[2], *g_normals[2];

static id<MTLDevice> g_dev;
static id<MTLCommandQueue> g_q;
static id<MTLRenderPipelineState> g_rpso;
static id<MTLComputePipelineState> g_cpso;
static id<MTLBuffer> g_mscene, g_mids, g_mdata, g_mvert;
static id<MTLDepthStencilState> g_ds;
static id<MTLTexture> g_idTex, g_dataTex, g_depthTex;
static char g_err[512];

int raster_has_metal(void) { return g_dev != nil; }
uint32_t raster_width(void) { return g_w; }
uint32_t raster_height(void) { return g_h; }
const uint32_t *raster_ids(int mode) { return g_ids[mode & 1]; }
const float *raster_depths(int mode) { return g_depths[mode & 1]; }
const float *raster_normals(int mode) { return g_normals[mode & 1]; }

// ---- shared math (float, matches kernel.metal/natvie.m) ----

static inline float rdot(const float *a, float x, float y, float z) {
  return a[0] * x + a[1] * y + a[2] * z;
}

static inline float r_isect(const RPrim *p, const float o[3], const float d[3]) {
  const float eps = 1e-3f;
  if (p->a[0] == 0.0f) {
    float ocx = o[0] - p->c[0], ocy = o[1] - p->c[1], ocz = o[2] - p->c[2];
    float r = p->a[2], b = ocx * d[0] + ocy * d[1] + ocz * d[2];
    float disc = b * b - (ocx * ocx + ocy * ocy + ocz * ocz - r * r);
    if (disc < 0) return 0;
    float sq = sqrtf(disc), t = -b - sq;
    if (t > eps) return t;
    t = -b + sq; return t > eps ? t : 0;
  }
  float denom = rdot(p->n, d[0], d[1], d[2]);
  if (fabsf(denom) < 1e-9f) return 0;
  float dd = p->a[0] == 1.0f ? p->a[3] : rdot(p->n, p->c[0], p->c[1], p->c[2]);
  float t = (dd - rdot(p->n, o[0], o[1], o[2])) / denom;
  if (t <= eps) return 0;
  if (p->a[0] == 1.0f) return t;
  float qx = o[0] + t * d[0] - p->c[0], qy = o[1] + t * d[1] - p->c[1], qz = o[2] + t * d[2] - p->c[2];
  return qx * qx + qy * qy + qz * qz < p->a[2] * p->a[2] ? t : 0;
}

static inline void r_normal(const RPrim *p, const float hp[3], float n[3]) {
  if (p->a[0] == 0.0f) {
    n[0] = (hp[0] - p->c[0]) / p->a[2]; n[1] = (hp[1] - p->c[1]) / p->a[2]; n[2] = (hp[2] - p->c[2]) / p->a[2];
  } else { n[0] = p->n[0]; n[1] = p->n[1]; n[2] = p->n[2]; }
}

static inline void r_ray(const RCam *cam, float ndcX, float ndcY, float d[3]) {
  float sx = ndcX * cam->aspect * cam->tanHalf, sy = ndcY * cam->tanHalf;
  d[0] = cam->fwd[0] + sx * cam->right[0] + sy * cam->up[0];
  d[1] = cam->fwd[1] + sx * cam->right[1] + sy * cam->up[1];
  d[2] = cam->fwd[2] + sx * cam->right[2] + sy * cam->up[2];
  float il = 1 / sqrtf(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
  d[0] *= il; d[1] *= il; d[2] *= il;
}

// Pixel bbox of a primitive's screen-space quad (planes: fullscreen).
// Falls back to the whole screen when any bound corner is behind the near plane.
static void r_bbox(const RPrim *p, const RCam *cam, uint32_t w, uint32_t h,
                   uint32_t *x0, uint32_t *y0, uint32_t *x1, uint32_t *y1) {
  if (p->a[0] == 1.0f) { *x0 = 0; *y0 = 0; *x1 = w; *y1 = h; return; }
  float pts[8][3];
  int npts = 0;
  if (p->a[0] == 0.0f) {
    float r = p->a[2];
    for (int i = 0; i < 8; ++i)
      for (int j = 0; j < 3; ++j)
        pts[i][j] = p->c[j] + ((i >> j) & 1 ? r : -r);
    npts = 8;
  } else {
    float axx = fabsf(p->n[0]) > 0.1f ? 0 : 1, axy = fabsf(p->n[0]) > 0.1f ? 1 : 0;
    float ux = axy * p->n[2], uy = -axx * p->n[2], uz = axx * p->n[1] - axy * p->n[0];
    float ul = 1 / sqrtf(ux * ux + uy * uy + uz * uz);
    ux *= ul; uy *= ul; uz *= ul;
    float vx = p->n[1] * uz - p->n[2] * uy, vy = p->n[2] * ux - p->n[0] * uz,
          vz = p->n[0] * uy - p->n[1] * ux;
    float r = p->a[2];
    for (int i = 0; i < 4; ++i) {
      float s = (i & 1) ? r : -r, t = (i & 2) ? r : -r;
      pts[i][0] = p->c[0] + s * ux + t * vx;
      pts[i][1] = p->c[1] + s * uy + t * vy;
      pts[i][2] = p->c[2] + s * uz + t * vz;
    }
    npts = 4;
  }
  float mnx = 1e30f, mxx = -1e30f, mny = 1e30f, mxy = -1e30f;
  for (int i = 0; i < npts; ++i) {
    float vx = pts[i][0] - cam->pos[0], vy = pts[i][1] - cam->pos[1], vz = pts[i][2] - cam->pos[2];
    float z = vx * cam->fwd[0] + vy * cam->fwd[1] + vz * cam->fwd[2];
    if (z <= 0.05f) { *x0 = 0; *y0 = 0; *x1 = w; *y1 = h; return; }
    float x = vx * cam->right[0] + vy * cam->right[1] + vz * cam->right[2];
    float y = vx * cam->up[0] + vy * cam->up[1] + vz * cam->up[2];
    float nx = x / (z * cam->aspect * cam->tanHalf), ny = y / (z * cam->tanHalf);
    float px = (nx * 0.5f + 0.5f) * w, py = (0.5f - ny * 0.5f) * h;
    if (px < mnx) mnx = px; if (px > mxx) mxx = px;
    if (py < mny) mny = py; if (py > mxy) mxy = py;
  }
  int ix0 = (int)floorf(mnx - 2), iy0 = (int)floorf(mny - 2);
  int ix1 = (int)ceilf(mxx + 2), iy1 = (int)ceilf(mxy + 2);
  if (ix0 < 0) ix0 = 0; if (iy0 < 0) iy0 = 0;
  if (ix1 > (int)w) ix1 = w; if (iy1 > (int)h) iy1 = h;
  if (ix1 < ix0) ix1 = ix0; if (iy1 < iy0) iy1 = iy0;
  *x0 = (uint32_t)ix0; *y0 = (uint32_t)iy0; *x1 = (uint32_t)ix1; *y1 = (uint32_t)iy1;
}

static void load_cam(const float cam[14], RCam *c) {
  for (int i = 0; i < 3; ++i) {
    c->pos[i] = cam[i]; c->fwd[i] = cam[3 + i]; c->right[i] = cam[6 + i]; c->up[i] = cam[9 + i];
  }
  c->tanHalf = cam[12]; c->aspect = cam[13];
}

// ---- CPU fallback ----

static void cpu_raycast(const RCam *cam) {
  float o[3] = {cam->pos[0], cam->pos[1], cam->pos[2]};
  for (uint32_t y = 0; y < g_h; ++y) {
    float ndcY = 1.0f - ((float)y + 0.5f) / g_h * 2.0f;
    for (uint32_t x = 0; x < g_w; ++x) {
      float ndcX = ((float)x + 0.5f) / g_w * 2.0f - 1.0f;
      float d[3]; r_ray(cam, ndcX, ndcY, d);
      float best = 1e30f; uint32_t bid = 0;
      for (uint32_t k = 0; k < g_count; ++k) {
        float t = r_isect(&g_scene[k], o, d);
        if (t > 0 && t < best) { best = t; bid = k + 1; }
      }
      uint32_t pix = y * g_w + x;
      g_ids[1][pix] = bid;
      if (bid) {
        float hp[3] = {o[0] + best * d[0], o[1] + best * d[1], o[2] + best * d[2]};
        float n[3]; r_normal(&g_scene[bid - 1], hp, n);
        g_depths[1][pix] = best;
        g_normals[1][3 * pix] = n[0]; g_normals[1][3 * pix + 1] = n[1]; g_normals[1][3 * pix + 2] = n[2];
      } else {
        g_depths[1][pix] = 0;
        g_normals[1][3 * pix] = g_normals[1][3 * pix + 1] = g_normals[1][3 * pix + 2] = 0;
      }
    }
  }
}

// Software raster: per-primitive pixel bbox, exact single-prim solve, depth test.
static void cpu_raster(const RCam *cam) {
  size_t n = (size_t)g_w * g_h;
  memset(g_ids[0], 0, n * 4);
  for (size_t i = 0; i < n; ++i) g_depths[0][i] = 1e30f;
  memset(g_normals[0], 0, n * 3 * 4);
  float o[3] = {cam->pos[0], cam->pos[1], cam->pos[2]};
  for (uint32_t k = 0; k < g_count; ++k) {
    uint32_t x0, y0, x1, y1;
    r_bbox(&g_scene[k], cam, g_w, g_h, &x0, &y0, &x1, &y1);
    for (uint32_t y = y0; y < y1; ++y) {
      float ndcY = 1.0f - ((float)y + 0.5f) / g_h * 2.0f;
      for (uint32_t x = x0; x < x1; ++x) {
        float ndcX = ((float)x + 0.5f) / g_w * 2.0f - 1.0f;
        float d[3]; r_ray(cam, ndcX, ndcY, d);
        float t = r_isect(&g_scene[k], o, d);
        uint32_t pix = y * g_w + x;
        if (t > 0 && t < g_depths[0][pix]) {
          float hp[3] = {o[0] + t * d[0], o[1] + t * d[1], o[2] + t * d[2]};
          float nn[3]; r_normal(&g_scene[k], hp, nn);
          g_ids[0][pix] = k + 1; g_depths[0][pix] = t;
          g_normals[0][3 * pix] = nn[0]; g_normals[0][3 * pix + 1] = nn[1]; g_normals[0][3 * pix + 2] = nn[2];
        }
      }
    }
  }
  for (size_t i = 0; i < n; ++i)
    if (g_depths[0][i] == 1e30f) g_depths[0][i] = 0;
}

// ---- Metal ----

static const char *metal_setup(const char *src) {
  @autoreleasepool {
    g_dev = MTLCreateSystemDefaultDevice();
    if (!g_dev) return NULL; // no device: CPU fallback still works
    NSError *err = nil;
    MTLCompileOptions *opts = [MTLCompileOptions new];
    opts.mathMode = MTLMathModeFast;
    id<MTLLibrary> lib = [g_dev newLibraryWithSource:[NSString stringWithUTF8String:src]
                                             options:opts error:&err];
    if (!lib) { snprintf(g_err, sizeof g_err, "%s", err.localizedDescription.UTF8String); return g_err; }
    id<MTLFunction> vf = [lib newFunctionWithName:@"gbuf_vert"];
    id<MTLFunction> ff = [lib newFunctionWithName:@"gbuf_frag"];
    id<MTLFunction> cf = [lib newFunctionWithName:@"gbuf_trace"];
    if (!vf || !ff || !cf) { snprintf(g_err, sizeof g_err, "raster.metal: missing entry point"); return g_err; }
    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    vd.attributes[0].format = MTLVertexFormatFloat2; vd.attributes[0].offset = 0;
    vd.attributes[0].bufferIndex = 0;
    vd.attributes[1].format = MTLVertexFormatUInt; vd.attributes[1].offset = 8;
    vd.attributes[1].bufferIndex = 0;
    vd.layouts[0].stride = sizeof(RVert); vd.layouts[0].stepFunction = MTLVertexStepFunctionPerVertex;
    MTLRenderPipelineDescriptor *rp = [MTLRenderPipelineDescriptor new];
    rp.vertexFunction = vf; rp.fragmentFunction = ff;
    rp.vertexDescriptor = vd;
    rp.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    rp.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA32Float;
    rp.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    g_rpso = [g_dev newRenderPipelineStateWithDescriptor:rp error:&err];
    if (!g_rpso) { snprintf(g_err, sizeof g_err, "%s", err.localizedDescription.UTF8String); return g_err; }
    g_cpso = [g_dev newComputePipelineStateWithFunction:cf error:&err];
    if (!g_cpso) { snprintf(g_err, sizeof g_err, "%s", err.localizedDescription.UTF8String); return g_err; }
    g_q = [g_dev newCommandQueue];
    MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
    dd.depthCompareFunction = MTLCompareFunctionLess;
    dd.depthWriteEnabled = YES;
    g_ds = [g_dev newDepthStencilStateWithDescriptor:dd];
    MTLTextureDescriptor *td;
    td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint
                            width:g_w height:g_h mipmapped:NO];
    td.storageMode = MTLStorageModeShared; td.usage = MTLTextureUsageRenderTarget;
    g_idTex = [g_dev newTextureWithDescriptor:td];
    td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float
                            width:g_w height:g_h mipmapped:NO];
    td.storageMode = MTLStorageModeShared; td.usage = MTLTextureUsageRenderTarget;
    g_dataTex = [g_dev newTextureWithDescriptor:td];
    td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                            width:g_w height:g_h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageRenderTarget;
    g_depthTex = [g_dev newTextureWithDescriptor:td];
    g_mids = [g_dev newBufferWithLength:(size_t)g_w * g_h * 4 options:MTLResourceStorageModeShared];
    g_mdata = [g_dev newBufferWithLength:(size_t)g_w * g_h * 16 options:MTLResourceStorageModeShared];
    g_mvert = [g_dev newBufferWithLength:(size_t)(g_count * 6 + 3) * sizeof(RVert)
                                       options:MTLResourceStorageModeShared];
    if (!g_idTex || !g_dataTex || !g_depthTex || !g_mids || !g_mdata || !g_mvert) {
      snprintf(g_err, sizeof g_err, "raster.metal: resource allocation failed");
      return g_err;
    }
  }
  return NULL;
}

const char *raster_init(const char *src, const float *prims, uint32_t count, uint32_t w, uint32_t h) {
  g_w = w; g_h = h;
  size_t n = (size_t)w * h;
  for (int m = 0; m < 2; ++m) {
    free(g_ids[m]); free(g_depths[m]); free(g_normals[m]);
    g_ids[m] = malloc(n * 4); g_depths[m] = malloc(n * 4); g_normals[m] = malloc(n * 12);
    if (!g_ids[m] || !g_depths[m] || !g_normals[m]) return "raster_init: out of memory";
  }
  raster_set_scene(prims, count);
  g_dev = nil; g_q = nil; g_rpso = nil; g_cpso = nil;
  g_mscene = nil; g_mvert = nil; g_mids = nil; g_mdata = nil;
  g_idTex = nil; g_dataTex = nil; g_depthTex = nil;
  const char *e = metal_setup(src);
  if (e) return e;
  if (g_dev)
    g_mscene = [g_dev newBufferWithBytes:prims length:(size_t)(count ? count : 1) * 80
                                options:MTLResourceStorageModeShared];
  return NULL;
}

void raster_set_scene(const float *prims, uint32_t count) {
  free(g_scene);
  g_scene = malloc(sizeof(RPrim) * (count ? count : 1));
  memcpy(g_scene, prims, sizeof(RPrim) * count);
  g_count = count;
  if (g_dev) {
    @autoreleasepool {
      g_mscene = [g_dev newBufferWithBytes:prims length:(size_t)(count ? count : 1) * 80
                                      options:MTLResourceStorageModeShared];
      g_mvert = [g_dev newBufferWithLength:(size_t)(count * 6 + 3) * sizeof(RVert)
                                         options:MTLResourceStorageModeShared];
    }
  }
}

// Append one quad (two triangles) covering the pixel bbox, in NDC.
static void emit_quad(RVert *v, size_t *nv, uint32_t prim,
                      uint32_t x0, uint32_t y0, uint32_t x1, uint32_t y1,
                      uint32_t w, uint32_t h) {
  float ax = (float)x0 / w * 2 - 1, bx = (float)x1 / w * 2 - 1;
  float ay = 1 - (float)y0 / h * 2, by = 1 - (float)y1 / h * 2;
  float xs[6] = {ax, bx, bx, ax, bx, ax}, ys[6] = {ay, ay, by, ay, by, by};
  for (int i = 0; i < 6; ++i) {
    v[*nv].ndc[0] = xs[i]; v[*nv].ndc[1] = ys[i]; v[*nv].prim = prim; (*nv)++;
  }
}

static void metal_raster(const RCam *cam) {
  @autoreleasepool {
    RVert *v = (RVert *)g_mvert.contents;
    size_t nv = 0;
    for (uint32_t k = 0; k < g_count; ++k) {
      if (g_scene[k].a[0] == 1.0f) {
        // fullscreen triangle
        float xs[3] = {-1, 3, -1}, ys[3] = {-1, -1, 3};
        for (int i = 0; i < 3; ++i) {
          v[nv].ndc[0] = xs[i]; v[nv].ndc[1] = ys[i]; v[nv].prim = k; nv++;
        }
      } else {
        uint32_t x0, y0, x1, y1;
        r_bbox(&g_scene[k], cam, g_w, g_h, &x0, &y0, &x1, &y1);
        if (x1 > x0 && y1 > y0) emit_quad(v, &nv, k, x0, y0, x1, y1, g_w, g_h);
      }
    }
    RCamGPU c = {{0}};   // zero-init: w components and padding are defined
    for (int i = 0; i < 3; ++i) {
      c.pos[i] = cam->pos[i]; c.fwd[i] = cam->fwd[i]; c.right[i] = cam->right[i]; c.up[i] = cam->up[i];
    }
    RUni u = {g_w, g_h, g_count, cam->tanHalf, cam->aspect};
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = g_idTex; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    rp.colorAttachments[1].texture = g_dataTex; rp.colorAttachments[1].loadAction = MTLLoadActionClear;
    rp.colorAttachments[1].storeAction = MTLStoreActionStore;
    rp.colorAttachments[1].clearColor = MTLClearColorMake(0, 0, 0, 0);
    rp.depthAttachment.texture = g_depthTex; rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.storeAction = MTLStoreActionDontCare;
    rp.depthAttachment.clearDepth = 1.0;
    id<MTLCommandBuffer> cb = [g_q commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    [enc setRenderPipelineState:g_rpso];
    [enc setDepthStencilState:g_ds];
    [enc setVertexBuffer:g_mvert offset:0 atIndex:0];
    [enc setVertexBuffer:g_mscene offset:0 atIndex:1];
    [enc setVertexBytes:&c length:sizeof c atIndex:2];
    [enc setVertexBytes:&u length:sizeof u atIndex:3];
    [enc setFragmentBuffer:g_mscene offset:0 atIndex:0];
    [enc setFragmentBytes:&c length:sizeof c atIndex:1];
    [enc setFragmentBytes:&u length:sizeof u atIndex:2];
    // depth Less, write on: default depth-stencil state with compare Less.
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:nv];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    // read back both render targets into this mode's buffers
    MTLRegion reg = MTLRegionMake2D(0, 0, g_w, g_h);
    [g_idTex getBytes:g_ids[0] bytesPerRow:g_w * 4 fromRegion:reg mipmapLevel:0];
    size_t n = (size_t)g_w * g_h;
    float *tmp = malloc(n * 16);
    [g_dataTex getBytes:tmp bytesPerRow:g_w * 16 fromRegion:reg mipmapLevel:0];
    for (size_t i = 0; i < n; ++i) {
      g_depths[0][i] = tmp[4 * i];
      g_normals[0][3 * i] = tmp[4 * i + 1];
      g_normals[0][3 * i + 1] = tmp[4 * i + 2];
      g_normals[0][3 * i + 2] = tmp[4 * i + 3];
    }
    free(tmp);
  }
}

static void metal_raycast(const RCam *cam) {
  @autoreleasepool {
    RCamGPU c = {{0}};   // zero-init: w components and padding are defined
    for (int i = 0; i < 3; ++i) {
      c.pos[i] = cam->pos[i]; c.fwd[i] = cam->fwd[i]; c.right[i] = cam->right[i]; c.up[i] = cam->up[i];
    }
    RUni u = {g_w, g_h, g_count, cam->tanHalf, cam->aspect};
    id<MTLCommandBuffer> cb = [g_q commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:g_cpso];
    [enc setBuffer:g_mscene offset:0 atIndex:0];
    [enc setBytes:&c length:sizeof c atIndex:1];
    [enc setBytes:&u length:sizeof u atIndex:2];
    [enc setBuffer:g_mids offset:0 atIndex:3];
    [enc setBuffer:g_mdata offset:0 atIndex:4];
    [enc dispatchThreads:MTLSizeMake(g_w, g_h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    size_t n = (size_t)g_w * g_h;
    memcpy(g_ids[1], g_mids.contents, n * 4);
    float *d = (float *)g_mdata.contents;
    for (size_t i = 0; i < n; ++i) {
      g_depths[1][i] = d[4 * i];
      g_normals[1][3 * i] = d[4 * i + 1];
      g_normals[1][3 * i + 1] = d[4 * i + 2];
      g_normals[1][3 * i + 2] = d[4 * i + 3];
    }
  }
}

void raster_run(int backend, int mode, const float cam[14]) {
  RCam c; load_cam(cam, &c);
  if (backend == 0 && g_dev) {
    if (mode == 0) metal_raster(&c); else metal_raycast(&c);
  } else {
    if (mode == 0) cpu_raster(&c); else cpu_raycast(&c);
  }
}

// ---- Lean FFI ----

static lean_obj_res io_unit(void) { return lean_io_result_mk_ok(lean_box(0)); }
static lean_obj_res io_err(const char *msg) {
  return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(msg)));
}

lean_obj_res pt_raster_has_metal(void) {
  if (!g_dev) {
    @autoreleasepool {
      if (MTLCreateSystemDefaultDevice()) return lean_io_result_mk_ok(lean_box(1));
    }
    return lean_io_result_mk_ok(lean_box(0));
  }
  return lean_io_result_mk_ok(lean_box(1));
}

lean_obj_res pt_raster_init(b_lean_obj_arg src, b_lean_obj_arg scene, uint32_t w, uint32_t h) {
  size_t n = lean_sarray_size(scene);
  double *d = lean_float_array_cptr(scene);
  float *f = malloc(sizeof(float) * (n ? n : 1));
  for (size_t i = 0; i < n; ++i) f[i] = (float)d[i];
  const char *e = raster_init(lean_string_cstr(src), f, (uint32_t)(n / 20), w, h);
  free(f);
  return e ? io_err(e) : io_unit();
}

lean_obj_res pt_raster_set_scene(b_lean_obj_arg scene) {
  size_t n = lean_sarray_size(scene);
  double *d = lean_float_array_cptr(scene);
  float *f = malloc(sizeof(float) * (n ? n : 1));
  for (size_t i = 0; i < n; ++i) f[i] = (float)d[i];
  raster_set_scene(f, (uint32_t)(n / 20));
  free(f);
  return io_unit();
}

lean_obj_res pt_raster_run(uint32_t backend, uint32_t mode, b_lean_obj_arg cam) {
  double *s = lean_float_array_cptr(cam);
  float c[14];
  for (int i = 0; i < 14; ++i) c[i] = (float)s[i];
  raster_run((int)backend, (int)mode, c);
  return io_unit();
}

lean_obj_res pt_raster_ids(uint32_t mode) {
  size_t n = (size_t)g_w * g_h * 4;
  lean_object *arr = lean_alloc_sarray(1, n, n);
  if (g_ids[mode & 1]) memcpy(lean_sarray_cptr(arr), g_ids[mode & 1], n);
  else memset(lean_sarray_cptr(arr), 0, n);
  return lean_io_result_mk_ok(arr);
}

lean_obj_res pt_raster_depths(uint32_t mode) {
  size_t n = (size_t)g_w * g_h;
  lean_object *arr = lean_alloc_sarray(sizeof(double), n, n);
  double *out = lean_float_array_cptr(arr);
  float *src = g_depths[mode & 1];
  for (size_t i = 0; i < n; ++i) out[i] = src ? src[i] : 0;
  return lean_io_result_mk_ok(arr);
}

lean_obj_res pt_raster_normals(uint32_t mode) {
  size_t n = (size_t)g_w * g_h * 3;
  lean_object *arr = lean_alloc_sarray(sizeof(double), n, n);
  double *out = lean_float_array_cptr(arr);
  float *src = g_normals[mode & 1];
  for (size_t i = 0; i < n; ++i) out[i] = src ? src[i] : 0;
  return lean_io_result_mk_ok(arr);
}
