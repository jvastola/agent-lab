# Next-gen geometry and rendering plan

Written 2026-11-29. Real, shipping techniques (meshlets, Nanite-style virtualized geometry,
GPU-driven culling, visibility buffers, cluster ray tracing, MetalFX), mapped onto this renderer and
this machine (M1, Apple7 GPU family, macOS 26.5, Metal 4). Each phase has a test that decides it.
Hypotheses continue from `RESEARCH.md` (H52+).

## 0. Premise check

These techniques exist to render **huge triangle counts** (millions to billions) at roughly constant
cost. Today's scene is 15 analytic primitives (planes, spheres, disks), which no geometry system
would speed up. So the plan first adds a **triangle-mesh path**, and keeps the analytic path as a
**verification oracle**: a tessellated sphere must render like the analytic one, within a stated
bound.

## 1. What the M1 can do (checked, with caveats)

| Capability | M1 status | Use here |
|---|---|---|
| Mesh shaders (object + mesh stages) | Supported on Apple7 (Apple capability tables). Whether M1 runs them natively or emulated is **unconfirmed**; measure (H53) | Meshlet culling and amplification |
| Indirect command buffers, argument buffers (bindless) | Supported | GPU-driven rendering: the GPU decides what to draw |
| Metal ray tracing (`MTLAccelerationStructure`) | Available; **hardware** ray tracing arrived with M3, so on M1 it runs in software | Compare against our own compute BVH (H55) |
| MetalFX temporal upscaling | Supported (macOS 13+) | Render at ½×½, upscale with motion vectors |
| MetalFX frame interpolation | macOS 26 API, reports of it running on M1; query `supportsDevice` at runtime | 2x presented frames |
| MetalFX denoising (WWDC 2026, combined neural upscaler + denoiser) | M1 support **unconfirmed**; query at runtime | Replaces a hand-written SVGF if available |
| 64-bit atomics (visibility buffer packing depth + ID) | **To verify** on Apple7; fallback is a two-pass depth then ID | Software rasterizer (Phase 8) |

## 2. Phases

### Phase 6: Triangle-mesh foundation
- OBJ loading (the Vulkan reference repo instanced a teapot 169 times; same test idea), indexed
  triangle buffers, a BVH built with SAH in the C host, and traversal in the Metal kernel (Lean
  and C keep the analytic path).
- **Oracle test (H52):** a sphere tessellated to N triangles vs the analytic sphere. Image
  difference must shrink as N grows; record the N where `check`'s tile tolerance is met.
- **Lean:** a checked BVH builder invariant: every node's bounds contain its children's bounds
  (the property traversal relies on to never miss a hit).

### Phase 7: Meshlets and GPU-driven culling
- Split meshes into **meshlets** (≤ 64–128 triangles) with meshoptimizer (MIT, vendored). Each
  meshlet stores a bounding sphere and a **normal cone**.
- **GPU-driven pipeline:** an object shader (or compute + indirect command buffer) culls meshlets
  by frustum, back-facing normal cone, and **two-pass hierarchical-Z occlusion** (draw last
  frame's visible set, build the depth pyramid, test the rest).
- **Visibility buffer:** rasterize only `(meshlet ID, triangle ID)` per pixel, then shade once per
  pixel in a resolve pass. This is also the G-buffer source for ReSTIR reuse, denoising and
  reprojection (RESEARCH.md §8).
- **Lean:** *conservative culling* theorem: if a meshlet's bounding sphere is entirely outside a
  frustum plane, every triangle in it is, so culling never removes visible geometry.

### Phase 8: Virtualized geometry ("Nanite-lite")
- Build a **cluster LOD DAG** with meshoptimizer's `clusterlod` (clusterize → group clusters →
  simplify each group → re-clusterize, repeated). Each cluster stores its own error and its
  parent group's error.
- **Runtime cut:** draw a cluster iff its projected error is ≤ 1 pixel and its parent's is > 1 pixel.
  With errors monotone up the DAG, this picks one consistent level per region, with **no cracks**
  between levels.
- **Software rasterizer** in compute for pixel-sized triangles (hardware quads waste work there);
  large triangles stay on the hardware path.
- Streaming and compression come later (not needed until meshes exceed GPU memory).
- **Lean (strongest formal target in the plan):** the cut theorem: given monotone errors, the
  selection rule yields an **exact cover**. Every surface region is drawn by exactly one cluster:
  no gaps (holes) and no overlaps (z-fighting). It's the same *exactly-once* shape as
  `Transport.exactly_once`, applied to geometry instead of light paths.

