import PathTracer.Scene

/-!
# Fast pure-Lean CPU kernel

Written for Lean's compiler:
* The hot path is self tail-recursive functions whose arguments are unboxed
  `Float`s, so each one compiles to a C loop over `double`s. No `V3` structures
  are allocated per operation.
* `closest` returns only an index (a scalar). The caller recomputes `t` instead of
  building an `(t, idx)` pair.
* Scene loads go through `Scene.get`, which is proven in bounds (no checks).
* The image accumulator is a uniquely referenced `FloatArray`, updated in place.
* All recursion is structural or has a `termination_by`, so everything is total.
-/

namespace PathTracer.Fast

def inf : Float := 1e30
def eps : Float := 1e-4
def tiny : Float := 1e-9
def offset : Float := 1e-3
def tenth : Float := 0.1
def twoPi : Float := 6.283185307179586

/-- Ray-primitive distance, or 0 for a miss. -/
@[inline] def isect (s : Scene) (k : Fin s.count) (ox oy oz dx dy dz : Float) : Float :=
  let kind := s.get k 0
  if kind == 0 then
    let ocx := ox - s.get k 4
    let ocy := oy - s.get k 5
    let ocz := oz - s.get k 6
    let r := s.get k 2
    let b := ocx * dx + ocy * dy + ocz * dz
    let disc := b * b - (ocx * ocx + ocy * ocy + ocz * ocz - r * r)
    if disc < 0 then 0 else
    let sq := Float.sqrt disc
    let t := -b - sq
    if t > eps then t else
    let t := -b + sq
    if t > eps then t else 0
  else
    let nx := s.get k 8
    let ny := s.get k 9
    let nz := s.get k 10
    let denom := nx * dx + ny * dy + nz * dz
    if Float.abs denom < tiny then 0 else
    let d := if kind == 1 then s.get k 3
             else nx * s.get k 4 + ny * s.get k 5 + nz * s.get k 6
    let t := (d - (nx * ox + ny * oy + nz * oz)) / denom
    if t ≤ eps then 0 else
    if kind == 1 then t else
    let qx := ox + t * dx - s.get k 4
    let qy := oy + t * dy - s.get k 5
    let qz := oz + t * dz - s.get k 6
    let r := s.get k 2
    if qx * qx + qy * qy + qz * qz < r * r then t else 0

/-- Index of the closest hit, or `s.count` for none. -/
def closest (s : Scene) (ox oy oz dx dy dz : Float) : Nat :=
  go 0 inf s.count
where
  go (k : Nat) (best : Float) (bestK : Nat) : Nat :=
    if h : k < s.count then
      let t := isect s ⟨k, h⟩ ox oy oz dx dy dz
      if t > 0 && t < best then go (k + 1) t k else go (k + 1) best bestK
    else bestK
  termination_by s.count - k

/-- Add a finished path's radiance into the image. -/
@[inline] def finish (img : FloatArray) (i : Nat) (lr lg lb : Float) : FloatArray :=
  -- read everything first so `img` stays uniquely referenced and the sets happen in place
  let r := img[i]!
  let g := img[i+1]!
  let b := img[i+2]!
  img |>.set! i (r + lr) |>.set! (i+1) (g + lg) |>.set! (i+2) (b + lb)

