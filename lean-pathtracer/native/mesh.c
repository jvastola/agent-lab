// Binned-SAH BVH + Moller-Trumbore traversal for the single mesh slot.
// Included once from native.m (single translation unit), so no lakefile
// link change is needed. Plain C; no Metal, no display.
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <time.h>

typedef struct { float mn[3], mx[3]; int left, right, start, count; } MNode;

static float *g_v;    // 3*nv vertex positions
static float *g_n;    // 3*nv per-vertex normals (NULL: flat facets)
static int *g_tri;    // 3*nt triangle indices (permuted by the build)
static float *g_cen;  // 3*nt centroids (permuted with g_tri)
static int g_nv, g_nt;
static float g_mcol[3];
static int g_mmirror;
static MNode *g_nodes;
static int g_nnodes;
static int g_built;
static double g_buildMs;

void mesh_clear(void) {
  free(g_v); free(g_tri); free(g_cen); free(g_nodes); free(g_n);
  g_v = NULL; g_tri = NULL; g_cen = NULL; g_nodes = NULL; g_n = NULL;
  g_nv = g_nt = g_nnodes = g_built = 0; g_buildMs = 0;
}

int mesh_set(const float *verts, int nv, const int *tris, int nt,
             const float *nrm, const float *col, int mirror) {
  mesh_clear();
  if (nv <= 0 || nt <= 0 || !verts || !tris) return -1;
  g_v = malloc(sizeof(float) * 3 * (size_t)nv);
  g_tri = malloc(sizeof(int) * 3 * (size_t)nt);
  g_cen = malloc(sizeof(float) * 3 * (size_t)nt);
  if (!g_v || !g_tri || !g_cen) { mesh_clear(); return -1; }
  memcpy(g_v, verts, sizeof(float) * 3 * (size_t)nv);
  if (nrm) {
    g_n = malloc(sizeof(float) * 3 * (size_t)nv);
    if (!g_n) { mesh_clear(); return -1; }
    memcpy(g_n, nrm, sizeof(float) * 3 * (size_t)nv);
  }
  for (int i = 0; i < 3 * nt; ++i) {
    int v = tris[i];
    if (v < 0 || v >= nv) { mesh_clear(); return -1; }
    g_tri[i] = v;
  }
  for (int t = 0; t < nt; ++t)
    for (int a = 0; a < 3; ++a) {
      float s = 0;
      for (int k = 0; k < 3; ++k) s += g_v[3 * g_tri[3 * t + k] + a];
      g_cen[3 * t + a] = s / 3.0f;
    }
  g_nv = nv; g_nt = nt;
  memcpy(g_mcol, col, sizeof(float) * 3);
  g_mmirror = mirror ? 1 : 0;
  return 0;
}

void mesh_material(float *colOut, int *mirrorOut) {
  memcpy(colOut, g_mcol, sizeof(float) * 3);
  *mirrorOut = g_mmirror;
}

int mesh_tri_count(void) { return g_nt; }
int mesh_node_count(void) { return g_nnodes; }

// ---- BVH build (binned SAH) ----
#define M_BINS 16
#define M_LEAF 4

static void m_swap_tri(int a, int b) {
  if (a == b) return;
  for (int k = 0; k < 3; ++k) {
    int t = g_tri[3 * a + k]; g_tri[3 * a + k] = g_tri[3 * b + k]; g_tri[3 * b + k] = t;
    float c = g_cen[3 * a + k]; g_cen[3 * a + k] = g_cen[3 * b + k]; g_cen[3 * b + k] = c;
  }
}

static void m_bounds(int s, int n, float mn[3], float mx[3], float cmn[3], float cmx[3]) {
  for (int a = 0; a < 3; ++a) { mn[a] = 1e30f; mx[a] = -1e30f; cmn[a] = 1e30f; cmx[a] = -1e30f; }
  for (int i = s; i < s + n; ++i) {
    for (int a = 0; a < 3; ++a) {
      float c = g_cen[3 * i + a];
      if (c < cmn[a]) cmn[a] = c;
      if (c > cmx[a]) cmx[a] = c;
    }
    for (int k = 0; k < 3; ++k) {
      const float *p = &g_v[3 * g_tri[3 * i + k]];
      for (int a = 0; a < 3; ++a) {
        if (p[a] < mn[a]) mn[a] = p[a];
        if (p[a] > mx[a]) mx[a] = p[a];
      }
    }
  }
}

