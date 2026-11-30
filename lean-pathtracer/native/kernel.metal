// Same algorithm as PathTracer/Fast.lean, in float32 on the GPU.
#include <metal_stdlib>
using namespace metal;

struct Prim { float4 a; float4 c; float4 n; float4 col; float4 emit; }; // a = kind, mat, radius, planeD
struct Cam  { float4 pos; float4 fwd; float4 right; float4 up; };    // pos.w unused; fwd.w = tanHalf... see host
// p0 = history cap (samples, 0 = exact average), p1 = firefly clamp (0 = off).
// ris = RIS candidates for primary-hit direct light (0 = plain uniform NEE; ReSTIR, H35),
// spatial = neighbor reservoirs reused (H37), flags bit 0 = per-pixel object-ID history reset.
struct Uni  { uint w, h, seed, accum, spp, count, maxDepth, light; float tanHalf, aspect, p0, p1;
              uint ris, spatial, flags, nmov; };   // nmov = moving-sphere bounds in buffer 6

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

// Uniform point on disk light q from two randoms.
static inline float3 diskPoint(constant Prim& q, float u1, float u2) {
  float rr = q.a.z * sqrt(u1);
  float ph = 6.2831853f * u2;
  float3 axv = fabs(q.n.x) > 0.1f ? float3(0, 1, 0) : float3(1, 0, 0);
  float3 lu = normalize(cross(axv, q.n.xyz));
  float3 lv = cross(q.n.xyz, lu);
  return q.c.xyz + cos(ph) * rr * lu + sin(ph) * rr * lv;
}

// Shadow test: nothing strictly between o and the light point at distance `dist`.
static inline bool visibleTo(constant Prim* scene, uint count, float3 o, float3 wd, float dist) {
  for (uint k = 0; k < count; ++k) {
    float t = isect(scene[k], o, wd);
    if (t > 0.0f && t < dist - 1e-3f) return false;
  }
  return true;
}

static inline float lum(float3 c) { return dot(c, float3(0.2126f, 0.7152f, 0.0722f)); }

