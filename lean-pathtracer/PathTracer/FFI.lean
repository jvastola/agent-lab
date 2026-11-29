/-! Native entry points implemented in `native/native.m`. -/

namespace PathTracer.FFI

@[extern "pt_window_open"] opaque windowOpen (w h scale : UInt32) (title : @& String) : IO Unit
@[extern "pt_set_title"] opaque setTitle (s : @& String) : IO Unit
/-- `[quit, fwd, right, up, lookDx, lookDy, backend, sppDelta, reset, fast]` -/
@[extern "pt_poll"] opaque poll : IO FloatArray
@[extern "pt_present_rgba"] opaque presentRGBA (rgba : @& ByteArray) : IO Unit

@[extern "pt_metal_init"] opaque metalInit (src : @& String) (scene : @& FloatArray) (w h : UInt32) : IO Unit
@[extern "pt_metal_render"] opaque metalRender (cam : @& FloatArray) (accum seed spp depth : UInt32) : IO Unit
@[extern "pt_present_metal"] opaque presentMetal : IO Unit

@[extern "pt_c_init"] opaque cInit (scene : @& FloatArray) (w h : UInt32) : IO Unit
@[extern "pt_c_render"] opaque cRender (cam : @& FloatArray) (accum seed spp depth : UInt32) : IO Unit
@[extern "pt_present_c"] opaque presentC : IO Unit

/-- Copy the last rendered RGBA frame back (for screenshots and tests). backend: 1 metal, 2 C. -/
@[extern "pt_read_rgba"] opaque readRGBA (backend : UInt32) : IO ByteArray

end PathTracer.FFI
