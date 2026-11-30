#pragma once
// Rasterized G-buffer (H47/H48): plain C API over a Metal render pipeline
// (walls/lights as quads, spheres as impostor quads, exact per-pixel solve)
// plus a compute center-ray-cast baseline producing the same buffers.
// backend: 0 = Metal, 1 = CPU fallback. mode: 0 = raster, 1 = ray-cast.
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// 1 when a Metal device is available, 0 otherwise.
int raster_has_metal(void);
// Compile the shaders in `src`, allocate `w*h` buffers, load the scene.
// Returns NULL on success, else a static error string.
const char *raster_init(const char *src, const float *prims, uint32_t count,
                        uint32_t w, uint32_t h);
// Replace the scene (same layout as the path tracer: 20 floats per primitive).
void raster_set_scene(const float *prims, uint32_t count);
// Run one primary pass (blocking) and fill that mode's buffers.
void raster_run(int backend, int mode, const float cam[14]);
uint32_t raster_width(void);
uint32_t raster_height(void);
// Per-mode results, valid until the next set_scene/init. depths hold ray t
// (0 on miss), normals 3 floats per pixel, ids hold primitive index + 1.
const uint32_t *raster_ids(int mode);
const float *raster_depths(int mode);
const float *raster_normals(int mode);

#ifdef __cplusplus
}
#endif