static int m_alloc(const float mn[3], const float mx[3]) {
  int id = g_nnodes++;
  MNode *nd = &g_nodes[id];
  memcpy(nd->mn, mn, sizeof(float) * 3);
  memcpy(nd->mx, mx, sizeof(float) * 3);
  nd->left = nd->right = -1;
  nd->start = nd->count = 0;
  return id;
}

// Hoare-style partition of [s, s+n) by centroid axis/pos; returns split index.
// If everything falls on one side, splits at the median instead (guarantees progress).
static int m_partition(int s, int n, int axis, float pos) {
  int i = s, j = s + n - 1;
  while (i <= j) {
    while (i <= s + n - 1 && g_cen[3 * i + axis] < pos) ++i;
    while (j >= s && g_cen[3 * j + axis] >= pos) --j;
    if (i < j) { m_swap_tri(i, j); ++i; --j; }
  }
  if (i == s || i == s + n) { // degenerate: median split
    i = s + n / 2;
  }
  return i;
}

static int m_build_rec(int s, int n) {
  float mn[3], mx[3], cmn[3], cmx[3];
  m_bounds(s, n, mn, mx, cmn, cmx);
  int id = m_alloc(mn, mx);
  if (n <= M_LEAF) {
    g_nodes[id].start = s; g_nodes[id].count = n;
    return id;
  }
  // Longest centroid axis.
  int axis = 0;
  float ex = cmx[0] - cmn[0], ey = cmx[1] - cmn[1], ez = cmx[2] - cmn[2];
  if (ey > ex) axis = 1, ex = ey;
  if (ez > ex) axis = 2;
  if (cmx[axis] - cmn[axis] < 1e-12f) {
    g_nodes[id].start = s; g_nodes[id].count = n;
    return id;
  }
  // Bin centroids; track per-bin triangle bounds.
  int cnt[M_BINS] = {0};
  float bmn[M_BINS][3], bmx[M_BINS][3];
  for (int b = 0; b < M_BINS; ++b)
    for (int a = 0; a < 3; ++a) { bmn[b][a] = 1e30f; bmx[b][a] = -1e30f; }
  float lo = cmn[axis], sc = (M_BINS - 1) / (cmx[axis] - cmn[axis]);
  for (int i = s; i < s + n; ++i) {
    int b = (int)((g_cen[3 * i + axis] - lo) * sc + 0.5f);
    if (b < 0) b = 0; if (b >= M_BINS) b = M_BINS - 1;
    cnt[b]++;
    for (int k = 0; k < 3; ++k) {
      const float *p = &g_v[3 * g_tri[3 * i + k]];
      for (int a = 0; a < 3; ++a) {
        if (p[a] < bmn[b][a]) bmn[b][a] = p[a];
        if (p[a] > bmx[b][a]) bmx[b][a] = p[a];
      }
    }
  }
  // Suffix/prefix sweep for the cheapest split (areas via half-area: 2 bins min cost).
  float bestCost = (float)n; // not splitting costs n intersections
  int bestB = -1;
  float area = 0;
  {
    float e0 = mx[0] - mn[0], e1 = mx[1] - mn[1], e2 = mx[2] - mn[2];
    area = e0 * e1 + e1 * e2 + e2 * e0;
    if (area <= 0) area = 1;
  }
  for (int b = 0; b < M_BINS - 1; ++b) {
    int nl = 0, nr = 0;
    float lmn[3] = {1e30f, 1e30f, 1e30f}, lmx[3] = {-1e30f, -1e30f, -1e30f};
    float rmn[3] = {1e30f, 1e30f, 1e30f}, rmx[3] = {-1e30f, -1e30f, -1e30f};
    for (int c = 0; c <= b; ++c) {
      nl += cnt[c];
      for (int a = 0; a < 3; ++a) {
        if (bmn[c][a] < lmn[a]) lmn[a] = bmn[c][a];
        if (bmx[c][a] > lmx[a]) lmx[a] = bmx[c][a];
      }
    }
    for (int c = b + 1; c < M_BINS; ++c) {
      nr += cnt[c];
      for (int a = 0; a < 3; ++a) {
        if (bmn[c][a] < rmn[a]) rmn[a] = bmn[c][a];
        if (bmx[c][a] > rmx[a]) rmx[a] = bmx[c][a];
      }
    }
    if (nl == 0 || nr == 0) continue;
    float la = (lmx[0] - lmn[0]) * (lmx[1] - lmn[1]) + (lmx[1] - lmn[1]) * (lmx[2] - lmn[2]) +
               (lmx[2] - lmn[2]) * (lmx[0] - lmn[0]);
    float ra = (rmx[0] - rmn[0]) * (rmx[1] - rmn[1]) + (rmx[1] - rmn[1]) * (rmx[2] - rmn[2]) +
               (rmx[2] - rmn[2]) * (rmx[0] - rmn[0]);
    float cost = 1.0f + (la * nl + ra * nr) / area;
    if (cost < bestCost) { bestCost = cost; bestB = b; }
  }
  if (bestB < 0) { // no split beats a leaf
    g_nodes[id].start = s; g_nodes[id].count = n;
    return id;
  }
  float pos = lo + (bestB + 1) * (cmx[axis] - cmn[axis]) / M_BINS;
  int m = m_partition(s, n, axis, pos);
  int l = m_build_rec(s, m - s);
  int r = m_build_rec(m, s + n - m);
  g_nodes[id].left = l; g_nodes[id].right = r;
  return id;
}

