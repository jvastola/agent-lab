# lean-pathtracer roadmap

Written 2026-11-29. The plan is in order: each phase lists its tasks, the test
that proves each one is done, and any number we already know. Hypothesis IDs
(H*) refer to `SPEC.md` §18.

## Where we are

| | Status |
|---|---|
| Metal (GPU) | 364 fps / 84 Msamples/s at 640×360, 1 spp/frame, with NEE (590 fps before NEE) |
| C (CPU, 8 threads) | ~6.2 Msamples/s |
| Pure Lean (CPU) | 3.3–3.6 Msamples/s, **within ~1.8x of C (H3 met, 2026-11-29)** |
| Original verified renderer | ~1.1 Msamples/s, no NEE |
| Proved in Lean | `@[csimp]` accumulator rewrite · scene reads in bounds · all kernel loops terminate · NEE counts light exactly once (`Transport.lean`), and `Fast` uses that proven rule |
| Tested | `pathtracer check`: Metal, C and Lean agree to within 0.08 levels per tile; a reintroduced bug shows 6.7 (H4, H9) |
| Viewer | Metal renders inside `sdl-host` (171 fps at 1 spp, was 110); adaptive spp/frame (~60 fps, 2–4 spp) + early-frame firefly clamp; works from any directory |

Original goals: **300 fps with real-time camera controls** has been met by the Metal
benchmark. **500x** has not been met on raw samples/s (~76x), but see 2.1: comparing at
equal image quality probably already exceeds it.

## Phase 0: Stabilize (next session, small)

- [ ] Commit the uncommitted work: Codex's two-process viewer, the flush, path and
      raise fixes, `Transport.lean`, `check`. Unstage the stray `../shot_*.ppm`
      files at the agent-lab root.
- [ ] Add `shot_*.ppm`, `*.png` and `pathtracerstart.txt` to `.gitignore`.
- [ ] Rewrite `README.md`: backends, viewer, `bench`, `check`, what is proved
      and what is only tested.
- [ ] Get the SDK path from `xcrun --show-sdk-path` at build time instead of
      hard-coding it in `lakefile.lean`.
- [ ] Make `lake build && pathtracer check` the gate before every commit. Skip
      Metal when there is no GPU.
- [ ] Working rule: **one agent per working tree.** Two agents editing at once
      caused the profiler confusion and mid-edit builds. Parallel agents get
      their own `git worktree`.

Done when: a clean checkout followed by `lake build && pathtracer check` passes,
and the README matches what the program actually does.

## Phase 1: Real-time viewer that is actually fast

### 1.1 Stop sending Metal frames through the pipe — DONE (H11: 110 → 171 fps)
Today every Metal frame is copied GPU → CPU → Lean `ByteArray` → pipe → `sdl-host`
→ SDL texture (0.9 MB/frame, in strict lockstep). Invert the design:
`sdl-host` owns the Metal device, draws to a `CAMetalLayer`, and Lean sends only
a 64-byte camera/settings message per frame. C and Lean frames keep the pixel pipe.
- H11: viewer fps with the pipe is well below `bench` fps, and after the change
  it reaches at least 0.9 × `bench`. Measure from the window title, before and after.

### 1.2 Pipeline the GPU
Remove `waitUntilCompleted`: keep 2–3 frames in flight with an accumulation
buffer per frame in flight.
- H12: at least 1.3x higher Metal fps in `bench`, and `check` still passes.

### 1.3 Viewer usability
On-screen readout of fps, samples, backend and controls. Higher internal
resolution with Metal (1280×720 should still exceed 300 fps if H11 holds).
Optional: scene presets on keys 4–9.

## Phase 2: The 500x goal, measured honestly

### 2.1 Measure at equal quality, not raw samples/s
Raw samples/s penalizes NEE, which takes fewer samples to look better. Add
`pathtracer quality`: the time for each backend to reach a fixed MSE against a
converged reference.
- H13: Metal + NEE vs the original renderer is above 500x at equal MSE. Rough
  estimate: about 76x raw samples/s × ~50x less variance per sample (H8) × ~0.6
  NEE cost, i.e. far above 500x. **Unmeasured until this harness exists.**

