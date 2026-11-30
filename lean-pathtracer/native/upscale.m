#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#include <stdio.h>
#include "metal_backend.h"
#include "upscale.h"

static id<MTLFXSpatialScaler> g_sp;
static id<MTLFXTemporalScaler> g_tp;
static id<MTLTexture> g_otex;
static id<MTLBuffer> g_obuf;
static uint32_t g_ow, g_oh;
static char g_uerr[512];

uint32_t up_supported(void) {
  uint32_t r = 0;
  @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) return 0;
    // weakly linked: the classes are nil on an OS without MetalFX
    Class sc = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
    Class tc = NSClassFromString(@"MTLFXTemporalScalerDescriptor");
    if (sc && [MTLFXSpatialScalerDescriptor supportsDevice:dev]) r |= 1;
    if (tc && [MTLFXTemporalScalerDescriptor supportsDevice:dev]) r |= 2;
  }
  return r;
}

void up_destroy(void) { g_sp = nil; g_tp = nil; g_otex = nil; g_obuf = nil; }

const char *up_create(int kind, uint32_t iw, uint32_t ih, uint32_t ow, uint32_t oh) {
  @autoreleasepool {
    up_destroy();
    if (!(up_supported() & (uint32_t)kind)) return "MetalFX scaler not supported on this device";
    id<MTLDevice> dev = (__bridge id<MTLDevice>)mb_device();
    if (!dev) return "no Metal backend (call mb_init first)";
    MTLTextureUsage ousage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    if (kind == 1) {
      MTLFXSpatialScalerDescriptor *d = [MTLFXSpatialScalerDescriptor new];
      d.colorTextureFormat = MTLPixelFormatRGBA8Unorm; d.outputTextureFormat = MTLPixelFormatRGBA8Unorm;
      d.inputWidth = iw; d.inputHeight = ih; d.outputWidth = ow; d.outputHeight = oh;
      d.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;   // sqrt-gamma input
      g_sp = [d newSpatialScalerWithDevice:dev];
      if (!g_sp) return "newSpatialScalerWithDevice failed";
      ousage |= g_sp.outputTextureUsage;
    } else {
      MTLFXTemporalScalerDescriptor *d = [MTLFXTemporalScalerDescriptor new];
      d.colorTextureFormat = MTLPixelFormatRGBA8Unorm; d.outputTextureFormat = MTLPixelFormatRGBA8Unorm;
      d.depthTextureFormat = MTLPixelFormatR32Float; d.motionTextureFormat = MTLPixelFormatRG16Float;
      d.inputWidth = iw; d.inputHeight = ih; d.outputWidth = ow; d.outputHeight = oh;
      d.autoExposureEnabled = NO;
      g_tp = [d newTemporalScalerWithDevice:dev];
      if (!g_tp) return "newTemporalScalerWithDevice failed (depth/motion format rejected?)";
      g_tp.depthReversed = NO;
      ousage |= g_tp.outputTextureUsage;
    }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                   width:ow height:oh mipmapped:NO];
    td.storageMode = MTLStorageModePrivate; td.usage = ousage;
    g_otex = [dev newTextureWithDescriptor:td];
    g_obuf = [dev newBufferWithLength:(size_t)ow * oh * 4 options:MTLResourceStorageModeShared];
    g_ow = ow; g_oh = oh;
  }
  return NULL;
}

const char *up_run(float jx, float jy, float mv_sx, float mv_sy, int reset) {
  @autoreleasepool {
    if (!g_sp && !g_tp) return "no scaler";
    id<MTLCommandQueue> q = (__bridge id<MTLCommandQueue>)mb_queue();
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLTexture> col = (__bridge id<MTLTexture>)mb_color_tex();
    if (g_sp) {
      g_sp.colorTexture = col; g_sp.outputTexture = g_otex;
      g_sp.inputContentWidth = col.width; g_sp.inputContentHeight = col.height;
      [g_sp encodeToCommandBuffer:cb];
    } else {
      g_tp.colorTexture = col;
      g_tp.depthTexture = (__bridge id<MTLTexture>)mb_depth_tex();
      g_tp.motionTexture = (__bridge id<MTLTexture>)mb_motion_tex();
      g_tp.outputTexture = g_otex;
      g_tp.inputContentWidth = col.width; g_tp.inputContentHeight = col.height;
      g_tp.jitterOffsetX = jx; g_tp.jitterOffsetY = jy;
      g_tp.motionVectorScaleX = mv_sx; g_tp.motionVectorScaleY = mv_sy;
      g_tp.reset = reset != 0;
      [g_tp encodeToCommandBuffer:cb];
    }
    id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
    [bl copyFromTexture:g_otex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
             sourceSize:MTLSizeMake(g_ow, g_oh, 1) toBuffer:g_obuf destinationOffset:0
      destinationBytesPerRow:(size_t)g_ow * 4 destinationBytesPerImage:(size_t)g_ow * g_oh * 4];
    [bl endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
      snprintf(g_uerr, sizeof g_uerr, "command buffer failed: %s", cb.error.localizedDescription.UTF8String);
      return g_uerr;
    }
  }
  return NULL;
}

const void *up_output(void) { return g_obuf ? g_obuf.contents : NULL; }
