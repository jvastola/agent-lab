// sdl-host: tiny SDL2 window/input helper for the Lean path tracer.
//
// Why a separate process? Lean runs user code on a worker thread, but macOS
// AppKit (used by SDL2's Cocoa backend) requires the window, event pump and
// main menu to live on the OS main thread. This helper IS a plain C program,
// so its main() runs on the true main thread and SDL is happy. Lean spawns it
// with `w h scale title` argv and drives it over pipes:
//
//   Lean -> host (stdin):  'F' + w*h*4 RGBA bytes   (present one frame)
//                          'I' + u32 srcLen + kernel source + u32 count + count*20 f32 scene
//                              (init the in-process Metal backend; reply "ok" or "err <msg>")
//                          'S' + u32 count + count*20 f32   (scene update, no reply)
//                          'M' + 14 f32 camera + u32 accum, seed, spp, depth + f32 clampMax, history
//                              (render with Metal here and present: no pixels cross the pipe)
//                          'T' + u16LE len + title  (retitle, no reply)
//                          'Q'                      (quit)
//   host -> Lean (stdout): one text line per frame:
//                          "quit fwd right up dx dy backend sppD reset fast pause ris depthD sceneStep"
//
// EOF on stdin also quits. Lockstep: exactly one reply line per 'F'.
#include <SDL.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "metal_backend.h"
#include "upscale.h"

// ---- Viewer MetalFX upscaling (H50, confirmed): 0 off, 1 spatial, 2 temporal ----
// Spatial: path-trace at half resolution (normal accumulation while still), upscale to full.
// Temporal: a fresh half-res frame each frame with a Halton sub-pixel jitter, depth and motion
// vectors; MetalFX accumulates history across frames (reset on mode or scene change).
static int g_upMode = 0, g_upReset = 1;
static uint32_t g_upFrame = 0;
static float g_prevCam[14];
static int g_havePrev = 0;

static float halton(uint32_t i, uint32_t b) {
  float f = 1.0f, r = 0.0f;
  while (i > 0) { f /= (float)b; r += f * (float)(i % b); i /= b; }
  return r;
}

// Switch modes; returns the mode actually in effect (falls back to 0 if unsupported).
static int set_upscale(int mode, int w, int h) {
  uint32_t sup = up_supported();
  if (mode == 1 && !(sup & 1)) mode = 0;
  if (mode == 2 && !(sup & 2)) mode = 0;
  up_destroy();
  if (mode == 0) {
    mb_resize((uint32_t)w, (uint32_t)h);
    mb_set_aux(0, 0, 0, NULL);
  } else {
    const char *re = mb_resize((uint32_t)(w / 2), (uint32_t)(h / 2));
    fprintf(stderr, "sdl-host upscale: mode %d, render %dx%d -> %dx%d, resize %s\n", mode, w / 2, h / 2, w, h, re ? re : "ok");
    const char *e = up_create(mode, (uint32_t)(w / 2), (uint32_t)(h / 2), (uint32_t)w, (uint32_t)h);
    if (e) { fprintf(stderr, "sdl-host upscale: %s\n", e); mb_resize((uint32_t)w, (uint32_t)h); mb_set_aux(0, 0, 0, NULL); mode = 0; }
  }
  g_upMode = mode; g_upReset = 1; g_upFrame = 0; g_havePrev = 0;
  return mode;
}

static SDL_Window *g_win;
static SDL_Renderer *g_ren;
static SDL_Texture *g_tex;
static int g_w, g_h;
static uint8_t *g_px;

static size_t read_full(void *buf, size_t n) {
  size_t got = 0;
  while (got < n) {
    size_t r = fread((char *)buf + got, 1, n - got, stdin);
    if (r == 0) return got; // EOF or error
    got += r;
  }
  return got;
}