### Phase 9: Ray tracing virtualized geometry
- Rays can't use a per-pixel LOD cut. Options: a fixed coarse-cut BVH for secondary rays (Unreal's
  fallback-mesh approach), or cluster-level acceleration structures with per-ray LOD (the direction
  of NVIDIA's 2025 "Mega Geometry"; Metal has no cluster-AS API, so this would be our compute BVH).
- **Bias contract:** primary visibility at full detail (visibility buffer); secondary rays on a
  coarser cut. The resulting shading difference is measured, not assumed (H56).

### Phase 10: Lighting on top (from RESEARCH.md §7–§8)
ReSTIR DI with spatial + temporal reuse (H42) → world-space radiance cache invalidated by the
dependency tracking already built (H41) → reprojection with motion vectors from the visibility buffer
(H46) → MetalFX denoise / upscale / frame interpolation at presentation.

## 3. Hypotheses

| ID | Hypothesis | Smallest test | Prediction |
|---|---|---|---|
| H52 | A tessellated sphere converges to the analytic one | Image diff vs triangle count | Passes `check`'s tile tolerance by ~5k triangles per sphere at 640×360 |
| H53 | M1 runs mesh shaders natively enough to beat compute + indirect command buffer culling | Same meshlet culling both ways, 1M triangles | Unknown, so it's the point of the test; if emulated, the compute path wins |
| H54 | GPU-driven meshlet culling makes frame time ~flat in hidden geometry | Add occluded copies behind a wall: 10 → 1000 teapots | Visible cost constant; culling cost grows only with meshlet count |
| H55 | Our compute BVH vs `MTLAccelerationStructure` on M1 (software ray tracing) | Same mesh, rays/s | Apple's wins on large meshes; ours is competitive on small ones |
| H56 | Coarse-cut secondary rays (Phase 9) add < 1 level of converged bias | Converged full-detail vs coarse-cut secondary | < 1 level away from contact regions |
| H57 | DAG cut keeps frame time ~constant from 1M to 100M source triangles | Instanced high-poly mesh, scripted camera | Roughly constant until memory bound |
| H58 | The Lean cut theorem holds for meshoptimizer's actual DAGs | Export the DAG; checked validator (exact-cover check per region) on real data | Holds when errors are monotone; any violation becomes a minimized counterexample |
| H59 | Visibility buffer + one resolve pass beats per-meshlet shading as geometry gets denser | Frame time vs triangles per pixel | Wins once triangles get near pixel size |
| H60 | MetalFX frame interpolation adds 2x presented fps without breaking `check`-style quality at 60 fps base | Presented fps and interpolation error vs rendered frames | 2x fps, visible error only at disocclusions |

## 4. Order and effort (honest)

1. **Phase 6** (mesh + BVH + oracle): the foundation; everything else depends on it. Moderate.
2. **Phase 7** (meshlets, culling, visibility buffer): large, and unlocks G-buffer-based reuse.
3. **Phase 10 items that only need the visibility buffer** (ReSTIR reuse, reprojection): high
   payoff for image quality.
4. **Phase 8** (Nanite-lite): the largest; meshoptimizer's `clusterlod` does the hard offline
   part, but the runtime cut, software rasterizer and streaming are weeks of work.
5. **Phase 9**: after 8, only if scenes need it.

Skipped on purpose: virtual textures and texture streaming (no textures yet), virtual shadow maps
(shadows are ray-traced, which is exact for area lights), D3D12 work graphs (no direct Metal
equivalent), Gaussian splats (a different representation; revisit only for captured scenes).

## Sources

- Apple Metal capabilities and feature set tables: https://developer.apple.com/metal/capabilities/ · https://developer.apple.com/metal/feature-sets · MTLGPUFamily: https://developer.apple.com/documentation/metal/mtlgpufamily
- Apple developer forum, mesh shader emulation question: https://developer.apple.com/forums/thread/722047
- WWDC22 mesh shaders: https://developer.apple.com/videos/play/wwdc2022/10162/
- Metal 4 / MetalFX frame interpolation: https://developer.apple.com/videos/play/wwdc2025/211/ · https://developer.apple.com/documentation/metalfx/mtlfxframeinterpolatordescriptor · 9to5Mac on Metal 4 device support: https://9to5mac.com/2025/06/18/metal-4-two-new-features-that-will-make-a-difference-for-mac-gaming/
- MetalFX denoising (WWDC 2026): https://developer.apple.com/videos/play/wwdc2026/359/
- Nanite overview and recreations: https://trickybitsblog.github.io/2024/04/20/nanite.html · https://jglrxavpok.github.io/2023/11/12/recreating-nanite-the-plan.html · https://jglrxavpok.github.io/2024/01/19/recreating-nanite-lod-generation.html · Vulcanite (UPenn CIS 565): https://github.com/bdwhst/Vulcanite
- meshoptimizer clusterlod: https://raw.githubusercontent.com/zeux/meshoptimizer/master/demo/clusterlod.h · A. Kapoulkine, "Billions of triangles in minutes": https://zeux.io/2025/09/30/billions-of-triangles-in-minutes/
- Multiresolution mesh rendering (DAG cuts): https://www.cl.cam.ac.uk/~rkm38/pdfs/pettett2024_multiresolution_mesh_rendering.pdf
- INedelcu/VulkanRayTracingShaders (instanced OBJ meshes): https://github.com/INedelcu/VulkanRayTracingShaders
