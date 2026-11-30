// Rasterized G-buffer for the analytic scene (H47/H48) + compute ray-cast baseline.
//
// Render pipeline: each primitive is drawn as a screen-space quad (planes as one
// fullscreen triangle). The fragment shader reconstructs the pixel-center ray from
// the interpolated NDC position and solves the exact ray-primitive intersection,
// discarding misses, so quad pixels outside the primitive keep prior values.
// Depth output d = t/(t+1000) with a Less test resolves overlaps in primitive
// order (equal depth fails Less, so the first-drawn primitive wins ties).
// MRT: color(0) = object ID (primitive index + 1, R32Uint), color(1) = (t, nx, ny, nz).
//
// Compute kernel `gbuf_trace`: the ray-cast baseline over the same scene and
// camera (center ray per pixel, closest hit). Uses bitwise-identical ray and
// intersection math to the fragment shader, so only quad-coverage edge pixels
// can differ (H47).
#include <metal_stdlib>
using namespace metal;

struct Prim { float4 a; float4 c; float4 n; float4 col; float4 emit; }; // a = kind, mat, radius, planeD
struct Cam  { float4 pos; float4 fwd; float4 right; float4 up; };       // pos.w unused; fwd.w unused
struct Uni  { uint w, h, count; float tanHalf, aspect; };

// Ray-primitive distance, or 0 for a miss. Must match the path tracer's
// intersection exactly (same epsilons, same branch structure).
static inline float g_isect(constant Prim& p, float3 o, float3 d) {
  const float eps = 1e-3f;
  if (p.a.x == 0.0f) {
    float3 oc = o - p.c.xyz; float r = p.a.z;
    float b = dot(oc, d);
    float disc = b * b - (dot(oc, oc) - r * r);
    if (disc < 0.0f) return 0.0f;
    float sq = sqrt(disc);
    float t = -b - sq; if (t > eps) return t;
    t = -b + sq; return t > eps ? t : 0.0f;
  }
  float3 n = p.n.xyz;
  float denom = dot(n, d);
  if (fabs(denom) < 1e-9f) return 0.0f;
  float dd = p.a.x == 1.0f ? p.a.w : dot(n, p.c.xyz);
  float t = (dd - dot(n, o)) / denom;
  if (t <= eps) return 0.0f;
  if (p.a.x == 1.0f) return t;
  float3 q = o + t * d - p.c.xyz;
  return dot(q, q) < p.a.z * p.a.z ? t : 0.0f;
}

static inline float3 g_normal(constant Prim& p, float3 hit) {
  if (p.a.x == 0.0f) return (hit - p.c.xyz) / p.a.z;
  return p.n.xyz;
}

// Center ray for pixel (x, y) with pixel-center sampling, identical in the
// fragment shader (via NDC) and the compute kernel (via pixel coords).
static inline float3 g_ray(Uni u, constant Cam& cam, float ndcX, float ndcY) {
  float sx = ndcX * u.aspect * u.tanHalf;
  float sy = ndcY * u.tanHalf;
  return normalize(cam.fwd.xyz + sx * cam.right.xyz + sy * cam.up.xyz);
}

// ---- Render pipeline ----

struct VIn {
  float2 ndc [[attribute(0)]];
  uint prim [[attribute(1)]];
};

struct VOut {
  float4 pos [[position]];
  float2 ndc;
  uint prim [[flat]];
};

vertex VOut gbuf_vert(VIn in [[stage_in]]) {
  VOut out;
  out.pos = float4(in.ndc, 0.0f, 1.0f);
  out.ndc = in.ndc;
  out.prim = in.prim;
  return out;
}

struct FragOut {
  uint id [[color(0)]];
  float4 data [[color(1)]];
  float depth [[depth(less)]];
};

fragment FragOut gbuf_frag(VOut in [[stage_in]],
                           constant Prim* scene [[buffer(0)]],
                           constant Cam& cam [[buffer(1)]],
                           constant Uni& u [[buffer(2)]]) {
  constant Prim& p = scene[in.prim];
  float3 d = g_ray(u, cam, in.ndc.x, in.ndc.y);
  float t = g_isect(p, cam.pos.xyz, d);
  if (t <= 0.0f) discard_fragment();
  FragOut out;
  out.id = in.prim + 1;
  out.data = float4(t, g_normal(p, cam.pos.xyz + t * d));
  out.depth = t / (t + 1000.0f);
  return out;
}

// ---- Compute ray-cast baseline: closest hit of the pixel-center ray ----

kernel void gbuf_trace(constant Prim* scene [[buffer(0)]],
                       constant Cam& cam [[buffer(1)]],
                       constant Uni& u [[buffer(2)]],
                       device uint* ids [[buffer(3)]],
                       device float4* data [[buffer(4)]],
                       uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= u.w || gid.y >= u.h) return;
  uint pix = gid.y * u.w + gid.x;
  float ndcX = (float(gid.x) + 0.5f) / float(u.w) * 2.0f - 1.0f;
  float ndcY = 1.0f - (float(gid.y) + 0.5f) / float(u.h) * 2.0f;
  float3 d = g_ray(u, cam, ndcX, ndcY);
  float best = 1e30f; uint bid = 0;
  for (uint k = 0; k < u.count; ++k) {
    float t = g_isect(scene[k], cam.pos.xyz, d);
    if (t > 0.0f && t < best) { best = t; bid = k + 1; }
  }
  ids[pix] = bid;
  if (bid > 0) {
    constant Prim& p = scene[bid - 1];
    data[pix] = float4(best, g_normal(p, cam.pos.xyz + best * d));
  } else {
    data[pix] = float4(0.0f);
  }
}
