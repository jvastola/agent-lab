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
static uint32_t g_nmov = 0;
static uint32_t g_w, g_h, g_count;
static uint32_t g_nlights = 0;   // NEE: the scene lists its lights first
static char g_err[512];
static int g_nee = 1;
static float g_hist = 0;
static uint32_t g_ris = 0, g_spatial = 0, g_flags = 1;

void mb_set_options(uint32_t ris, uint32_t spatial, uint32_t flags) { g_ris = ris; g_spatial = spatial; g_flags = flags; }

void mb_set_history(float samples) { g_hist = samples; }

void mb_set_nee(int on) { g_nee = on; }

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
    g_w = w; g_h = h; g_count = count;
    const Prim *p = (const Prim *)prims;
    g_nlights = 0;  // length of the emissive prefix (same rule as Fast.countLights)
    while (g_nlights < count && (p[g_nlights].emit[0] != 0 || p[g_nlights].emit[1] != 0 || p[g_nlights].emit[2] != 0))
      ++g_nlights;
    g_scene = [g_dev newBufferWithBytes:prims length:sizeof(Prim) * count options:MTLResourceStorageModeShared];
    g_accum = [g_dev newBufferWithLength:(size_t)w * h * 16 options:MTLResourceStorageModePrivate];
    g_out = [g_dev newBufferWithLength:(size_t)w * h * 4 options:MTLResourceStorageModeShared];
    g_ids = [g_dev newBufferWithLength:(size_t)w * h * 4 options:MTLResourceStorageModePrivate];
    g_movers = [g_dev newBufferWithLength:16 * 64 options:MTLResourceStorageModeShared];
  }
  return NULL;
}

void mb_render(const float cam[14], uint32_t accum, uint32_t seed, uint32_t spp, uint32_t depth, float clamp_max) {
  @autoreleasepool {
    Cam c;
    for (int i = 0; i < 3; ++i) {
      c.pos[i] = cam[i]; c.fwd[i] = cam[3 + i]; c.right[i] = cam[6 + i]; c.up[i] = cam[9 + i];
    }
    c.pos[3] = c.fwd[3] = c.right[3] = c.up[3] = 0;
    Uni u = {g_w, g_h, seed, accum, spp, g_count, depth, (g_nee ? g_nlights : 0u), cam[12], cam[13], g_hist, clamp_max,
             g_ris, g_spatial, g_flags, g_nmov};
    id<MTLCommandBuffer> cb = [g_q commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:g_pso];
    [enc setBuffer:g_scene offset:0 atIndex:0];
    [enc setBytes:&c length:sizeof c atIndex:1];
    [enc setBytes:&u length:sizeof u atIndex:2];
    [enc setBuffer:g_accum offset:0 atIndex:3];
    [enc setBuffer:g_out offset:0 atIndex:4];
    [enc setBuffer:g_ids offset:0 atIndex:5];
    [enc setBuffer:g_movers offset:0 atIndex:6];
    [enc dispatchThreads:MTLSizeMake(g_w, g_h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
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
  }
}

void mb_set_movers(const float *bounds, uint32_t n) {
  if (n > 64) n = 64;
  if (g_movers && n) memcpy(g_movers.contents, bounds, 16 * n);
  g_nmov = n;
}

const void *mb_output(void) { return g_out ? g_out.contents : NULL; }
