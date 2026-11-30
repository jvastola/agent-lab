// H49: closed-form unshadowed irradiance from a uniform-disk area light.
//
// A general disk-to-point form factor has no elementary closed form (the
// projected solid angle of a disk needs elliptic integrals), so we use the
// exact irradiance of the AREA-MATCHED regular N-gon inscribed in the disk.
// For a uniform polygonal source the irradiance is elementary (Stokes'
// theorem on the sphere; Van Oosterom & Strackee 1983 for the solid angle,
// Snyder 1996 "Area Light Sources and Shadows" for the irradiance edge sum):
//
//   E = (Le/2) * sum_edges  phi_e * (n . m_e)
//
// where a,b are consecutive vertex vectors from the shading point P,
// phi_e = angle(a,b), m_e = (a x b)/|a x b|. Vertices wind CCW around the
// P->light axis (theta decreasing around the light normal); the unit test
// checks the sign against Monte Carlo. The N-gon is scaled by
// s = sqrt(2*pi/(N*sin(2*pi/N))) so its area equals the disk area pi*R^2;
// the remaining shape error is measured in native/test_analytic.c.
//
// Returns G = E/Le = (1/2)*sum phi*(n.m) (area units), or -1.0f if any
// vertex is below the receiver horizon or behind the light (caller must
// fall back to Monte Carlo for that site).

#pragma once
#include <math.h>

#define H49_NGON 8

static inline float h49_disk_G(
    float cx, float cy, float cz,       // light center
    float lnx, float lny, float lnz,   // light normal (unit)
    float R,                           // disk radius
    float px, float py, float pz,       // shading point
    float nx, float ny, float nz) {    // shading normal (unit)
  // Orthonormal basis of the light plane (same axis-trick as the NEE sampler).
  float ax = fabsf(lnx) > 0.1f ? 0.0f : 1.0f;
  float ay = fabsf(lnx) > 0.1f ? 1.0f : 0.0f;
  float lux = ay * lnz, luy = -ax * lnz, luz = ax * lny - ay * lnx;
  float il = 1.0f / sqrtf(lux * lux + luy * luy + luz * luz);
  lux *= il; luy *= il; luz *= il;
  float lvx = lny * luz - lnz * luy;
  float lvy = lnz * lux - lnx * luz;
  float lvz = lnx * luy - lny * lux;
  // Area-match scale for the inscribed N-gon.
  const float pi = 3.141592653589793f;
  float s = sqrtf(2.0f * pi / ((float)H49_NGON * sinf(2.0f * pi / (float)H49_NGON)));
  float r = s * R;
  float ux[H49_NGON][3];
  for (int j = 0; j < H49_NGON; ++j) {
    // theta decreasing = CW around +n_L = CCW around the P->light axis.
    float th = -2.0f * pi * (float)j / (float)H49_NGON;
    float co = cosf(th) * r, si = sinf(th) * r;
    ux[j][0] = cx + co * lux + si * lvx - px;
    ux[j][1] = cy + co * luy + si * lvy - py;
    ux[j][2] = cz + co * luz + si * lvz - pz;
    // Horizon / facing checks on every vertex (convex gon: vertices suffice).
    if (nx * ux[j][0] + ny * ux[j][1] + nz * ux[j][2] <= 0.0f) return -1.0f;
    if (lnx * ux[j][0] + lny * ux[j][1] + lnz * ux[j][2] >= 0.0f) return -1.0f;
  }
  float sum = 0.0f;
  for (int j = 0; j < H49_NGON; ++j) {
    const float *a = ux[j], *b = ux[(j + 1) % H49_NGON];
    float crx = a[1] * b[2] - a[2] * b[1];
    float cry = a[2] * b[0] - a[0] * b[2];
    float crz = a[0] * b[1] - a[1] * b[0];
    float sn = sqrtf(crx * crx + cry * cry + crz * crz);
    if (sn <= 0.0f) continue;
    float dot = a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
    float phi = atan2f(sn, dot);
    sum += phi * (nx * crx + ny * cry + nz * crz) / sn;
  }
  return 0.5f * sum;
}
