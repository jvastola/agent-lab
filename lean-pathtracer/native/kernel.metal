// Same algorithm as PathTracer/Fast.lean, in float32 on the GPU.
#include <metal_stdlib>
using namespace metal;

struct Prim { float4 a; float4 c; float4 n; float4 col; float4 emit; }; // a = kind, mat, radius, planeD
struct Cam  { float4 pos; float4 fwd; float4 right; float4 up; };    // pos.w unused; fwd.w = tanHalf... see host
struct Uni  { uint w, h, seed, accum, spp, count, maxDepth, light; float tanHalf, aspect, p0, p1; };

static inline uint pcg(uint s) {
  uint st = s * 747796405u + 2891336453u;
  uint w = ((st >> ((st >> 28u) + 4u)) ^ st) * 277803737u;
  return (w >> 22u) ^ w;
}
// 24 random bits: exact in float32 and always < 1 (the 32-bit form rounds 128 values up to 1.0)
static inline float toUnit(uint x) { return float(x >> 8u) * (1.0f / 16777216.0f); }

static inline float isect(constant Prim& p, float3 o, float3 d) {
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

kernel void trace(constant Prim* scene [[buffer(0)]],
                  constant Cam& cam [[buffer(1)]],
                  constant Uni& u [[buffer(2)]],
                  device float4* accum [[buffer(3)]],
                  device uint* out [[buffer(4)]],
                  uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= u.w || gid.y >= u.h) return;
  uint pix = gid.y * u.w + gid.x;
  float3 sum = 0.0f;
  for (uint s = 0; s < u.spp; ++s) {
    uint rng = pcg(pix ^ pcg(u.seed + s * 7919u));
    uint r1 = pcg(rng), r2 = pcg(r1); rng = r2;
    float sx = ((float(gid.x) + toUnit(r1)) / float(u.w) * 2.0f - 1.0f) * u.aspect * u.tanHalf;
    float sy = (1.0f - (float(gid.y) + toUnit(r2)) / float(u.h) * 2.0f) * u.tanHalf;
    float3 o = cam.pos.xyz;
    float3 d = normalize(cam.fwd.xyz + sx * cam.right.xyz + sy * cam.up.xyz);
    float3 T = 1.0f, L = 0.0f; bool spec = true;
    uint nl = u.light;   // number of lights (the scene lists them first); 0 = NEE off
    for (uint depth = 0; depth < u.maxDepth; ++depth) {
      float best = 1e30f; int bk = -1;
      for (uint k = 0; k < u.count; ++k) {
        float t = isect(scene[k], o, d);
        if (t > 0.0f && t < best) { best = t; bk = int(k); }
      }
      if (bk < 0) break;
      constant Prim& p = scene[bk];
      float3 hp = o + best * d;
      float3 n = p.a.x == 0.0f ? (hp - p.c.xyz) / p.a.z : p.n.xyz;
      if (dot(n, d) > 0.0f) n = -n;
      if (spec || p.a.y == 1.0f) L += T * p.emit.xyz;
      T *= p.col.xyz;
      if (T.x + T.y + T.z == 0.0f) break;
      o = hp + n * 1e-2f;
      if (p.a.y == 1.0f) {
        d = d - 2.0f * dot(d, n) * n;
        spec = true;  // NEE can't sample light through a mirror, so the next BSDF hit must count
      } else {
        uint a1 = pcg(rng), a2 = pcg(a1);
        uint b1 = pcg(a2), b2 = pcg(b1), b3 = pcg(b2); rng = b3;
        spec = nl == 0;  // Transport.countNextHit nee .diffuse = !nee
        if (nl > 0 && p.emit.x == 0.0f && p.emit.y == 0.0f && p.emit.z == 0.0f) {
          uint li = min(uint(toUnit(b3) * float(nl)), nl - 1);
          constant Prim& q = scene[li];
          float rr = q.a.z * sqrt(toUnit(b1));
          float ph = 6.2831853f * toUnit(b2);
          float3 axv = fabs(q.n.x) > 0.1f ? float3(0, 1, 0) : float3(1, 0, 0);
          float3 lu = normalize(cross(axv, q.n.xyz));
          float3 lv = cross(q.n.xyz, lu);
          float3 lp = q.c.xyz + cos(ph) * rr * lu + sin(ph) * rr * lv;
          float3 w = lp - o;
          float d2 = dot(w, w), dist = sqrt(d2);
          float cs = dot(n, w) / dist;
          float cn = dot(q.n.xyz, w) / dist;
          if (cs > 0.0f && cn < 0.0f) {
            float3 wd = w / dist;
            float sbest = 0.0f; bool shit = false;
            for (uint k = 0; k < u.count; ++k) {
              float t = isect(scene[k], o, wd);
              if (t > 0.0f && (!shit || t < sbest)) { sbest = t; shit = true; }
            }
            if (!shit || sbest >= dist - 1e-3f) {
              // /pi: throughput holds albedo, the diffuse BRDF's 1/pi survives the pdf reciprocal
              // area pdf 1/(pi R^2), BRDF 1/pi, light chosen with prob 1/nl
              L += T * q.emit.xyz * (cs * (-cn) / d2 * q.a.z * q.a.z * float(nl));
            }
          }
        }
        float phi = 6.2831853f * toUnit(a1), u2 = toUnit(a2), sq = sqrt(u2);
        float3 a = fabs(n.x) > 0.1f ? float3(0, 1, 0) : float3(1, 0, 0);
        float3 uu = normalize(cross(a, n));
        float3 vv = cross(n, uu);
        d = normalize(cos(phi) * sq * uu + sin(phi) * sq * vv + sqrt(1.0f - u2) * n);
      }
    }
    // Viewer-only firefly clamp (u.p1 > 0): caps one sample's brightness. Biased (dims
    // caustics), so bench/check pass 0 and stay unbiased.
    if (u.p1 > 0.0f) { float m = max(L.x, max(L.y, L.z)); if (m > u.p1) L *= u.p1 / m; }
    sum += L;
  }
  // History cap (u.p0 > 0, animation): old samples are rescaled to weigh at most p0 samples,
  // a rolling window instead of a full reset when objects move. 0 = unlimited (exact average).
  float4 old = u.accum == 0 ? float4(0) : accum[pix];
  if (u.p0 > 0.0f && old.w > u.p0) old *= u.p0 / old.w;
  float4 acc = old + float4(sum, float(u.spp));
  accum[pix] = acc;
  float3 c = sqrt(clamp(acc.xyz / acc.w, 0.0f, 1.0f)) * 255.0f + 0.5f;
  out[pix] = uint(c.x) | (uint(c.y) << 8) | (uint(c.z) << 16) | 0xFF000000u;
}
