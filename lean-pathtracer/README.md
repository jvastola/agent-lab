# lean-pathtracer

A small Monte Carlo path tracer in Lean 4 (v4.36, no Mathlib, core only).
It renders a Cornell-style box (red/blue/white walls, floor, ceiling) with a
mirror ball, a matte ball and a disk area light on the ceiling, using
next-event estimation (NEE). Lean owns the scene (one shared flat buffer), the
camera math and the main loop; faster backends do the same algorithm on the
same buffer.

## Requirements and build

- Lean 4.36 via `elan` (pinned in `lean-toolchain`), Xcode command-line tools,
  SDL2 under `/opt/homebrew` (headers in `/opt/homebrew/include/SDL2`,
  libs in `/opt/homebrew/lib`).
- The macOS SDK path is resolved from `xcrun --show-sdk-path` at Lake
  configuration time (`run_io getMacSDK` in `lakefile.lean`), with a fallback
  to the standard Xcode SDK path, so `lake build` survives Xcode moves/updates.

```bash
lake build
.lake/build/bin/pathtracer help
```

`lake build` also compiles the `sdl-host` window helper and places it next to
the binary (`.lake/build/bin/sdl-host`).

## The three backends

| Backend | Where | How it runs |
|---|---|---|
| Metal GPU | `native/kernel.metal` (compiled at runtime from `native/kernel.metal` via `Host.projectFile`) | `trace` kernel, one thread per pixel, private accumulation buffer. Needs a Mac with a Metal device. |
| C on CPU | `native/native.m` (`cInit` / `cRender`) | Same algorithm in float32, `dispatch_apply` over rows (8 threads). |
| Pure Lean on CPU | `PathTracer/Fast.lean` (`Fast.renderBand`, driven by `App.LeanCpu.frame`) | Row bands rendered as `Task`s on Lean's worker pool; the image accumulator is a uniquely-owned `FloatArray` updated in place with `set!`; per-sample state is float64. |

All three consume the same flat scene buffer (`Scene`: `count * 20` floats) and
the same 16-float camera buffer, and use the same PCG hash RNG stream per
`(pixel, sample)` so runs are comparable.

## Viewer (two-process design)

`pathtracer [W H] [scale]` (defaults `640 360`, scale `2`) opens the real-time
viewer. It needs a Mac display and GPU and was not run headless here.

Two processes because SDL2/Cocoa requires the window and event pump on the OS
main thread, while Lean user code runs on a worker thread:

- `sdl-host` (`native/sdl_host.c`) is a plain C program whose `main` owns the
  window. Lean spawns it (`Host.spawn`) and drives it over pipes: Lean sends
  `F` + `W*H*4` RGBA bytes per frame, `T` + length + title to retitle, `Q` to
  quit; the host replies with one text line per frame
  (`quit fwd right up dx dy backend sppD reset fast`). Lockstep: exactly one
  reply per `F`.
- Lean renders each frame with the selected backend and `Host.present`s the
  RGBA bytes. The window title shows backend, fps, Msamples/s, spp/frame and
  accumulated spp.

Controls (from `App.viewer` / `sdl_host.c`):

- drag mouse (hold button) or arrow keys: look; `W`/`S` move forward/back,
  `A`/`D` strafe, `Q`/`E` down/up, `Shift` = fast (60 → 180 units/s).
- `1` / `2` / `3`: switch to Metal / C / pure Lean.
- `[` / `]`: halve / double spp per frame (1–64). `R`: reset accumulation.
  `Esc` or window close: quit.
- Moving the camera, switching backends, changing spp or pressing `R` resets
  accumulation.

The Metal kernel is found via `Host.projectFile` (binary-relative
`bin/../../..` then current-directory fallback), and `sdl-host` is found next
to the executable via `IO.appPath`, so the viewer works from any directory.

## `bench`: headless benchmark

```
pathtracer bench [W H] [secs] [spp] [bands] [metal|c|lean]
```

Defaults: `640 360`, `3` s per backend, `256` spp screenshots, `16` Lean bands.
Runs 1 spp/frame at depth 5 (`App.maxDepth`), prints fps and Msamples/s per
backend plus a single-threaded `original (reference)` offline renderer for
scale (boxed `V3`, recursive; its size derives from `W` so it is not folded to
a constant). When `spp > 0` it also writes converged screenshots
(`shot_metal.ppm`, `shot_c.ppm`, `shot_lean.ppm`; Metal only when available).
With no backend word all backends run; with `metal`, `c` or `lean` only that
backend runs. When no Metal device exists, `bench` prints
`note: no Metal device here; skipping the Metal backend` and runs the rest.

