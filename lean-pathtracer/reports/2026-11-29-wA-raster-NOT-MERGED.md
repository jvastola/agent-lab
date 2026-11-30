# Worker report — wA (raster G-buffer, H47/H48)

## What changed

New rasterized G-buffer for the analytic scene (RESEARCH.md §8, first hybrid stage):

- `native/raster.metal` — Metal render pipeline (`gbuf_vert`/`gbuf_frag`) plus
  compute ray-cast baseline (`gbuf_trace`). Walls/lights drawn as quads (planes:
  one fullscreen triangle), spheres as screen-space impostor quads; the fragment
  shader reconstructs the pixel-center ray from interpolated NDC and solves the
  exact ray–primitive intersection (same epsilons/branches as `kernel.metal`),
  discarding misses. Depth `d = t/(t+1000)` + `Less` resolves overlaps in
  primitive order. MRT: `R32Uint` object ID (index+1), `RGBA32Float` (t, normal).
  The compute kernel uses bitwise-identical ray/intersection math.
- `native/raster.m` / `native/raster.h` — plain C API (`raster_init/set_scene/run`,
  backend 0 = Metal / 1 = CPU, mode 0 = raster / 1 = ray-cast; per-mode ID, depth,
  normal buffers). The CPU fallback shares the quad builder: software bbox raster
  (exact per-bbox solve + depth test) and a plain center-ray loop.
- `PathTracer/Raster.lean` — `App.raster [W H] [--cpu]`: per probe scene
  (`showcase`, `lights32`, `lights128`, `spheres1000`) one warm-up + 5 interleaved
  timed rounds per mode, then fresh runs for buffer comparison. Prints
  `raster scene=... match=... differs=... depthMean=... depthWorst=...` and
  `timing scene=... raster_ms=... ray_ms=... ratio=...` lines. Without `--cpu`
  and without a Metal device it prints `NO_METAL` and exits 2.
- `PathTracer/Scene.lean` — `manySpheres n` (disk light + 6 walls + n grid
  spheres) and `sceneNamed "spheres<N>"` (`spheres1000` = 1007 prims).
- `PathTracer/FFI.lean`, `Main.lean` (`raster` subcommand + usage),
  `lakefile.lean` (new `raster.o` target, linked into `pathtracer`).
- `validate/H47.sh`, `validate/H48.sh` — follow the README contract (one
  `Hxx RESULT` summary line; exit 0/1/2; exit 2 on NO_METAL). Both also try an
  offline `xcrun metal` compile check of `raster.metal`, skipped with a note when
  the Metal Toolchain is absent.
- `hypotheses/H47.md`, `H48.md` → IMPLEMENTED with sandbox numbers (below);
  acceptance rules were fixed before running and are unchanged.
- 8 new PROPOSED hypotheses `hypotheses/H61.md`–`H68.md` + registry rows
  (any-hit shadows, depth precision, overdraw bound, visibility buffer, motion
  reprojection, half-res raster, CPU scaling claim, normal agreement).

`pathtracer check` is unaffected (new code path only; verified `--no-metal`
still passes). No new theorems/axioms; no `sorry`/`admit`/`partial`/`unsafe` in
new or changed Lean code (`grep` clean, build warning-free).

## Commands run (from the project root)

- `lake build` — clean, no warnings.
- `pathtracer raster 640 360 --cpu` — sandbox numbers (below).
- `pathtracer raster 640 360` — `NO_METAL ...`, exit 2.
- `pathtracer check 160 90 64 --no-metal` — all PASS (worst tile 0.25).
- `bash validate/H47.sh` / `bash validate/H48.sh` — exit 2 (no Metal here).

## Raw results (sandbox, `--cpu`, 2026-11-29, Apple M1 — NOT confirmation)

```
raster backend=cpu size=640x360
raster scene=showcase prims=15 match=100.00 differs=0 total=230400 depthMean=0.00 depthWorst=0.00
timing scene=showcase prims=15 raster_ms=7.84 ray_ms=12.61 ratio=0.62
raster scene=lights32 prims=44 match=100.00 differs=0 total=230400 depthMean=0.00 depthWorst=0.00
timing scene=lights32 prims=44 raster_ms=8.24 ray_ms=43.05 ratio=0.19
raster scene=lights128 prims=140 match=100.00 differs=0 total=230400 depthMean=0.00 depthWorst=0.00
timing scene=lights128 prims=140 raster_ms=8.64 ray_ms=147.87 ratio=0.06
raster scene=spheres1000 prims=1007 match=100.00 differs=0 total=230400 depthMean=0.00 depthWorst=0.00
timing scene=spheres1000 prims=1007 raster_ms=100.93 ray_ms=992.34 ratio=0.10
```

H47 predicates hold on CPU (100.00 >= 99.9 both scenes); H48 predicates hold on
CPU too (100.93 <= 992.34; 0.10 < 0.62). These exercise the harness and the
shared math, not the Metal claim. Other CPU-heavy agents ran concurrently;
rounds are interleaved and all raw numbers are above.

## What I could not do

- No Metal validation here: the sandbox's `MTLCreateSystemDefaultDevice`
  returns nil and the `metal` offline compiler is missing (`xcodebuild
  -downloadComponent MetalToolchain` was not available). The `.metal` source is
  written carefully against the same math as `kernel.metal` but has never been
  compiled — the GPU run is the first compile test. If the runtime compile
  fails, `rasterInit` throws and the scripts report it (exit 3 on build/parse
  failure, exit 1 on mismatch).
- Metal depth/stencil + `R32Uint` render-target usage follows the standard
  pattern but is untested; watch the first GPU run for validation-layer errors.

## Exact steps for the GPU validation run

On the real Mac (Metal device + Toolchain), from this directory:

1. `lake build`
2. `xcrun -sdk macosx metal -c native/raster.metal -o /tmp/x.air` (offline check)
3. `.lake/build/bin/pathtracer raster 640 360` (Metal backend, ~1 min)
4. `bash validate/H47.sh; echo $?` → expect 0 with `match >= 99.9` lines
5. `bash validate/H48.sh; echo $?` → expect 0 (`raster_ms <= ray_ms` at
   spheres1000 and ratio falling 15 → 1000 prims)
6. `bash validate/run_all.sh` for the full table; on success mark H47/H48
   CONFIRMED (only this run can confirm).
