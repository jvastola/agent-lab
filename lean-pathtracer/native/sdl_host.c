// sdl-host: tiny SDL2 window/input helper for the Lean path tracer.
//
// Why a separate process? Lean runs user code on a worker thread, but macOS
// AppKit (used by SDL2's Cocoa backend) requires the window, event pump and
// main menu to live on the OS main thread. This helper IS a plain C program,
// so its main() runs on the true main thread and SDL is happy. Lean spawns it
// with `w h scale title` argv and drives it over pipes:
//
//   Lean -> host (stdin):  'F' + w*h*4 RGBA bytes   (present one frame)
//                          'T' + u16LE len + title  (retitle, no reply)
//                          'Q'                      (quit)
//   host -> Lean (stdout): one text line per frame:
//                          "quit fwd right up dx dy backend sppD reset fast"
//
// EOF on stdin also quits. Lockstep: exactly one reply line per 'F'.
#include <SDL.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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
    if (t != 'F') continue; // ignore unknown opcodes
    if (read_full(g_px, (size_t)g_w * g_h * 4) < (size_t)g_w * g_h * 4) break;
    SDL_UpdateTexture(g_tex, NULL, g_px, g_w * 4);
    SDL_RenderCopy(g_ren, g_tex, NULL, NULL);
    SDL_RenderPresent(g_ren);

    double v[10] = {0};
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
    printf("%g %g %g %g %g %g %g %g %g %g\n",
           v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], v[9]);
  }
  free(g_px);
  SDL_Quit();
  return 0;
}