### 2.2 Make each sample cheaper (and fix the depth-cap bias)
- **Russian roulette is now a correctness item (H28)**: the fixed depth-5 cap darkens the image
  (converged mean still rising at depth 7). Russian roulette after 2–3 bounces (unbiased; extend `Transport.lean` with the
  1/p weighting). Expected 1.2–1.5x.
- Specialize the scene in the kernel: 6 axis-aligned planes plus 3 shapes means a
  constant-size, branch-light intersection loop.
- H14: each of these is at least 1.15x on `bench`; otherwise revert it.

## Phase 3: Pure Lean performance (H3)

In expected-impact order. Each one: profile, change, run `bench`, and require
`check` to still pass.
1. `nee` returns `Float × Float × Float`, which allocates on every diffuse bounce.
   Have it pass the three values to the next step instead of returning a tuple
   (or fold it into `radiance`).
2. Remaining `Nat` arithmetic in index math: switch to `USize`.
3. A `Float32` path (`FloatArray` → `Float32` storage), so the CPU does the same
   amount of work as C.
4. Persistent worker tasks instead of a `Task.spawn` per band per frame.

Done when Lean is within 2x of C (~3 Msamples/s at current C speed) with no
`unsafe` and all proofs still checked.

## Phase 4: Verification depth

- **One kernel source.** The biggest structural risk is that C and Metal copy the
  Lean kernel by hand, which is exactly how the mirror bug happened. Write the
  kernel once as a small Lean intermediate representation that generates MSL, C and the Lean
  kernel. The light-counting rule is then shared by construction, not just tested.
  Large effort; it makes `check` a regression test instead of the main safeguard.
- **Typed FFI contracts.** Lean-side wrappers that check buffer sizes
  (scene = count·20, camera = 16, image = W·H·4), proven like `Scene.hsize`, so the
  native code never sees a wrongly sized buffer.
- **Extend the transport model** as features arrive: Russian roulette (weight 1/p),
  MIS (weights sum to 1, a lemma per technique pair), glass (another delta BSDF,
  so `countNextHit .glass = true` by the same argument as for mirrors).
- **Write down the remaining gap:** `Fast` refines the light-transport contract only
  through testing. A real-number semantics plus a float error bound is research
  scale, and is out of scope.

## Phase 5: Rendering features

In order, each gated by `check` plus a new conformance camera:
1. Russian roulette (also in Phase 2).
2. MIS between BSDF sampling and NEE: fixes noisy highlights on near-specular surfaces.
3. Glass (dielectric): needs the transport-model extension above.
4. Scene files plus a BVH. Only worth it beyond ~50 primitives; at 9 primitives a
   linear scan is faster. Done when render time stays roughly flat from 9 to 900
   primitives, and `closest` returns the same index on the Cornell scene.

## Not doing (and why)

- Rust, MLIR or wgpu rewrites: on an M1, direct Metal is already the fast path.
- Per-pixel byte equality across backends: float32 and float64 paths diverge at
  silhouettes. Comparing tile means is the right check (H9).
- `partial` or `unsafe` in the Lean kernel to win speed: that gives up the reason
  the project exists. Phase 3 has to close the gap without them.

## Suggested order

Phase 0 → 1.1 → 2.1 (measure the 500x claim) → 1.2 → Phase 3 item 1 →
Russian roulette → one kernel source → MIS/glass → BVH.

Quick wins added by `RESEARCH.md` (2026-11-29), each small, gated by `check`:
the float32 RNG [0,1) fix (P5/H17), early-exit shadow rays (H21), the branchless
orthonormal basis (H19), and a shared integer-ULP ray offset (H18). Upgrade `check`
to Welch's t-test (H15) before Phase 4. See `RESEARCH.md` §5 for H15–H26.