/-- One path. Throughput `t*`, radiance `l*`. The result is added into `img[i..i+2]`. -/
def radiance (s : Scene) (img : FloatArray) (i : Nat) (rng : UInt32) (depth : Nat)
    (ox oy oz dx dy dz tr tg tb lr lg lb : Float) : FloatArray :=
  match depth with
  | 0 => finish img i lr lg lb
  | depth + 1 =>
    let k := closest s ox oy oz dx dy dz
    if h : k < s.count then
      let k : Fin s.count := ⟨k, h⟩
      let t := isect s k ox oy oz dx dy dz
      let px := ox + t * dx
      let py := oy + t * dy
      let pz := oz + t * dz
      -- geometric normal
      let (nx, ny, nz) :=
        if s.get k 0 == 0 then
          let ir := 1 / s.get k 2
          ((px - s.get k 4) * ir, (py - s.get k 5) * ir, (pz - s.get k 6) * ir)
        else (s.get k 8, s.get k 9, s.get k 10)
      let flip := nx * dx + ny * dy + nz * dz > 0
      let nx := if flip then -nx else nx
      let ny := if flip then -ny else ny
      let nz := if flip then -nz else nz
      let lr := lr + tr * s.get k 16
      let lg := lg + tg * s.get k 17
      let lb := lb + tb * s.get k 18
      let tr := tr * s.get k 12
      let tg := tg * s.get k 13
      let tb := tb * s.get k 14
      if tr + tg + tb == 0 then finish img i lr lg lb else
      let ox := px + nx * offset
      let oy := py + ny * offset
      let oz := pz + nz * offset
      if s.get k 1 == 1 then
        let dn := 2 * (dx * nx + dy * ny + dz * nz)
        radiance s img i rng depth ox oy oz (dx - dn * nx) (dy - dn * ny) (dz - dn * nz)
          tr tg tb lr lg lb
      else
        -- cosine-weighted hemisphere around n
        let r1 := pcg rng
        let r2 := pcg r1
        let phi := twoPi * toUnit r1
        let u2 := toUnit r2
        let sq := Float.sqrt u2
        let ax := if Float.abs nx > tenth then 0 else 1
        let ay := if Float.abs nx > tenth then 1 else 0
        -- u = normalize(a × n), v = n × u
        let ux := ay * nz
        let uy := -ax * nz
        let uz := ax * ny - ay * nx
        let ul := 1 / Float.sqrt (ux * ux + uy * uy + uz * uz)
        let ux := ux * ul
        let uy := uy * ul
        let uz := uz * ul
        let vx := ny * uz - nz * uy
        let vy := nz * ux - nx * uz
        let vz := nx * uy - ny * ux
        let a := Float.cos phi * sq
        let b := Float.sin phi * sq
        let c := Float.sqrt (1 - u2)
        radiance s img i r2 depth ox oy oz
          (a * ux + b * vx + c * nx) (a * uy + b * vy + c * ny) (a * uz + b * vz + c * nz)
          tr tg tb lr lg lb
    else finish img i lr lg lb
  termination_by structural depth

def maxDepth : Nat := 5

/-- Trace `spp` samples for every pixel in rows `[y0, y1)`, adding into `img`
(3 floats per pixel, band-local indexing). -/
def renderBand (s : Scene) (cam : FloatArray) (w h y0 y1 seed spp : Nat)
    (img : FloatArray) : FloatArray :=
  let cpx := cam[0]!
  let cpy := cam[1]!
  let cpz := cam[2]!
  let fx := cam[3]!
  let fy := cam[4]!
  let fz := cam[5]!
  let rx := cam[6]!
  let ry := cam[7]!
  let rz := cam[8]!
  let ux := cam[9]!
  let uy := cam[10]!
  let uz := cam[11]!
  let th := cam[12]!
  let asp := cam[13]!
  let n := (y1 - y0) * w * spp
  -- Hoisted once per band: seed conversion and dims as floats. The old loop
  -- recomputed `seed.toUInt32`, `w.toFloat`/`h.toFloat` and `j / spp`, `p % w`,
  -- `p / w`, `j % spp` (Nat div/mod via GMP) on every sample. The counters
  -- below advance incrementally instead, so each sample is pure UInt32/Float
  -- work plus Nat adds/compares on machine-word-sized values.
  let seed32 : UInt32 := seed.toUInt32
  let wf : Float := w.toFloat
  let hf : Float := h.toFloat
  -- `j` counts samples; `k` the sample within the pixel; `x`/`y` the pixel;
  -- `ywx = y * w + x` (global pixel id for the RNG, matches the C backend);
  -- `i = 3 * p` the band-local float index.
  let rec loop (j k x y : Nat) (ywx : UInt32) (i : Nat) (img : FloatArray) : FloatArray :=
    if j < n then
      let rng := pcg (ywx ^^^ pcg (seed32 + k.toUInt32 * 7919))
      let r1 := pcg rng
      let r2 := pcg r1
      let sx := ((x.toFloat + toUnit r1) / wf * 2 - 1) * asp * th
      let sy := (1 - (y.toFloat + toUnit r2) / hf * 2) * th
      let dx := fx + sx * rx + sy * ux
      let dy := fy + sx * ry + sy * uy
      let dz := fz + sx * rz + sy * uz
      let il := 1 / Float.sqrt (dx * dx + dy * dy + dz * dz)
      let img := radiance s img i r2 maxDepth cpx cpy cpz (dx * il) (dy * il) (dz * il)
        1 1 1 0 0 0
      let k := k + 1
      if k < spp then loop (j + 1) k x y ywx i img
      else
        let x := x + 1
        if x < w then loop (j + 1) 0 x y (ywx + 1) (i + 3) img
        else loop (j + 1) 0 0 (y + 1) (ywx + 1) (i + 3) img
    else img
  termination_by n - j
  loop 0 0 0 y0 ((y0 * w).toUInt32) 0 img

end PathTracer.Fast
