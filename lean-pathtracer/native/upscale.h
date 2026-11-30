// MetalFX upscaling for the Metal path tracer (H50), behind a plain C API. Opt-in: nothing
// here runs unless a caller creates a scaler. The input textures come from metal_backend.m
// (mb_color_tex / mb_depth_tex / mb_motion_tex; enable them with mb_set_aux).
#pragma once
#include <stdint.h>

// Bit 0: MTLFXSpatialScaler usable on this device, bit 1: MTLFXTemporalScaler usable.
// 0 when MetalFX is missing (old OS, no device): callers fall back to native rendering.
uint32_t up_supported(void);

// kind 1 = spatial, 2 = temporal. in = path tracer target size (must match mb_init/mb_resize),
// out = upscaled size. Returns NULL on success, else an error message (valid until next call).
const char *up_create(int kind, uint32_t in_w, uint32_t in_h, uint32_t out_w, uint32_t out_h);

// Upscale the backend's last frame into the output buffer. jx/jy: the sub-pixel jitter used
// for that frame, in input pixels (temporal only); mv_sx/mv_sy: motion vector scale; reset = 1
// discards temporal history. Blocks until done. Returns NULL on success.
const char *up_run(float jx, float jy, float mv_sx, float mv_sy, int reset);

// Upscaled frame as out_w * out_h RGBA8 (CPU-visible; valid until the next up_create).
const void *up_output(void);

void up_destroy(void);
