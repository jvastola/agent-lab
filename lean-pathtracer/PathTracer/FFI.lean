/-! Native entry points implemented in `native/native.m`. -/

namespace PathTracer.FFI

@[extern "pt_window_open"] opaque windowOpen (w h scale : UInt32) (title : @& String) : IO Unit
@[extern "pt_set_title"] opaque setTitle (s : @& String) : IO Unit
/-- `[quit, fwd, right, up, lookDx, lookDy, backend, sppDelta, reset, fast]` -/
@[extern "pt_poll"] opaque poll : IO FloatArray
@[extern "pt_present_rgba"] opaque presentRGBA (rgba : @& ByteArray) : IO Unit

@[extern "pt_metal_init"] opaque metalInit (src : @& String) (scene : @& FloatArray) (w h : UInt32) : IO Unit
/-- `clampMax > 0` enables the viewer's biased firefly clamp; measurement code passes 0. -/
@[extern "pt_metal_render"] opaque metalRender (cam : @& FloatArray) (accum seed spp depth : UInt32) (clampMax : Float) : IO Unit
@[extern "pt_present_metal"] opaque presentMetal : IO Unit

/-- 1 disables NEE in the C and Metal backends (`--no-nee`); the Lean backend takes `useNee`. -/
@[extern "pt_set_no_nee"] opaque setNoNee (v : UInt32) : IO Unit

/-- Accumulation history cap in samples for C and Metal (0 = unlimited exact average). -/
@[extern "pt_set_history"] opaque setHistory (samples : Float) : IO Unit
/-- Replace the C backend's scene without resetting its buffers (animation). -/
@[extern "pt_c_set_scene"] opaque cSetScene (scene : @& FloatArray) : IO Unit

/-- Metal options: RIS candidates (0 = uniform NEE), spatial reuse neighbors, flags (bit 0:
per-pixel object-ID history reset). -/
@[extern "pt_metal_set_options"] opaque metalSetOptions (ris spatial flags : UInt32) : IO Unit
/-- Replace the Metal scene (animation), keeping accumulation buffers. -/
@[extern "pt_metal_set_scene"] opaque metalSetScene (scene : @& FloatArray) : IO Unit

/-- Moving-sphere bounds (old and new `cx cy cz r`, 4 floats each) for dependency tracking. -/
@[extern "pt_metal_set_movers"] opaque metalSetMovers (bounds : @& FloatArray) : IO Unit

@[extern "pt_c_init"] opaque cInit (scene : @& FloatArray) (w h : UInt32) : IO Unit
@[extern "pt_c_render"] opaque cRender (cam : @& FloatArray) (accum seed spp depth : UInt32) : IO Unit
@[extern "pt_present_c"] opaque presentC : IO Unit

/-- Copy the last rendered RGBA frame back (for screenshots and tests). backend: 1 metal, 2 C. -/
@[extern "pt_read_rgba"] opaque readRGBA (backend : UInt32) : IO ByteArray

/-! Rasterized G-buffer (`native/raster.m`): backend 0 = Metal, 1 = CPU; mode 0 = raster, 1 = ray-cast. -/

/-- 1 when a Metal device is available, 0 otherwise. -/
@[extern "pt_raster_has_metal"] opaque rasterHasMetal : IO UInt32

/-- Compile the raster shaders, allocate `w*h` buffers, load the scene. -/
@[extern "pt_raster_init"] opaque rasterInit (src : @& String) (scene : @& FloatArray) (w h : UInt32) : IO Unit

/-- Replace the scene (same layout as the path tracer). -/
@[extern "pt_raster_set_scene"] opaque rasterSetScene (scene : @& FloatArray) : IO Unit

/-- Run one blocking primary pass, filling that mode's buffers. -/
@[extern "pt_raster_run"] opaque rasterRun (backend mode : UInt32) (cam : @& FloatArray) : IO Unit

/-- Object IDs (primitive index + 1, 0 = miss), 4 bytes LE per pixel. -/
@[extern "pt_raster_ids"] opaque rasterIds (mode : UInt32) : IO ByteArray

/-- Ray t per pixel (0 on miss). -/
@[extern "pt_raster_depths"] opaque rasterDepths (mode : UInt32) : IO FloatArray

/-- Shading normal, 3 floats per pixel. -/
@[extern "pt_raster_normals"] opaque rasterNormals (mode : UInt32) : IO FloatArray

/-- Metal BVH for closest-hit and shadow rays (1 = on, the default; 0 = linear scan). -/
@[extern "pt_metal_set_bvh"] opaque metalSetBvh (on : UInt32) : IO Unit
/-- H121: coplanar light grid for the Metal backend (1 = on, the default; 0 = lights in the BVH). -/
@[extern "pt_metal_set_lightgrid"] opaque metalSetLightGrid (on : UInt32) : IO Unit

/-! MetalFX upscaling (H50, `native/upscale.m`); all opt-in. -/

/-- Bit 0: spatial scaler usable, bit 1: temporal scaler usable (0 = no MetalFX). -/
@[extern "pt_up_supported"] opaque upSupported : IO UInt32
/-- Change the Metal render target size (keeps pipeline and scene). -/
@[extern "pt_up_resize"] opaque upResize (w h : UInt32) : IO Unit
/-- mode: 1 fixed jitter, 2 depth+motion, 4 color texture. `prev` = last frame's camera (14 floats). -/
@[extern "pt_up_aux"] opaque upAux (mode : UInt32) (jx jy : Float) (prev : @& FloatArray) : IO Unit
/-- kind 1 spatial, 2 temporal. -/
@[extern "pt_up_create"] opaque upCreate (kind inW inH outW outH : UInt32) : IO Unit
@[extern "pt_up_run"] opaque upRun (jx jy mvSx mvSy : Float) (reset : UInt32) : IO Unit
@[extern "pt_up_read"] opaque upRead (w h : UInt32) : IO ByteArray

end PathTracer.FFI

/-- H49: analytic unshadowed + stochastic shadow ratio in the C backend (0 off, 1 on). -/
@[extern "pt_c_set_analytic"] opaque cSetAnalytic (v : UInt32) : IO Unit
/-- H39: coplanar light grid culling in the C backend (0 off, 1 on). -/
@[extern "pt_c_set_cull"] opaque cSetCull (v : UInt32) : IO Unit