double mesh_build(void) {
  free(g_nodes); g_nodes = NULL; g_nnodes = 0; g_built = 0;
  if (g_nt <= 0) return -1;
  // Worst case: one node per triangle plus internal nodes.
  g_nodes = malloc(sizeof(MNode) * (size_t)(2 * g_nt + 1));
  if (!g_nodes) return -1;
  struct timespec t0, t1;
  clock_gettime(CLOCK_MONOTONIC, &t0);
  m_build_rec(0, g_nt);
  clock_gettime(CLOCK_MONOTONIC, &t1);
  g_buildMs = (t1.tv_sec - t0.tv_sec) * 1e3 + (t1.tv_nsec - t0.tv_nsec) / 1e6;
  g_built = 1;
  return g_buildMs;
}

int mesh_export(float *out, int cap) {
  if (!g_built || !g_nodes) return -1;
  int n = g_nnodes < cap ? g_nnodes : cap;
  for (int i = 0; i < n; ++i) {
    const MNode *nd = &g_nodes[i];
    out[10 * i + 0] = nd->mn[0]; out[10 * i + 1] = nd->mn[1]; out[10 * i + 2] = nd->mn[2];
    out[10 * i + 3] = nd->mx[0]; out[10 * i + 4] = nd->mx[1]; out[10 * i + 5] = nd->mx[2];
    out[10 * i + 6] = (float)nd->left; out[10 * i + 7] = (float)nd->right;
    out[10 * i + 8] = (float)nd->start; out[10 * i + 9] = (float)nd->count;
  }
  return n;
}

// Slab test of [tmin, tmax] against the box (inclusive so flat leaf boxes still hit). Handles zero direction components.
static int m_slab(const float o[3], const float inv[3], const int zero[3],
                  const float mn[3], const float mx[3], float tmax) {
  float tmin = 1e-3f;
  for (int a = 0; a < 3; ++a) {
    if (zero[a]) {
      if (o[a] < mn[a] || o[a] > mx[a]) return 0;
    } else {
      float t0 = (mn[a] - o[a]) * inv[a];
      float t1 = (mx[a] - o[a]) * inv[a];
      if (t0 > t1) { float t = t0; t0 = t1; t1 = t; }
      if (t0 > tmin) tmin = t0;
      if (t1 < tmax) tmax = t1;
      if (tmin > tmax) return 0;
    }
  }
  return 1;
}

