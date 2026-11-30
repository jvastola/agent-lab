import PathTracer.Formal.LodCut

open PathTracer.Formal.LodCut

def main : IO Unit := do
  let ex1 := checkExactCover exampleDAG exampleTau exampleChains
  let ex2 := checkExactCover exampleDAG 4 exampleChains
  let bad := checkExactCover mutatedDAG exampleTau exampleChains
  IO.println s!"example={ex1 && ex2} mutated={bad}"
