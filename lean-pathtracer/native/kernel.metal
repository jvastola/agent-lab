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

// H50 (MetalFX): opt-in extra outputs. mode bit0 = fixed sub-pixel jitter (jx, jy in pixels) for
// every sample, bit1 = write primary-hit depth and motion vectors, bit2 = write the tone-mapped
// color to a texture. mode 0 leaves the image bit-identical to the original kernel.
struct Aux  { Cam prev; float jx, jy; uint mode; float zfar; };

static inline uint pcg(uint s) {
  uint st = s * 747796405u + 2891336453u;
  uint w = ((st >> ((st >> 28u) + 4u)) ^ st) * 277803737u;
  return (w >> 22u) ^ w;
}
// 24 random bits: exact in float32 and always < 1 (the 32-bit form rounds 128 values up to 1.0)
static inline float toUnit(uint x) { return float(x >> 8u) * (1.0f / 16777216.0f); }

static inline float isect(const device Prim& p, float3 o, float3 d) {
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
static inline float3 diskPoint(const device Prim& q, float u1, float u2) {
  float rr = q.a.z * sqrt(u1);
  float ph = 6.2831853f * u2;
  float3 axv = fabs(q.n.x) > 0.1f ? float3(0, 1, 0) : float3(1, 0, 0);
  float3 lu = normalize(cross(axv, q.n.xyz));
  float3 lv = cross(q.n.xyz, lu);
  return q.c.xyz + cos(ph) * rr * lu + sin(ph) * rr * lv;
}

// ---- BVH (H119) -----------------------------------------------------------------------
// Bounded primitives (spheres, disks) live in a BVH built on the host (metal_backend.m);
// infinite planes are tested directly. Node: bmin.w / bmax.w carry uint bits:
// inner node → (left child index, 0), children at left and left+1; leaf → (first, count)
// into `bidx`. bi.on = 0 falls back to the original linear scan (A/B and safety).
struct BNode { float4 bmin; float4 bmax; };
struct BInfo { uint nodes, nplanes, on, pad; };

// ---- Coplanar light grid (H121) ---------------------------------------------------------
// When every prefix light (indices [0, nl)) is a disk in one plane, the host (metal_backend.m)
// keeps them out of the BVH and the linear scan and this grid tests them instead: one plane
// hit, then the candidates of the hit's cell. ui.w = 0 disables it (lights then sit in the
// BVH / linear scan like any other primitive). Candidates only select; the math is isect().
// n = plane normal, g = (x0, z0, cellX, cellZ), d.x = plane offset D (n·p = D),
// ui = (nx, nz, nl, on). Cell lists: cstart[c]..cstart[c+1] index clist.
struct LG { float4 n; float4 g; float4 d; uint4 ui; };

#define BVH_ARGS const device Prim* scene, uint count, constant BInfo& bi, const device BNode* nodes, \
                 const device uint* bidx, const device uint* bplanes, constant LG& lg, \
                 const device uint* cstart, const device uint* clist
#define BVH_PASS scene, u.count, bi, nodes, bidx, bplanes, lg, cstart, clist

static inline bool boxHit(BNode nd, float3 o, float3 invd, float best) {
  float3 t1 = (nd.bmin.xyz - o) * invd, t2 = (nd.bmax.xyz - o) * invd;
  float tmin = max(max(min(t1.x, t2.x), min(t1.y, t2.y)), min(t1.z, t2.z));
  float tmax = min(min(max(t1.x, t2.x), max(t1.y, t2.y)), max(t1.z, t2.z));
  return tmax >= max(tmin, 0.0f) && tmin < best;
}

// Entry distance into the box, or 1e30 if missed / farther than `best`.
static inline float boxDist(BNode nd, float3 o, float3 invd, float best) {
  float3 t1 = (nd.bmin.xyz - o) * invd, t2 = (nd.bmax.xyz - o) * invd;
  float tmin = max(max(min(t1.x, t2.x), min(t1.y, t2.y)), min(t1.z, t2.z));
  float tmax = min(min(max(t1.x, t2.x), max(t1.y, t2.y)), max(t1.z, t2.z));
  return (tmax >= max(tmin, 0.0f) && tmin < best) ? max(tmin, 0.0f) : 1e30f;
}

// Cell of the light-plane hit along the ray (candidates are cstart[c]..cstart[c+1]), or -1 when
// the ray cannot hit a light nearer than `lim`.
static inline int lightCell(constant LG& lg, float3 o, float3 d, float lim) {
  float3 n = lg.n.xyz;
  float denom = dot(n, d);
  if (fabs(denom) < 1e-9f) return -1;
  float t = (lg.d.x - dot(n, o)) / denom;
  if (t <= 1e-3f || t >= lim) return -1;
  float3 q = o + t * d;
  float fx = clamp((q.x - lg.g.x) / lg.g.z, 0.0f, float(lg.ui.x) - 1.0f);
  float fz = clamp((q.z - lg.g.y) / lg.g.w, 0.0f, float(lg.ui.y) - 1.0f);
  return int(uint(fz) * lg.ui.x + uint(fx));
}

// BVH part of the closest-hit search (planes, then the tree): updates best / bk.
static inline void bvhClosest(const device Prim* scene, constant BInfo& bi, const device BNode* nodes,
                              const device uint* bidx, const device uint* bplanes,
                              float3 o, float3 d, thread float& best, thread int& bk) {
  for (uint i = 0; i < bi.nplanes; ++i) {
    uint k = bplanes[i]; float t = isect(scene[k], o, d);
    if (t > 0.0f && t < best) { best = t; bk = int(k); }
  }
  if (bi.nodes == 0u) return;
  float3 invd = 1.0f / d;
  if (boxDist(nodes[0], o, invd, best) >= 1e30f) return;
  // Near-child-first: entries carry the box entry distance, so subtrees beyond the current
  // closest hit are skipped when popped.
  uint stack[32]; float sdist[32]; int sp = 0; stack[sp] = 0; sdist[sp] = 0.0f; sp++;
  while (sp > 0) {
    --sp;
    if (sdist[sp] >= best) continue;
    BNode nd = nodes[stack[sp]];
    uint a = as_type<uint>(nd.bmin.w), c = as_type<uint>(nd.bmax.w);
    if (c > 0u) {
      for (uint j = 0; j < c; ++j) {
        uint k = bidx[a + j]; float t = isect(scene[k], o, d);
        if (t > 0.0f && t < best) { best = t; bk = int(k); }
      }
    } else {
      float dl = boxDist(nodes[a], o, invd, best), dr = boxDist(nodes[a + 1u], o, invd, best);
      uint nearI = a, farI = a + 1u;
      if (dr < dl) { float tmp = dl; dl = dr; dr = tmp; nearI = a + 1u; farI = a; }
      if (dr < 1e30f && sp < 31) { stack[sp] = farI; sdist[sp] = dr; sp++; }
      if (dl < 1e30f && sp < 31) { stack[sp] = nearI; sdist[sp] = dl; sp++; }
    }
  }
}

// Closest hit: returns t (1e30 on miss) and the primitive index in `bk` (-1 on miss).
static inline float closestHit(BVH_ARGS, float3 o, float3 d, thread int& bk) {
  float best = 1e30f; bk = -1;
  if (bi.on == 0u) {
    for (uint k = lg.ui.w ? lg.ui.z : 0u; k < count; ++k) {
      float t = isect(scene[k], o, d);
      if (t > 0.0f && t < best) { best = t; bk = int(k); }
    }
  } else {
    bvhClosest(scene, bi, nodes, bidx, bplanes, o, d, best, bk);
  }
  if (lg.ui.w) {
    int c = lightCell(lg, o, d, best);
    if (c >= 0) {
      for (uint e = cstart[c]; e < cstart[c + 1]; ++e) {
        uint k = clist[e]; float t = isect(scene[k], o, d);
        if (t > 0.0f && t < best) { best = t; bk = int(k); }
      }
    }
  }
  return best;
}

// BVH part of the shadow test (planes, then the tree); true on any hit before `lim`.
static inline bool bvhOccluded(const device Prim* scene, constant BInfo& bi, const device BNode* nodes,
                               const device uint* bidx, const device uint* bplanes,
                               float3 o, float3 wd, float lim) {
  for (uint i = 0; i < bi.nplanes; ++i) {
    float t = isect(scene[bplanes[i]], o, wd); if (t > 0.0f && t < lim) return true;
  }
  if (bi.nodes == 0u) return false;
  float3 invd = 1.0f / wd;
  uint stack[32]; int sp = 0; stack[sp++] = 0;
  while (sp > 0) {
    BNode nd = nodes[stack[--sp]];
    if (!boxHit(nd, o, invd, lim)) continue;
    uint a = as_type<uint>(nd.bmin.w), c = as_type<uint>(nd.bmax.w);
    if (c > 0u) {
      for (uint j = 0; j < c; ++j) { float t = isect(scene[bidx[a + j]], o, wd); if (t > 0.0f && t < lim) return true; }
    } else if (sp < 30) { stack[sp++] = a; stack[sp++] = a + 1u; }
  }
  return false;
}

// Shadow test with early exit (any hit strictly before the light point at distance `dist`).
static inline bool occluded(BVH_ARGS, float3 o, float3 wd, float dist) {
  float lim = dist - 1e-3f;
  if (bi.on == 0u) {
    for (uint k = lg.ui.w ? lg.ui.z : 0u; k < count; ++k) {
      float t = isect(scene[k], o, wd); if (t > 0.0f && t < lim) return true;
    }
  } else if (bvhOccluded(scene, bi, nodes, bidx, bplanes, o, wd, lim)) {
    return true;
  }
  if (lg.ui.w) {
    int c = lightCell(lg, o, wd, lim);
    if (c >= 0) {
      for (uint e = cstart[c]; e < cstart[c + 1]; ++e) {
        float t = isect(scene[clist[e]], o, wd); if (t > 0.0f && t < lim) return true;
      }
    }
  }
  return false;
}

static inline float lum(float3 c) { return dot(c, float3(0.2126f, 0.7152f, 0.0722f)); }

kernel void trace(const device Prim* scene [[buffer(0)]],
                  constant Cam& cam [[buffer(1)]],
                  constant Uni& u [[buffer(2)]],
                  device float4* accum [[buffer(3)]],
                  device uint* out [[buffer(4)]],
                  device uint* ids [[buffer(5)]],
                  constant float4* movers [[buffer(6)]],
                  constant BInfo& bi [[buffer(7)]],
                  const device BNode* nodes [[buffer(8)]],
                  const device uint* bidx [[buffer(9)]],
                  const device uint* bplanes [[buffer(10)]],
                  constant LG& lg [[buffer(11)]],
                  const device uint* cstart [[buffer(12)]],
                  const device uint* clist [[buffer(13)]],
                  const device float4* accumIn [[buffer(14)]],   // H46: last frame's accumulator
                  constant Cam& prevCam [[buffer(15)]],
                  device float4* gpos [[buffer(16)]],            // this frame's primary hit (xyz, id bits)
                  device float4* gnrm [[buffer(17)]],
                  const device float4* gposP [[buffer(18)]],     // last frame's
                  const device float4* gnrmP [[buffer(19)]],
                  constant Aux& aux [[buffer(20)]],
                  texture2d<float, access::write> colTex [[texture(0)]],
                  texture2d<float, access::write> depthTex [[texture(1)]],
                  texture2d<float, access::write> motTex [[texture(2)]],
                  uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= u.w || gid.y >= u.h) return;
  uint pix = gid.y * u.w + gid.x;
  // History mode (animation): each pixel remembers which object its center ray sees. If that
  // changes (an object moved into or out of the pixel) only this pixel's history restarts, so
  // moving silhouettes leave no trail while the static rest keeps accumulating.
  bool resetPix = false, boost = false;
  if (u.p0 > 0.0f && (u.flags & 1u) && !(u.flags & 2u)) {
    float cx = ((float(gid.x) + 0.5f) / float(u.w) * 2.0f - 1.0f) * u.aspect * u.tanHalf;
    float cy = (1.0f - (float(gid.y) + 0.5f) / float(u.h) * 2.0f) * u.tanHalf;
    float3 dc = normalize(cam.fwd.xyz + cx * cam.right.xyz + cy * cam.up.xyz);
    int ck; float cbest = closestHit(BVH_PASS, cam.pos.xyz, dc, ck);
    uint cid = uint(ck + 1);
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
          const device Prim& q = scene[li];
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
  // H46 (flags bit 1): the first sample's primary hit doubles as the pixel's geometry record.
  float3 hitX = 0.0f, hitN = 0.0f; uint hitId = 0;
  float zdep = 1.0f; float2 mv = 0.0f;
  for (uint s = 0; s < spp; ++s) {
    uint rng = pcg(pix ^ pcg(u.seed + s * 7919u));
    uint r1 = pcg(rng), r2 = pcg(r1); rng = r2;
    float jx = toUnit(r1), jy = toUnit(r2);
    if (aux.mode & 1u) { jx = 0.5f + aux.jx; jy = 0.5f + aux.jy; }
    float sx = ((float(gid.x) + jx) / float(u.w) * 2.0f - 1.0f) * u.aspect * u.tanHalf;
    float sy = (1.0f - (float(gid.y) + jy) / float(u.h) * 2.0f) * u.tanHalf;
    float3 o = cam.pos.xyz;
    float3 d = normalize(cam.fwd.xyz + sx * cam.right.xyz + sy * cam.up.xyz);
    float3 T = 1.0f, L = 0.0f; bool spec = true;
    uint nl = u.light;   // number of lights (the scene lists them first); 0 = NEE off
    for (uint depth = 0; depth < u.maxDepth; ++depth) {
      int bk; float best = closestHit(BVH_PASS, o, d, bk);
      if (bk < 0) break;
      const device Prim& p = scene[bk];
      float3 hp = o + best * d;
      if (depth == 0 && s == 0 && (aux.mode & 2u)) {
        // primary hit: view-space depth and the pixel displacement to last frame's camera
        float3 vc = hp - cam.pos.xyz;
        float zc = dot(vc, cam.fwd.xyz);
        zdep = clamp(zc / aux.zfar, 0.0f, 1.0f);
        float3 vp = hp - aux.prev.pos.xyz;
        float zp = max(dot(vp, aux.prev.fwd.xyz), 1e-3f);
        float pxp = (dot(vp, aux.prev.right.xyz) / zp / (u.aspect * u.tanHalf) * 0.5f + 0.5f) * float(u.w);
        float pyp = (0.5f - dot(vp, aux.prev.up.xyz) / zp / u.tanHalf * 0.5f) * float(u.h);
        float pxc = (dot(vc, cam.right.xyz) / zc / (u.aspect * u.tanHalf) * 0.5f + 0.5f) * float(u.w);
        float pyc = (0.5f - dot(vc, cam.up.xyz) / zc / u.tanHalf * 0.5f) * float(u.h);
        mv = float2(pxp - pxc, pyp - pyc);   // current -> previous, in input pixels
      }
      float3 n = p.a.x == 0.0f ? (hp - p.c.xyz) / p.a.z : p.n.xyz;
      if (depth == 0 && s == 0) { hitX = hp; hitN = n; hitId = uint(bk + 1); }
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
            const device Prim& q = scene[li];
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
            const device Prim& q = scene[yl];
            float3 w = yp - o;
            float d2 = dot(w, w), dist = sqrt(d2);
            if (!occluded(BVH_PASS, o, w / dist, dist)) {
              float cs = dot(n, w) / dist, cn = dot(q.n.xyz, w) / dist;
              float3 F = q.emit.xyz * (cs * (-cn) / (d2 * M_PI_F));   // BRDF/π; T holds albedo
              L += T * F / yphat * (wsum / float(u.ris));
            }
          }
        } else if (nl > 0 && p.emit.x == 0.0f && p.emit.y == 0.0f && p.emit.z == 0.0f) {
          uint li = min(uint(toUnit(b3) * float(nl)), nl - 1);
          const device Prim& q = scene[li];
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
            if (!occluded(BVH_PASS, o, wd, dist)) {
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
  float4 old = (u.accum == 0 || resetPix) ? float4(0) : accumIn[pix];
  if (u.flags & 2u) {
    // Temporal reprojection (H46). Camera unchanged: plain read of the same pixel. Otherwise
    // project this pixel's primary hit into last frame's image and bilinearly blend the
    // accumulated history of the (up to 4) taps that saw the same object at the same place
    // (same id, plane distance within 3% of the hit distance, normals within ~25 degrees).
    // No valid tap = disocclusion: this pixel restarts. History weight is capped at kReCap.
    const float kReCap = 24.0f;
    gpos[pix] = float4(hitX, as_type<float>(hitId));
    gnrm[pix] = float4(hitN, 0.0f);
    if (u.accum != 0) {
      bool same = all(cam.pos == prevCam.pos) && all(cam.fwd == prevCam.fwd) &&
                  all(cam.right == prevCam.right) && all(cam.up == prevCam.up);
      if (!same) {
        old = float4(0);
        if (hitId != 0u) {
          float3 v = hitX - prevCam.pos.xyz;
          float z = dot(v, prevCam.fwd.xyz);
          if (z > 1e-3f) {
            float sx = dot(v, prevCam.right.xyz) / z, sy = dot(v, prevCam.up.xyz) / z;
            float fx = (sx / (u.aspect * u.tanHalf) + 1.0f) * 0.5f * float(u.w) - 0.5f;
            float fy = (1.0f - sy / u.tanHalf) * 0.5f * float(u.h) - 0.5f;
            float x0 = floor(fx), y0 = floor(fy);
            float ax = fx - x0, ay = fy - y0;
            float4 accH = float4(0); float wsum = 0.0f;
            float tol = 0.03f * length(v);
            for (int j = 0; j < 4; ++j) {
              int tx = int(x0) + (j & 1), ty = int(y0) + (j >> 1);
              if (tx < 0 || ty < 0 || tx >= int(u.w) || ty >= int(u.h)) continue;
              uint tp = uint(ty) * u.w + uint(tx);
              float4 gp = gposP[tp];
              if (as_type<uint>(gp.w) != hitId) continue;
              float3 gn = gnrmP[tp].xyz;
              if (dot(gn, hitN) < 0.9f || fabs(dot(hitN, gp.xyz - hitX)) > tol) continue;
              float4 h = accumIn[tp];
              if (h.w <= 0.0f) continue;
              float wj = ((j & 1) ? ax : 1.0f - ax) * ((j >> 1) ? ay : 1.0f - ay);
              accH += wj * float4(h.xyz / h.w, h.w); wsum += wj;
            }
            if (wsum > 1e-4f) {
              accH /= wsum;
              float cnt = min(accH.w, kReCap);
              old = float4(accH.xyz * cnt, cnt);
            }
          }
        }
      }
    }
  }
  if (u.p0 > 0.0f && old.w > u.p0) old *= u.p0 / old.w;
  float4 acc = old + float4(sum, float(spp));
  accum[pix] = acc;
  float3 c = sqrt(clamp(acc.xyz / acc.w, 0.0f, 1.0f)) * 255.0f + 0.5f;
  out[pix] = uint(c.x) | (uint(c.y) << 8) | (uint(c.z) << 16) | 0xFF000000u;
  if (aux.mode & 4u) colTex.write(float4(floor(c) / 255.0f, 1.0f), gid);
  if (aux.mode & 2u) {
    depthTex.write(float4(zdep, 0, 0, 0), gid);
    motTex.write(float4(mv.x, mv.y, 0, 0), gid);
  }
}
