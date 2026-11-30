// Metal compute backend behind a plain C API, shared by the Lean FFI glue (native.m:
// bench / check / offline) and the sdl-host window helper (in-process rendering for the
// real-time viewer). One implementation, so `pathtracer check` tests what the viewer runs.
#pragma once
#include <stdint.h>

// Scene layout: `count` primitives of 20 float32 each, same order as the Lean `Scene`
// (PathTracer/Scene.lean). The first emissive primitive is the NEE light.
// Returns NULL on success, otherwise an error message (valid until the next call).
const char *mb_init(const char *kernel_src, const float *prims, uint32_t count, uint32_t w, uint32_t h);

// cam: [pos xyz, fwd xyz, right xyz, up xyz, tanHalf, aspect] (14 floats).
// accum == 0 restarts accumulation. Blocks until the GPU finishes.
// clamp_max > 0 caps each sample's max channel (viewer firefly suppression; biased). 0 = off.
void mb_render(const float cam[14], uint32_t accum, uint32_t seed, uint32_t spp, uint32_t depth, float clamp_max);

// NEE on (default) or off; off makes BSDF light hits count everywhere (see Transport.lean).
void mb_set_nee(int on);

// Replace the scene (animation). Same layout as mb_init; the light prefix is recounted.
void mb_set_scene(const float *prims, uint32_t count);

// Accumulation history cap in samples (0 = unlimited). With objects moving, old samples are
// rescaled to weigh at most this many: a rolling window instead of a full reset.
void mb_set_history(float samples);

// ris = RIS candidates for primary-hit direct light (0 = uniform NEE), spatial = neighbor
// reservoirs reused, flags bit 0 = per-pixel object-ID history reset (default on).
void mb_set_options(uint32_t ris, uint32_t spatial, uint32_t flags);

// Moving-sphere bounds since last frame: n float4 (cx, cy, cz, r), old and new positions.
// Pixels whose lighting may depend on them restart history and get 4x samples (history mode).
void mb_set_movers(const float *bounds, uint32_t n);

// BVH acceleration for closest-hit and shadow rays (default on; 0 = original linear scan).
void mb_set_bvh(int on);

// Coplanar light grid (H121, port of H39): when all emissive prefix lights are disks in one
// plane, they are tested through a 2D grid instead of the BVH / linear scan (default on).
void mb_set_lightgrid(int on);

// Last frame as w*h RGBA8 (CPU-visible shared memory; no copy).
const void *mb_output(void);

// ---- H50: MetalFX support (opt-in; defaults leave the image unchanged) ----
// Change the render target size (keeps the pipeline and scene). NULL on success.
const char *mb_resize(uint32_t w, uint32_t h);
// mode bit0: fixed sub-pixel jitter (jx, jy in pixels, -0.5..0.5) for all samples instead of random;
// bit1: write primary-hit depth (R32F, view z / 400) and motion (RG16F, pixels to the previous
// frame's projection of the same point; `prev_cam` = last frame's camera) textures;
// bit2: also write the tone-mapped color to a texture. prev_cam may be NULL. mode 0 = off.
void mb_set_aux(uint32_t mode, float jx, float jy, const float prev_cam[14]);
// Objective-C objects as opaque pointers (owned by the backend; valid until the next resize/init).
void *mb_device(void);
void *mb_queue(void);
void *mb_color_tex(void);
void *mb_depth_tex(void);
void *mb_motion_tex(void);