static int m_tri_hit(const float o[3], const float d[3], int t, float *th, float nOut[3]) {
  const float *a = &g_v[3 * g_tri[3 * t]];
  const float *b = &g_v[3 * g_tri[3 * t + 1]];
  const float *c = &g_v[3 * g_tri[3 * t + 2]];
  float e1[3] = {b[0] - a[0], b[1] - a[1], b[2] - a[2]};
  float e2[3] = {c[0] - a[0], c[1] - a[1], c[2] - a[2]};
  float p[3] = {d[1] * e2[2] - d[2] * e2[1], d[2] * e2[0] - d[0] * e2[2], d[0] * e2[1] - d[1] * e2[0]};
  float det = e1[0] * p[0] + e1[1] * p[1] + e1[2] * p[2];
  if (fabsf(det) < 1e-12f) return 0;
  float inv = 1.0f / det;
  float tv[3] = {o[0] - a[0], o[1] - a[1], o[2] - a[2]};
  float u = (tv[0] * p[0] + tv[1] * p[1] + tv[2] * p[2]) * inv;
  if (u < 0 || u > 1) return 0;
  float q[3] = {tv[1] * e1[2] - tv[2] * e1[1], tv[2] * e1[0] - tv[0] * e1[2], tv[0] * e1[1] - tv[1] * e1[0]};
  float v = (d[0] * q[0] + d[1] * q[1] + d[2] * q[2]) * inv;
  if (v < 0 || u + v > 1) return 0;
  float tt = (e2[0] * q[0] + e2[1] * q[1] + e2[2] * q[2]) * inv;
  if (tt <= 1e-3f || tt >= *th) return 0;
  *th = tt;
  float w = 1.0f - u - v;
  if (g_n) {
    // Smooth shading: interpolate per-vertex normals (exact for the icosphere,
    // where they are radial). Falls back to the face normal if degenerate.
    const float *n0 = &g_n[3 * g_tri[3 * t]];
    const float *n1 = &g_n[3 * g_tri[3 * t + 1]];
    const float *n2 = &g_n[3 * g_tri[3 * t + 2]];
    float nx = w * n0[0] + u * n1[0] + v * n2[0];
    float ny = w * n0[1] + u * n1[1] + v * n2[1];
    float nz = w * n0[2] + u * n1[2] + v * n2[2];
    float l2 = nx * nx + ny * ny + nz * nz;
    if (l2 > 1e-24f) {
      float il = 1.0f / sqrtf(l2);
      nOut[0] = nx * il; nOut[1] = ny * il; nOut[2] = nz * il;
      return 1;
    }
  }
  float n[3] = {e1[1] * e2[2] - e1[2] * e2[1], e1[2] * e2[0] - e1[0] * e2[2], e1[0] * e2[1] - e1[1] * e2[0]};
  float il = 1.0f / sqrtf(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
  nOut[0] = n[0] * il; nOut[1] = n[1] * il; nOut[2] = n[2] * il;
  return 1;
}

int mesh_hit(const float o[3], const float d[3], float *tBest, float nOut[3]) {
  if (!g_built || g_nt == 0) return 0;
  float inv[3]; int zero[3];
  for (int a = 0; a < 3; ++a) {
    zero[a] = d[a] == 0.0f;
    inv[a] = zero[a] ? 0.0f : 1.0f / d[a];
  }
  int stack[64];
  int sp = 0; stack[sp++] = 0;
  int hit = 0;
  while (sp > 0) {
    int ni = stack[--sp];
    const MNode *nd = &g_nodes[ni];
    if (!m_slab(o, inv, zero, nd->mn, nd->mx, *tBest)) continue;
    if (nd->left < 0) {
      for (int i = nd->start; i < nd->start + nd->count; ++i)
        if (m_tri_hit(o, d, i, tBest, nOut)) hit = 1;
    } else {
      if (sp + 2 > 64) continue; // cannot happen for sane depths; skip rather than overflow
      stack[sp++] = nd->right;
      stack[sp++] = nd->left;
    }
  }
  return hit;
}

int mesh_occluded(const float o[3], const float d[3], float maxT) {
  if (!g_built || g_nt == 0) return 0;
  if (maxT <= 1e-3f) return 0;
  float inv[3]; int zero[3];
  for (int a = 0; a < 3; ++a) {
    zero[a] = d[a] == 0.0f;
    inv[a] = zero[a] ? 0.0f : 1.0f / d[a];
  }
  int stack[64];
  int sp = 0; stack[sp++] = 0;
  while (sp > 0) {
    int ni = stack[--sp];
    const MNode *nd = &g_nodes[ni];
    if (!m_slab(o, inv, zero, nd->mn, nd->mx, maxT)) continue;
    if (nd->left < 0) {
      for (int i = nd->start; i < nd->start + nd->count; ++i) {
        float th = maxT; float n[3];
        if (m_tri_hit(o, d, i, &th, n)) return 1;
      }
    } else {
      if (sp + 2 > 64) continue;
      stack[sp++] = nd->right;
      stack[sp++] = nd->left;
    }
  }
  return 0;
}

double mesh_build_ms(void) { return g_buildMs; }

// ---- Lean FFI wrappers (run inside native.m's translation unit) ----
lean_obj_res pt_mesh_set(b_lean_obj_arg verts, b_lean_obj_arg nrm, b_lean_obj_arg idx, b_lean_obj_arg col, uint32_t mirror) {
  size_t nv3 = lean_sarray_size(verts), ni3 = lean_sarray_size(idx);
  size_t nn3 = lean_sarray_size(nrm);
  if (lean_sarray_size(col) < 3 || nv3 % 3 != 0 || ni3 % 3 != 0 || (nn3 != 0 && nn3 != nv3))
    return lean_io_result_mk_ok(lean_box_uint32(1));
  double *vd = lean_float_array_cptr(verts);
  double *nd = nn3 ? lean_float_array_cptr(nrm) : NULL;
  double *id = lean_float_array_cptr(idx);
  double *cd = lean_float_array_cptr(col);
  float *v = malloc(sizeof(float) * (nv3 ? nv3 : 1));
  int *t = malloc(sizeof(int) * (ni3 ? ni3 : 1));
  float *wn = nn3 ? malloc(sizeof(float) * nn3) : NULL;
  float c[3];
  if (!v || !t || (nn3 && !wn)) { free(v); free(t); free(wn); return lean_io_result_mk_ok(lean_box_uint32(1)); }
  for (size_t i = 0; i < nv3; ++i) v[i] = (float)vd[i];
  for (size_t i = 0; i < ni3; ++i) t[i] = (int)id[i];
  for (size_t i = 0; i < nn3; ++i) wn[i] = (float)nd[i];
  for (int i = 0; i < 3; ++i) c[i] = (float)cd[i];
  int rc = mesh_set(v, (int)(nv3 / 3), t, (int)(ni3 / 3), wn, c, (int)mirror);
  free(v); free(t); free(wn);
  return lean_io_result_mk_ok(lean_box_uint32(rc == 0 ? 0 : 1));
}

lean_obj_res pt_mesh_build(void) {
  double ms = mesh_build();
  return lean_io_result_mk_ok(lean_box_float(ms));
}

lean_obj_res pt_mesh_clear(void) {
  mesh_clear();
  return io_unit();
}

lean_obj_res pt_mesh_stats(void) {
  lean_object *arr = lean_alloc_sarray(sizeof(double), 3, 3);
  double *d = lean_float_array_cptr(arr);
  d[0] = (double)mesh_tri_count(); d[1] = (double)mesh_node_count(); d[2] = g_buildMs;
  return lean_io_result_mk_ok(arr);
}

lean_obj_res pt_mesh_nodes(void) {
  int n = mesh_node_count();
  size_t m = (size_t)(n > 0 ? n : 0) * 10;
  lean_object *arr = lean_alloc_sarray(sizeof(double), m, m);
  if (m > 0) {
    float *tmp = malloc(sizeof(float) * m);
    if (tmp) {
      int w = mesh_export(tmp, n);
      double *d = lean_float_array_cptr(arr);
      for (size_t i = 0; i < (size_t)(w > 0 ? w : 0) * 10; ++i) d[i] = (double)tmp[i];
      free(tmp);
    }
  }
  return lean_io_result_mk_ok(arr);
}