Verified here (this sandbox has no Metal device; numbers are noisy on shared
hardware, use them as smoke tests, not rankings):

```bash
.lake/build/bin/pathtracer bench 160 90 1 0
# note: no Metal device here; skipping the Metal backend
# benchmark: 160x90, 1 spp/frame, depth 5, ~1s per backend
# original (reference)    0.65 Msamples/s   (40x22x4, offline)
# C (CPU)                 341.9 fps   4.9 Msamples/s
# pure Lean (CPU)         123.0 fps   1.8 Msamples/s

.lake/build/bin/pathtracer bench 320 180 1 0 c
# C (CPU)   117.1 fps   6.7 Msamples/s (plus original-reference line)

.lake/build/bin/pathtracer bench 320 180 1 0 lean
# pure Lean (CPU)   48.3 fps   2.8 Msamples/s (plus original-reference line)

.lake/build/bin/pathtracer bench 320 180 1 4 lean
# ... writes shot_c.ppm shot_lean.ppm (4 spp)
```

Screenshot files (`shot_*.ppm`, `*.png`) are gitignored.

## `check`: conformance gate

```
pathtracer check [W H SPP] [--no-metal|--cpu-only]
```

Defaults `320 180 256`, tolerance `1.5` levels. Renders two cameras (the
default view plus a `mirror-floor` view aimed at the floor around the mirror
ball, where diffuse → mirror → light transport concentrates) on each backend
and compares **16x16 tile means**, not per-pixel bytes: float32 (C, Metal) and
float64 (Lean) diverge at silhouettes, while a bias shifts a whole tile's mean
(noise averages away there). Prints per-pair `mse` and `max tile-mean diff`
for `metal-c`, `c-lean`, `metal-lean` (or just `c-lean` without Metal) and exits
`0` when every tile mean is within tolerance, `1` on `BACKENDS DISAGREE`.
Exit-code semantics are unchanged by the Metal option.

`--no-metal` (aliases `--cpu-only`, `cpu-only`, `no-metal`, `nometal`, `--cpu`)
compares only C vs Lean so `check` runs in CI or a sandbox. A failed Metal init
also falls back to C-vs-Lean with the same `note: ...` line instead of
crashing, so bare `check` works headless too.

Verified here:

```bash
.lake/build/bin/pathtracer check 160 90 16 --no-metal
# PASS  default       c-lean: mse 0.82, max tile-mean diff 0.25 (tol 1.5)
# PASS  mirror-floor  c-lean: mse 0.84, max tile-mean diff 0.19 (tol 1.5)
# all backends agree   (exit 0)

.lake/build/bin/pathtracer check 160 90 16
# note: no Metal device here; skipping the Metal backend
# PASS ... (same C-vs-Lean lines, exit 0)

.lake/build/bin/pathtracer check 320 180 64 --no-metal
# PASS  default       c-lean: mse 0.44, max tile-mean diff 0.20 (tol 1.5)
# PASS  mirror-floor  c-lean: mse 0.38, max tile-mean diff 0.15 (tol 1.5)
# all backends agree   (exit 0)
```

At the default `256` spp on a Metal Mac all three pairs pass with much smaller
margins (see below).

## `render`: original verified offline renderer

```
pathtracer render [W H SPP] [out.ppm]
```

Defaults `320 240 64`, output `out.ppm`. Runs the boxed-`V3` structural
`PathTracer.render` (the pre-NEE estimator the proofs were written against) and
writes a binary PPM. Verified here:

```bash
.lake/build/bin/pathtracer render 64 48 4 /tmp/test_out.ppm
# wrote /tmp/test_out.ppm (64x48 @ 4 spp) in 16 ms

.lake/build/bin/pathtracer render 160 90 8 /tmp/render_small.ppm
# wrote /tmp/render_small.ppm (160x90 @ 8 spp) in 113 ms
```

## What is PROVED versus only TESTED

Proved (machine-checked by `lake build`; no `sorry`, no `partial`, no `unsafe`
in `PathTracer/`):

- Sample accumulation (`PathTracer/Verified.lean`): the clear spec
  `accumSpec` (`List.range` + `foldl`, allocates) is proven equal to the
  tail-recursive allocation-free `accumLoop` by `accumSpec_eq_accumLoop`, tagged
  `@[csimp]`, so the compiler substitutes the loop everywhere — for any `op`,
  including Float math.
- Scene memory safety (`PathTracer/Scene.lean`): `Scene` carries
  `hsize : data.size = count * stride`; `Scene.get` lookups are justified by
  `idx_lt`, so the fast kernel's scene reads compile to unchecked loads with
  no bounds checks.
