// H49 unit test: closed-form N-gon irradiance vs high-sample Monte Carlo.
// Standalone: cc -O2 -o /tmp/h49_unit native/test_analytic.c -lm
// Exit 0 iff every case matches within tolerance (prints all raw numbers).
#include <math.h>
#include <stdio.h>
#include "analytic_light.h"

static unsigned long long g_rs = 0x123456789abcdefULL;
static inline double rnd(void) {  // xorshift64*
  g_rs ^= g_rs >> 12; g_rs ^= g_rs << 25; g_rs ^= g_rs >> 27;
  return (g_rs * 0x2545F4914F6CDD1DULL) / 18446744073709551616.0;
}

// MC estimate of int_disk cs*cl/d^2 dA (Le=1, no occlusion), uniform sampling.
static double mc_int(float cx, float cy, float cz, float lnx, float lny, float lnz,
                     float R, float px, float py, float pz,
                     float nx, float ny, float nz, long n) {
  float ax = fabsf(lnx) > 0.1f ? 0 : 1, ay = fabsf(lnx) > 0.1f ? 1 : 0;
  float lux = ay*lnz, luy = -ax*lnz, luz = ax*lny - ay*lnx;
  float il = 1/sqrtf(lux*lux+luy*luy+luz*luz); lux*=il; luy*=il; luz*=il;
  float lvx = lny*luz-lnz*luy, lvy = lnz*lux-lnx*luz, lvz = lnx*luy-lny*lux;
  double sum = 0;
  for (long i = 0; i < n; ++i) {
    double u1 = rnd(), u2 = rnd();
    float rr = R * sqrtf((float)u1), ph = 6.2831853f * (float)u2;
    float qx = cx + cosf(ph)*rr*lux + sinf(ph)*rr*lvx;
    float qy = cy + cosf(ph)*rr*luy + sinf(ph)*rr*lvy;
    float qz = cz + cosf(ph)*rr*luz + sinf(ph)*rr*lvz;
    float wx = qx-px, wy = qy-py, wz = qz-pz;
    float d2 = wx*wx+wy*wy+wz*wz, dist = sqrtf(d2);
    float cs = (nx*wx+ny*wy+nz*wz)/dist;
    float cl = -(lnx*wx+lny*wy+lnz*wz)/dist;
    if (cs > 0 && cl > 0) sum += cs*cl/d2;
  }
  return sum / n * 3.141592653589793 * R * R;
}

static int fails = 0;
static void check(const char *name,
                  float cx, float cy, float cz, float lnx, float lny, float lnz, float R,
                  float px, float py, float pz, float nx, float ny, float nz,
                  double tol) {
  float G = h49_disk_G(cx,cy,cz,lnx,lny,lnz,R,px,py,pz,nx,ny,nz);
  double mc = mc_int(cx,cy,cz,lnx,lny,lnz,R,px,py,pz,nx,ny,nz,2000000);
  double rel = fabs(G - mc) / (mc > 0 ? mc : 1);
  int ok = G >= 0 && rel <= tol;
  if (!ok) fails++;
  printf("%-14s G=%12.5f  MC=%12.5f  relerr=%7.4f%%  tol=%.2f%%  %s\n",
         name, G, mc, 100*rel, 100*tol, ok ? "OK" : "FAIL");
}

int main(void) {
  const double tol = 0.01;
  // Showcase warm light: center (28,79.95,55) n=(0,-1,0) R=9
  check("floor-center", 28,79.95f,55, 0,-1,0, 9,  50,0.1f,80, 0,1,0, tol);
  check("floor-under",  28,79.95f,55, 0,-1,0, 9,  28,0.1f,55, 0,1,0, tol);
  check("back-wall",    28,79.95f,55, 0,-1,0, 9,  50,40,0.1f, 0,0,1, tol);
  check("side-wall",    28,79.95f,55, 0,-1,0, 9,  0.1f,40,60, 1,0,0, tol);
  check("tilted-45",    28,79.95f,55, 0,-1,0, 9,  50,20,80, 0,0.7071f,0.7071f, tol);
  check("near-field",   28,79.95f,55, 0,-1,0, 9,  30,70,57, 0,1,0, tol);
  check("far-corner",   72,79.95f,55, 0,-1,0, 9,  5,5,165, 0.3f,0.9f,0.3f, tol);
  // manyLights small light R=3
  check("small-light",  12,79.95f,25, 0,-1,0, 3,  50,10,80, 0,1,0, tol);
  check("small-near",   12,79.95f,25, 0,-1,0, 3,  14,70,27, 0,1,0, tol);
  // White small showcase light R=5
  check("white-mid",    50,79.95f,100, 0,-1,0, 5,  60,30,90, -0.2f,0.9f,0.4f, tol);
  if (fails) { printf("H49-UNIT FAIL (%d cases)\n", fails); return 1; }
  printf("H49-UNIT OK\n");
  return 0;
}
