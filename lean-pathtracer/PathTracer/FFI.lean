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

end PathTracer.FFI

/-- H49: analytic unshadowed + stochastic shadow ratio in the C backend (0 off, 1 on). -/
@[extern "pt_c_set_analytic"] opaque cSetAnalytic (v : UInt32) : IO Unit
/-- H39: coplanar light grid culling in the C backend (0 off, 1 on). -/
@[extern "pt_c_set_cull"] opaque cSetCull (v : UInt32) : IO Unit