- Termination: `Render.trace` recurses structurally on the bounce budget;
  `Fast` loops, `toneMap`, `zeroFill` and friends carry `termination_by` —
  everything is total.
- NEE light-counting contract (`PathTracer/Transport.lean`): `exactly_once`
  proves every vertex's direct light connection is counted by exactly one
  estimator (`countNextHit v + neeAt v = 1`, checked by `decide`); the C/Metal
  mirror bug is kept as the checked counterexample `buggy_drops_light`
  (diffuse → mirror → light counted zero times). `Fast.radiance` calls the
  proven `Transport.countNextHit` at all three sites (camera, diffuse, mirror).

Only tested (empirical, not proven):

- Cross-backend agreement via `pathtracer check` (SPEC H4/H9): tile means
  within `1.5` levels at `256` spp on two cameras. Lean-vs-C MSE `0.12`, worst
  tile `0.08` levels; a reintroduced post-mirror `spec` bug shows `6.7` vs
  `0.08` baseline (~80x separation), so the gate detects dropped transport.
- Loop-restructuring byte identity (SPEC H2): old vs new Lean loop screenshots
  are byte-identical (`cmp shot_lean.ppm`).
- Everything about performance, variance reduction and band counts (H1, H3,
  H5–H8): measured, not proven.

Explicit gaps: `Float` is opaque IEEE-754 (no real-number reasoning); FFI
(`native/native.m`, Metal) is trusted, not verified; estimator unbiasedness /
convergence needs measure theory (no Mathlib by design); `Fast` refines the
contract only by testing plus the shared scene layout.

## Measured numbers (from ROADMAP.md)

HEAD-quoted baseline (M1, `640x360`, 1 spp/frame, with NEE unless noted):

- Metal (GPU): `364` fps / `84` Msamples/s (`590` fps before NEE).
- C (CPU, 8 threads): `~6.2` Msamples/s.
- Pure Lean (CPU): `~2.5` Msamples/s (H3 OPEN: target within 2x of C; was
  `~4x`: `1.5` vs `5.7` in the same window).
- Original verified renderer: `~1.1` Msamples/s, no NEE (noisy run to run,
  `0.2`–`0.8` on the Air; prefer absolute Msamples/s over ratios).

Conformance and variance (SPEC §18):

- H4: all three backends agree on the converged image (`256` spp, 2 cameras,
  tile means, tol `1.5`): worst tile `0.08` levels; `metal-c` MSE `0.00`,
  `c-lean` MSE `0.12`. CONFIRMED on M1 GPU.
- H9: deleting the post-mirror `spec = 1` in C breaks exactly the C pairs with
  worst tile `6.7` vs `0.08` baseline; exit `1`. CONFIRMED (mutation-tested).
- H8: NEE cuts variance `~50x` at fixed spp (`MSE(4spp,64spp-ref)` old `14540`
  → new `292`); new-64spp mean `143.2` vs old-256spp `142.0` (no energy lost);
  first cut was `πx` too bright (mean `219`), caught by the verified-renderer
  cross-check and fixed in all three backends.
- H1: removing per-sample `Nat` div/mod sped Lean `~1.6x` (`0.5` → `0.8`).
  H2 byte-identical. H5: `bench` skips Metal with a note headless. H6: default
  bands `64` → `16` (8/16/32/128 ≈ `3.0`–`3.5`, 64 ≈ `2.4`–`2.7` pre-fix, high
  thermal variance). H7: `foldl ++` → one preallocated `ByteArray` + ordered
  `copySlice` per band, byte-identical. H10: Lean calls the proven counting
  function (static). H3 still open; remaining gap is float64-vs-float32 plus
  GC/refcount traffic.

Spot numbers from this sandbox (no GPU, shared/throttled CPU, same-day):
`bench 160 90 1 0` → C `4.9`, Lean `1.8`, original `0.65` Msamples/s;
`bench 320 180 1 0` → C `6.7`, Lean `2.8`–`3.0`, original `~1.0`. `check` with
`--no-metal` passes (see above); bare `check` auto-skips Metal with the note.
Do not compare these directly with the M1 numbers above.

## Further reading

- [SPEC.md](SPEC.md) — contract, hypotheses H1–H10, proofs, complexity, gaps.
- [NEE_DESIGN.md](NEE_DESIGN.md) — the NEE estimator, the exactly-once rule, RNG lockstep,
  per-backend checklist and acceptance.
- [ROADMAP.md](ROADMAP.md) — where we are, Phase 0–5 plan, what each phase must measure.
