# lean-pathtracer

A small verified-then-fast Monte Carlo path tracer in Lean 4 (no Mathlib, core only).
It renders a Cornell-style box with a mirror ball, a matte ball and an area light.
The speed-ups are backed by machine-checked proofs.

Lean is the host for everything: it owns the scene (one shared buffer), the camera
math, input handling and the main loop. SDL2 provides the window, the Metal kernel
(`native/kernel.metal`, compiled at startup) is the fast GPU backend, and
`native/native.m` holds the SDL2/Metal-window glue plus a plain-C CPU reference
tracer (same algorithm, GCD-parallel).

```bash
brew install elan-init          # once; toolchain pinned in lean-toolchain
lake build                      # compiles code AND checks every proof
.lake/build/bin/pathtracer            # real-time viewer, 640x360 (needs a Mac display + GPU)
.lake/build/bin/pathtracer bench      # headless benchmark, all backends + screenshots
.lake/build/bin/pathtracer bench 320 180 1 0 lean   # Lean backend only (no GPU needed)
.lake/build/bin/pathtracer render 640 480 256 hi.ppm  # original verified offline renderer
sips -s format png out.ppm --out out.png   # macOS: view as PNG
```

Run viewer/bench from inside `lean-pathtracer/`, because the Metal kernel loads
from the relative path `native/kernel.metal`.

Viewer controls: drag the mouse or use the arrow keys to look, WASD to move, Q/E
for down/up, shift to move faster. `1`, `2`, `3` switch between Metal, C and pure
Lean. `[` and `]` change samples per frame, `R` resets, `Esc` quits.

## What is verified

| Where | Guarantee |
|---|---|
| `Verified.lean` `accumSpec_eq_accumLoop` | The sample accumulator is written as a clear spec (`List.range` + `foldl`). A tail-recursive, allocation-free loop is **proven equal** for any `op`, including Float math. `@[csimp]` makes the compiler use the loop everywhere. |
| `Render.lean` `trace` | Recursion is structural on the bounce budget, so Lean proves it **terminates** (no `partial`). |
| `Render.lean` `render` / `toPPM` | The image is a `Vector (Vector V3 w) h`, indexed by `Fin`, so every pixel access is **proven in bounds** at compile time, with no runtime checks or panics. |
| `Scene.lean` `Scene.get` / `Fast` kernel | The fast Lean tracer keeps the scene in one flat `FloatArray` with a proven `size = count * stride` invariant; every scene-buffer read is justified by `idx_lt`, so the hot loop has no bounds checks. Every function in it is total, no `partial`. |

Float arithmetic itself is not modelled (Lean's `Float` is opaque IEEE-754). The proofs cover the program's structure, not its numerics. The Metal and C backends are not verified; they consume the same scene buffer so all three render the same view (check with `bench`, which writes `shot_metal.ppm`, `shot_c.ppm`, `shot_lean.ppm` at equal spp).

## Backends and performance

| Backend | How it runs |
|---|---|
| Metal GPU (`1`) | `trace` kernel, one thread per pixel, private accumulation buffer. Needs a Mac with a Metal device; `bench` skips it with a note when none is present (e.g. headless CI). |
| C on CPU, 8 threads (`2`) | Same algorithm in float32, `dispatch_apply` over rows. |
| Pure Lean on CPU (`3`) | `PathTracer.Fast.renderBand`: row bands rendered as tasks on Lean's worker pool; the image accumulator is a uniquely-owned `FloatArray` updated in place. |

Optimizations in pure Lean:

- Float literals hoisted to top-level constants (rebuilding them inside recursion costs bignum math on every bounce).
- Row bands via `Task.spawn` on Lean's thread pool (one task per band, not one OS thread per frame).
- Uniquely-owned `FloatArray` accumulators with `set!` in place; `finish` reads `r/g/b` first so the array stays uniquely referenced.
- `renderBand` carries `(j, k, x, y, ywx, i)` counters incrementally: no per-sample `Nat` `/` or `%`, `seed.toUInt32`/`w.toFloat`/`h.toFloat` hoisted out of the loop.

Known limits: the viewer waits on the GPU each frame and copies the image through SDL rather than drawing straight to the screen; pushing Metal further (async frames, Metal-layer presentation) would close more of the gap. The macOS SDK path is queried from `xcrun --show-sdk-path` at compile time with a fallback constant for linking.