int main(int argc, char **argv) {
  if (argc < 4) {
    fprintf(stderr, "usage: sdl-host W H scale [title]\n");
    return 1;
  }
  g_w = atoi(argv[1]);
  g_h = atoi(argv[2]);
  int scale = atoi(argv[3]);
  const char *title = argc > 4 ? argv[4] : "pathtracer";
  if (g_w <= 0 || g_h <= 0 || scale <= 0) {
    fprintf(stderr, "sdl-host: bad dimensions\n");
    return 1;
  }
  setvbuf(stdout, NULL, _IONBF, 0); // reply lines must not buffer
  if (SDL_Init(SDL_INIT_VIDEO) != 0) {
    fprintf(stderr, "sdl-host SDL: %s\n", SDL_GetError());
    return 1;
  }
  g_win = SDL_CreateWindow(title, SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED,
                           g_w * scale, g_h * scale, SDL_WINDOW_ALLOW_HIGHDPI);
  if (!g_win) {
    fprintf(stderr, "sdl-host window: %s\n", SDL_GetError());
    return 1;
  }
  SDL_RaiseWindow(g_win);  // come to the front even when launched from a background shell
  SDL_SetHint(SDL_HINT_RENDER_SCALE_QUALITY, "1");
  g_ren = SDL_CreateRenderer(g_win, -1, SDL_RENDERER_ACCELERATED);
  if (!g_ren) {
    fprintf(stderr, "sdl-host renderer: %s\n", SDL_GetError());
    return 1;
  }
  g_tex = SDL_CreateTexture(g_ren, SDL_PIXELFORMAT_ABGR8888,
                            SDL_TEXTUREACCESS_STREAMING, g_w, g_h);
  if (!g_tex) {
    fprintf(stderr, "sdl-host texture: %s\n", SDL_GetError());
    return 1;
  }
  g_px = malloc((size_t)g_w * g_h * 4);
  if (!g_px) {
    fprintf(stderr, "sdl-host: out of memory\n");
    return 1;
  }

  int dragging = 0;
  for (;;) {
    int t = fgetc(stdin);
    if (t == EOF || t == 'Q') break;
    if (t == 'T') {
      uint8_t lb[2];
      if (read_full(lb, 2) < 2) break;
      int n = lb[0] | (lb[1] << 8);
      char *s = malloc((size_t)n + 1);
      if (!s) break;
      if (read_full(s, (size_t)n) < (size_t)n) { free(s); break; }
      s[n] = '\0';
      SDL_SetWindowTitle(g_win, s);
      free(s);
      continue;
    }
    if (t == 'I') {
      uint32_t n;
      if (read_full(&n, 4) < 4) break;
      char *src = malloc((size_t)n + 1);
      if (!src || read_full(src, n) < n) { free(src); break; }
      src[n] = '\0';
      uint32_t count;
      if (read_full(&count, 4) < 4) { free(src); break; }
      float *prims = malloc(sizeof(float) * 20 * (count ? count : 1));
      if (!prims || read_full(prims, sizeof(float) * 20 * count) < sizeof(float) * 20 * count) {
        free(src); free(prims); break;
      }
      const char *err = mb_init(src, prims, count, (uint32_t)g_w, (uint32_t)g_h);
      free(src); free(prims);
      if (err) {
        printf("err ");
        for (const char *c = err; *c; ++c) putchar(*c == '\n' ? ' ' : *c);
        printf("\n");
      } else {
        printf("ok\n");
      }
      continue;
    }
    if (t == 'S') {   // scene update (animation): u32 count + count*20 f32
      uint32_t count;
      if (read_full(&count, 4) < 4) break;
      float *prims = malloc(sizeof(float) * 20 * (count ? count : 1));
      if (!prims || read_full(prims, sizeof(float) * 20 * count) < sizeof(float) * 20 * count) { free(prims); break; }
      mb_set_scene(prims, count);
      free(prims);
      g_upReset = 1;   // a new scene invalidates the temporal scaler's history
      continue;
    }
    if (t == 'V') {   // moving-sphere bounds: u32 n + n*4 f32 (no reply)
      uint32_t n;
      if (read_full(&n, 4) < 4 || n > 64) break;
      float b[256];
      if (read_full(b, 16 * n) < 16 * n) break;
      mb_set_movers(b, n);
      continue;
    }
    if (t == 'U') {   // upscaling mode: u32 (0 off, 1 spatial, 2 temporal); reply "up <mode in effect>"
      uint32_t m;
      if (read_full(&m, 4) < 4) break;
      printf("up %d\n", set_upscale((int)m, g_w, g_h));
      continue;
    }
    if (t == 'O') {   // Metal options: u32 ris, spatial, flags (no reply)
      uint32_t o[3];
      if (read_full(o, sizeof o) < sizeof o) break;
      mb_set_options(o[0], o[1], o[2]);
      continue;
    }
    const void *frame;
    if (t == 'M') {
      float cam[14];
      uint32_t u[4];
      float clamp_max, hist;
      if (read_full(cam, sizeof cam) < sizeof cam || read_full(u, sizeof u) < sizeof u ||
          read_full(&clamp_max, 4) < 4 || read_full(&hist, 4) < 4) break;
      mb_set_history(hist);
      if (g_upMode == 2) {
        // temporal: fresh jittered half-res frame; MetalFX does the accumulation
        float jx = halton(g_upFrame % 64 + 1, 2) - 0.5f, jy = halton(g_upFrame % 64 + 1, 3) - 0.5f;
        mb_set_aux(7, jx, jy, g_havePrev ? g_prevCam : cam);
        mb_render(cam, 0, u[1], u[2], u[3], clamp_max);
        const char *e = up_run(jx, jy, 1.0f, 1.0f, g_upReset);
        g_upReset = 0; ++g_upFrame;
        memcpy(g_prevCam, cam, sizeof cam); g_havePrev = 1;
        frame = e ? mb_output() : up_output();
      } else if (g_upMode == 1) {
        // spatial: half-res path tracing with normal accumulation, then upscale
        mb_set_aux(4, 0, 0, NULL);
        mb_render(cam, u[0], u[1], u[2], u[3], clamp_max);
        const char *e = up_run(0, 0, 1.0f, 1.0f, 0);
        frame = e ? mb_output() : up_output();
      } else {
        mb_render(cam, u[0], u[1], u[2], u[3], clamp_max);
        frame = mb_output();
      }
    } else if (t == 'F') {
      if (read_full(g_px, (size_t)g_w * g_h * 4) < (size_t)g_w * g_h * 4) break;
      frame = g_px;
    } else {
      continue; // ignore unknown opcodes
    }
    SDL_UpdateTexture(g_tex, NULL, frame, g_w * 4);
    SDL_RenderCopy(g_ren, g_tex, NULL, NULL);
    SDL_RenderPresent(g_ren);

    double v[15] = {0};
    SDL_Event e;
    while (SDL_PollEvent(&e)) {
      switch (e.type) {
        case SDL_QUIT: v[0] = 1; break;
        case SDL_MOUSEBUTTONDOWN:
          dragging = 1; SDL_SetRelativeMouseMode(SDL_TRUE); break;
        case SDL_MOUSEBUTTONUP:
          dragging = 0; SDL_SetRelativeMouseMode(SDL_FALSE); break;
        case SDL_MOUSEMOTION:
          if (dragging) { v[4] += e.motion.xrel; v[5] += e.motion.yrel; }
          break;
        case SDL_KEYDOWN:
          switch (e.key.keysym.sym) {
            case SDLK_ESCAPE: v[0] = 1; break;
            case SDLK_1: v[6] = 1; break;
            case SDLK_2: v[6] = 2; break;
            case SDLK_3: v[6] = 3; break;
            case SDLK_RIGHTBRACKET: v[7] += 1; break;
            case SDLK_LEFTBRACKET: v[7] -= 1; break;
            case SDLK_r: v[8] = 1; break;
            case SDLK_p: v[10] = 1; break;   // pause / resume animation
            case SDLK_l: v[11] = 1; break;   // toggle RIS light sampling
            case SDLK_EQUALS: case SDLK_PLUS: v[12] = 1; break; // increase path depth
            case SDLK_MINUS: v[12] = -1; break; // decrease path depth
            case SDLK_n: v[13] += 1; break;     // next demo scene
            case SDLK_b: v[13] -= 1; break;     // previous demo scene
            case SDLK_u: v[14] = 1; break;      // cycle upscaling: off -> spatial -> temporal
            default: break;
          }
          break;
        default: break;
      }
    }
    const uint8_t *k = SDL_GetKeyboardState(NULL);
    v[1] = (double)k[SDL_SCANCODE_W] - k[SDL_SCANCODE_S];
    v[2] = (double)k[SDL_SCANCODE_D] - k[SDL_SCANCODE_A];
    v[3] = (double)k[SDL_SCANCODE_E] - k[SDL_SCANCODE_Q];
    v[4] += 12.0 * ((double)k[SDL_SCANCODE_RIGHT] - k[SDL_SCANCODE_LEFT]);
    v[5] += 12.0 * ((double)k[SDL_SCANCODE_DOWN] - k[SDL_SCANCODE_UP]);
    v[9] = (double)(k[SDL_SCANCODE_LSHIFT] || k[SDL_SCANCODE_RSHIFT]);
    printf("%g %g %g %g %g %g %g %g %g %g %g %g %g %g %g\n",
           v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], v[9], v[10], v[11], v[12], v[13], v[14]);
  }
  free(g_px);
  SDL_Quit();
  return 0;
}
