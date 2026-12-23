# Benchmarks

## 1. Framework: PyTorch-MPS vs MLX (ours, like-for-like)
`bench_frameworks.py` trains the same tiny model (7.34M params, data-v3, v3 mix, 1200 steps) with `train.py`
(PyTorch on MPS) and `mlx_train.py` (MLX port: same architecture, data, optimizer and schedule; compiled train
step), then scores both on the same fixed held-out windows. Results append to `bench/RESULTS.md`.
**Only run it on an idle Mac**: throughput is meaningless while another job uses the GPU.
Question it answers: is it worth moving the trainer (and ablations) to MLX? Prior art says probably
(autoresearch-mlx, picochat, nanochat-mlx all chose MLX; compiling the optimizer gave autoresearch-mlx 1.54×).

## 2. External references (their own data; compare only within each)
- **autoresearch-mlx**: `cd ~/corpora/reference/autoresearch-mlx && uv sync && uv run prepare.py && uv run train.py`:
  its 5-minute baseline `val_bpb` and their published Mac results (`results.tsv`, README table: M4 Max 1.29,
  Mac Mini 1.35 after long loops). Shows where an M1 Air sits on their scale.
- **parameter-golf MLX starter**: `~/corpora/reference/parameter-golf/train_gpt_mlx.py` (see its README "Training Your
  First Model (Mac with Apple Silicon)"): the naive baseline is 1.2244 bits/byte on 8×H100; on a Mac only the
  relative effect of a trick is meaningful.

## 3. Model quality (our checkpoints)
- `bpc_eval.py`: bits/char on val streams, sessions, Lean code; comparable across tokenizers.
- `agent_evals.py`: SWE-bench / Terminal-Bench stand-ins (commit → diff, next tool call; 4-way, chance 25%).
- `diagnose.py`: error spans, sampling vs model errors, logit lens, oracle best-of-K.
- `evals/run_sota.sh`: standard benchmarks for the Qwen3.5 / SmolLM3 models (ARC, HellaSwag, MMLU-Pro, GSM8K,
  IFEval, HumanEval, MBPP) via lm-evaluation-harness in MLX.
