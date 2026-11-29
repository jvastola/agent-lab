# agent-lab

Tiny search-then-answer agent. Graph: `START -> search -> answer -> END`.

## Python

Requires Ollama running locally for live answers.

```bash
uv sync
uv run python main.py "langgraph"          # live (Ollama)
uv run python main.py "langgraph" --offline # no LLM, print search results only
QUERY="godot rigid body" uv run python main.py
uv run pytest
```

Improvements over the original sketch:

- `normalize_query` trims/collapses/lowercases so `Godot   RIGID Body` still hits.
- `make_answer_node(llm_factory=...)` injects the LLM, so tests run offline.
- Graceful fallback when Ollama is down: answers from search results instead of crashing.
- CLI: positional query, `--model`, `--offline`.
- Offline tests in `tests/test_agent.py` cover search, prompt, fallback, and full graph.

## Haskell

Idiomatic port of the same pipeline in `haskell/`, base-only (no Hackage deps).

```bash
cd haskell
cabal build
cabal run agent-lab -- "langgraph"
cabal run agent-lab -- "godot rigid body" --offline
cabal test
# or without cabal (needs GHC):
runhaskell -isrc src/AgentLab.hs  # loads the library
runhaskell -isrc app/Main.hs "langgraph"
runhaskell -isrc test/Spec.hs
```

Layout:

- `haskell/src/AgentLab.hs` — `AgentState`, `normalizeQuery`, `searchNode` (pure), `buildPrompt`, `answerWith` (LLM injected, `SomeException` fallback), `runGraph`.
- `haskell/app/Main.hs` — CLI using `$QUERY`, stub LLM (swap for a real Ollama `POST /api/generate` call).
- `haskell/test/Spec.hs` — offline tests mirroring the pytest suite.

> GHC isn't installed in this environment yet (`ghc`/`cabal` not found). Install via [GHCup](https://www.haskell.org/ghcup/) then run the commands above.

## Lean 4

`lean-pathtracer/` is a minimal verified path tracer. See its README.

```bash
cd lean-pathtracer && lake build && lake exe pathtracer
```
