import PathTracer.Scene
import PathTracer.Transport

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
def pi : Float := 3.141592653589793
def one : Float := 1.0
def two : Float := 2.0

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

/-- Index of the first primitive with nonzero emission, or `s.count` if none. -/
def findLight (s : Scene) : Nat := go 0
where
  go (k : Nat) : Nat :=
    if h : k < s.count then
      if s.get ⟨k, h⟩ 16 != 0 || s.get ⟨k, h⟩ 17 != 0 || s.get ⟨k, h⟩ 18 != 0 then k
      else go (k + 1)
    else s.count
  termination_by s.count - k

/-- Next-event estimation: sample the disk light `li` explicitly from the offset
origin (`b1`, `b2` feed the light UV), adding `T · emit · cs·cl·pir2/d²` when the
shadow ray is clear. `pir2 = πR²` is the reciprocal of the uniform-point pdf. -/
@[inline] def nee (s : Scene) (li : Fin s.count) (pir2 : Float)
    (ox oy oz nx ny nz tr tg tb lr lg lb : Float) (b1 b2 : UInt32) : Float × Float × Float :=
  let rad := s.get li 2
  let rr := rad * Float.sqrt (toUnit b1)
  let ph := twoPi * toUnit b2
  -- basis around the light normal (same axis-trick construction as the BSDF basis)
  let lnx := s.get li 8
  let lny := s.get li 9
  let lnz := s.get li 10
  let ax := if Float.abs lnx > tenth then 0 else 1
  let ay := if Float.abs lnx > tenth then 1 else 0
  let ux := ay * lnz
  let uy := -ax * lnz
  let uz := ax * lny - ay * lnx
  let ul := one / Float.sqrt (ux * ux + uy * uy + uz * uz)
  let ux := ux * ul
  let uy := uy * ul
  let uz := uz * ul
  let vx := lny * uz - lnz * uy
  let vy := lnz * ux - lnx * uz
  let vz := lnx * uy - lny * ux
  let cp := Float.cos ph * rr
  let sp := Float.sin ph * rr
  let qx := s.get li 4 + cp * ux + sp * vx
  let qy := s.get li 5 + cp * uy + sp * vy
  let qz := s.get li 6 + cp * uz + sp * vz
  let wx := qx - ox
  let wy := qy - oy
  let wz := qz - oz
  let d2 := wx * wx + wy * wy + wz * wz
  let dist := Float.sqrt d2
  let cs := (nx * wx + ny * wy + nz * wz) / dist
  let cl := -(lnx * wx + lny * wy + lnz * wz) / dist
  if cs > 0 && cl > 0 then
    -- shadow ray; occluded iff a hit lands strictly before the light
    let sk := closest s ox oy oz (wx / dist) (wy / dist) (wz / dist)
    let vis :=
      if hh : sk < s.count then
        let st := isect s ⟨sk, hh⟩ ox oy oz (wx / dist) (wy / dist) (wz / dist)
        st == 0 || st >= dist - offset
      else true
    if vis then
      -- Throughput carries albedo, not albedo/π (the cosine-weighted BSDF pdf
      -- absorbs the BRDF's 1/π); with the uniform-point pdf 1/πR² the weight
      -- is cs·cl·R²/d² = cs·cl·pir2/(π·d²).
      let g := cs * cl / d2 * pir2 / pi
      (lr + tr * s.get li 16 * g, lg + tg * s.get li 17 * g, lb + tb * s.get li 18 * g)
    else (lr, lg, lb)
  else (lr, lg, lb)

/-- One path. Throughput `t*`, radiance `l*`. The result is added into `img[i..i+2]`.
`light`/`pir2` drive next-event estimation (`s.count` disables it); `spec` is true
when BSDF light-hits still count (camera ray or post-mirror), so direct light is
never double-counted. -/
def radiance (s : Scene) (img : FloatArray) (i : Nat) (rng : UInt32) (depth : Nat)
    (light : Nat) (pir2 : Float) (spec : Bool)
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
      let lr := lr + (if spec || s.get k 1 == 1 then tr * s.get k 16 else 0)
      let lg := lg + (if spec || s.get k 1 == 1 then tg * s.get k 17 else 0)
      let lb := lb + (if spec || s.get k 1 == 1 then tb * s.get k 18 else 0)
      let tr := tr * s.get k 12
      let tg := tg * s.get k 13
      let tb := tb * s.get k 14
      if tr + tg + tb == 0 then finish img i lr lg lb else
      let ox := px + nx * offset
      let oy := py + ny * offset
      let oz := pz + nz * offset
      if s.get k 1 == 1 then
        let dn := 2 * (dx * nx + dy * ny + dz * nz)
        radiance s img i rng depth light pir2 (Transport.countNextHit .mirror) ox oy oz (dx - dn * nx) (dy - dn * ny) (dz - dn * nz)
          tr tg tb lr lg lb
      else
        -- cosine-weighted hemisphere around n
        let r1 := pcg rng
        let r2 := pcg r1
        let b1 := pcg r2
        let b2 := pcg b1
        -- explicit light sample; lockstep RNG in every backend (see NEE_DESIGN.md)
        let (lr, lg, lb) :=
          if h : light < s.count then
            if s.get k 16 != 0 || s.get k 17 != 0 || s.get k 18 != 0 then (lr, lg, lb)
            else nee s ⟨light, h⟩ pir2 ox oy oz nx ny nz tr tg tb lr lg lb b1 b2
          else (lr, lg, lb)
        let phi := twoPi * toUnit r1
        let u2 := toUnit r2
        let sq := Float.sqrt u2
        let ax := if Float.abs nx > tenth then 0 else 1
        let ay := if Float.abs nx > tenth then 1 else 0
        -- u = normalize(a × n), v = n × u
        let ux := ay * nz
        let uy := -ax * nz
        let uz := ax * ny - ay * nx
        let ul := one / Float.sqrt (ux * ux + uy * uy + uz * uz)
        let ux := ux * ul
        let uy := uy * ul
        let uz := uz * ul
        let vx := ny * uz - nz * uy
        let vy := nz * ux - nx * uz
        let vz := nx * uy - ny * ux
        let a := Float.cos phi * sq
        let b := Float.sin phi * sq
        let c := Float.sqrt (one - u2)
        radiance s img i b2 depth light pir2 (Transport.countNextHit .diffuse) ox oy oz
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
  -- NEE setup, once per band: light index + πR² (reciprocal point-pdf)
  let light := findLight s
  let pir2 := if h : light < s.count then pi * s.get ⟨light, h⟩ 2 * s.get ⟨light, h⟩ 2 else 0
  let wf : Float := w.toFloat
  let hf : Float := h.toFloat
  -- `j` counts samples; `k` the sample within the pixel; `x`/`y` the pixel;
  -- `ywx = y * w + x` (global pixel id for the RNG, matches the C backend);
  -- `i = 3 * p` the band-local float index.
  -- `kf`/`xf`/`yf` mirror `k`/`x`/`y` as `UInt32`/`Float` so no `Nat → Float`
  -- conversion (GMP bignum work) happens per sample; they advance incrementally.
  let rec loop (j k x y : Nat) (ywx : UInt32) (kf : UInt32) (xf yf : Float) (i : Nat)
      (img : FloatArray) : FloatArray :=
    if j < n then
      let rng := pcg (ywx ^^^ pcg (seed32 + kf * 7919))
      let r1 := pcg rng
      let r2 := pcg r1
      let sx := ((xf + toUnit r1) / wf * two - one) * asp * th
      let sy := (one - (yf + toUnit r2) / hf * two) * th
      let dx := fx + sx * rx + sy * ux
      let dy := fy + sx * ry + sy * uy
      let dz := fz + sx * rz + sy * uz
      let il := one / Float.sqrt (dx * dx + dy * dy + dz * dz)
      let img := radiance s img i r2 maxDepth light pir2 (Transport.countNextHit .camera) cpx cpy cpz (dx * il) (dy * il) (dz * il)
        1 1 1 0 0 0
      let k := k + 1
      if k < spp then loop (j + 1) k x y ywx (kf + 1) xf yf i img
      else
        let x := x + 1
        if x < w then loop (j + 1) 0 x y (ywx + 1) 0 (xf + one) yf (i + 3) img
        else loop (j + 1) 0 0 (y + 1) (ywx + 1) 0 0 (yf + one) (i + 3) img
    else img
  termination_by n - j
  loop 0 0 0 y0 ((y0 * w).toUInt32) 0 0 y0.toFloat 0 img

end PathTracer.Fast