kernel void trace(constant Prim* scene [[buffer(0)]],
                  constant Cam& cam [[buffer(1)]],
                  constant Uni& u [[buffer(2)]],
                  device float4* accum [[buffer(3)]],
                  device uint* out [[buffer(4)]],
                  device uint* ids [[buffer(5)]],
                  constant float4* movers [[buffer(6)]],
                  uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= u.w || gid.y >= u.h) return;
  uint pix = gid.y * u.w + gid.x;
  // History mode (animation): each pixel remembers which object its center ray sees. If that
  // changes (an object moved into or out of the pixel) only this pixel's history restarts, so
  // moving silhouettes leave no trail while the static rest keeps accumulating.
  bool resetPix = false, boost = false;
  if (u.p0 > 0.0f && (u.flags & 1u)) {
    float cx = ((float(gid.x) + 0.5f) / float(u.w) * 2.0f - 1.0f) * u.aspect * u.tanHalf;
    float cy = (1.0f - (float(gid.y) + 0.5f) / float(u.h) * 2.0f) * u.tanHalf;
    float3 dc = normalize(cam.fwd.xyz + cx * cam.right.xyz + cy * cam.up.xyz);
    float cbest = 1e30f; uint cid = 0;
    for (uint k = 0; k < u.count; ++k) {
      float t = isect(scene[k], cam.pos.xyz, dc);
      if (t > 0.0f && t < cbest) { cbest = t; cid = k + 1; }
    }
    resetPix = ids[pix] != cid;
    ids[pix] = cid;
    // Dependency tracking (input deltas → output deltas): `movers` holds the old and new
    // bounds of every sphere that moved since last frame. This pixel's lighting can only
    // have changed if its visible point is near a mover (contact shadow, bounce light) or a
    // mover's old/new position blocks some light (segment to each light, widened toward the
    // light's radius: a cone). Only those pixels restart history, and they get 4x samples.
    if (cid > 0 && u.nmov > 0) {
      float3 x = cam.pos.xyz + cbest * dc;
      for (uint m = 0; m < u.nmov && !boost; ++m) {
        float4 b = movers[m];
        float3 dv = x - b.xyz;
        if (dot(dv, dv) < 9.0f * b.w * b.w) { boost = true; break; }
        for (uint li = 0; li < u.light; ++li) {
          constant Prim& q = scene[li];
          float3 seg = q.c.xyz - x;
          float tt = clamp(dot(b.xyz - x, seg) / dot(seg, seg), 0.0f, 1.0f);
          float3 cp = x + tt * seg - b.xyz;
          float rr = b.w + q.a.z * tt + 0.5f;
          if (dot(cp, cp) < rr * rr) { boost = true; break; }
        }
      }
      if (boost) resetPix = true;
    }
  }
  uint spp = boost ? u.spp * 4u : u.spp;
  float3 sum = 0.0f;
  for (uint s = 0; s < spp; ++s) {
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
        if (nl > 0 && u.ris > 0 && p.emit.x == 0.0f && p.emit.y == 0.0f && p.emit.z == 0.0f) {
          // RIS (ReSTIR's first stage, H35): M candidates x_i ~ p (uniform light, uniform point;
          // p = 1/(nl·πR²)), target p̂ = lum(Le)·cs·cl/d² (unshadowed), weights w_i = p̂/p. Keep y
          // with probability w_i/Σw (streaming reservoir) and estimate F(y)/p̂(y) · Σw/M with ONE
          // shadow ray. Unbiased: p̂ > 0 wherever F > 0 (F = p̂·Le/(π·lum)·V, up to T).
          uint rs = pcg(b3 ^ 0x9e3779b9u);
          float wsum = 0.0f, yphat = 0.0f;
          float3 yp = 0.0f; uint yl = 0; bool have = false;
          for (uint m = 0; m < u.ris; ++m) {
            uint c1 = pcg(rs), c2 = pcg(c1), c3 = pcg(c2), c4 = pcg(c3); rs = c4;
            uint li = min(uint(toUnit(c3) * float(nl)), nl - 1);
            constant Prim& q = scene[li];
            float3 lp = diskPoint(q, toUnit(c1), toUnit(c2));
            float3 w = lp - o;
            float d2 = dot(w, w), dist = sqrt(d2);
            float cs = dot(n, w) / dist, cn = dot(q.n.xyz, w) / dist;
            float phat = (cs > 0.0f && cn < 0.0f) ? lum(q.emit.xyz) * cs * (-cn) / d2 : 0.0f;
            float wi = phat * float(nl) * M_PI_F * q.a.z * q.a.z;
            wsum += wi;
            if (wi > 0.0f && toUnit(c4) * wsum < wi) { yp = lp; yl = li; yphat = phat; have = true; }
          }
          if (have) {
            constant Prim& q = scene[yl];
            float3 w = yp - o;
            float d2 = dot(w, w), dist = sqrt(d2);
            if (visibleTo(scene, u.count, o, w / dist, dist)) {
              float cs = dot(n, w) / dist, cn = dot(q.n.xyz, w) / dist;
              float3 F = q.emit.xyz * (cs * (-cn) / (d2 * M_PI_F));   // BRDF/π; T holds albedo
              L += T * F / yphat * (wsum / float(u.ris));
            }
          }
        } else if (nl > 0 && p.emit.x == 0.0f && p.emit.y == 0.0f && p.emit.z == 0.0f) {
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
  float4 old = (u.accum == 0 || resetPix) ? float4(0) : accum[pix];
  if (u.p0 > 0.0f && old.w > u.p0) old *= u.p0 / old.w;
  float4 acc = old + float4(sum, float(spp));
  accum[pix] = acc;
  float3 c = sqrt(clamp(acc.xyz / acc.w, 0.0f, 1.0f)) * 255.0f + 0.5f;
  out[pix] = uint(c.x) | (uint(c.y) << 8) | (uint(c.z) << 16) | 0xFF000000u;
}
