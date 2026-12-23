"""PyTorch-MPS (train.py) vs MLX (mlx_train.py): same model, data, mix, steps and fixed evaluation.

    uv run python bench_frameworks.py                       # tiny preset, 1200 steps each -> bench/RESULTS.md
    uv run python bench_frameworks.py --preset small --iters 600

Run on an otherwise idle Mac: throughput numbers are meaningless while another training job shares the GPU.
Reports tokens/s (after warm-up), wall time, and fixed-eval bits/char (same windows as ablate.py).
External references (their own data and models, so only their own numbers are comparable): see
recipebook/BENCHMARKS.md for autoresearch-mlx and parameter-golf's train_gpt_mlx.py.
"""

from __future__ import annotations

import argparse
import json
import os
import platform
import re
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
MIX = "chat=0.40,code=0.10,history=0.12,godot=0.08,rust=0.08,lean=0.08,docs=0.09,c=0.05"


def run_pytorch(args) -> dict:
    out = os.path.join(HERE, "bench", f"pt-{args.preset}")
    cmd = [sys.executable, "-u", "train.py", "--data", args.data, "--preset", args.preset, "--max-iters", str(args.iters),
           "--warmup", "100", "--eval-every", str(args.iters), "--eval-iters", "5", "--dropout", "0.0", "--mix", MIX,
           "--out", out]
    t0 = time.time()
    log = subprocess.run(cmd, cwd=HERE, capture_output=True, text=True).stdout
    minutes = (time.time() - t0) / 60
    tps = [float(v) * 1000 for v in re.findall(r"([\d.]+)k tok/s", log)][1:]  # drop the first (startup) reading
    sys.path.insert(0, HERE)
    import ablate
    from train import pick_device

    m = ablate.fixed_eval(out, args.data, list(ablate.parse_mix(f"--mix {MIX}")), args.windows, pick_device(None))
    m.pop("params", None)
    mix = ablate.parse_mix(f"--mix {MIX}")
    return {"framework": "pytorch-mps", "tokens_per_s": sum(tps) / max(1, len(tps)), "minutes": minutes,
            "score": ablate.weighted(m, mix)}


def run_mlx(args) -> dict:
    path = os.path.join(HERE, "bench", f"mlx-{args.preset}.json")
    cmd = [sys.executable, "-u", "mlx_train.py", "--data", args.data, "--preset", args.preset, "--max-iters",
           str(args.iters), "--mix", MIX, "--windows", str(args.windows), "--json", path]
    t0 = time.time()
    subprocess.run(cmd, cwd=HERE, capture_output=True, text=True)
    r = json.load(open(path))
    return {"framework": "mlx", "tokens_per_s": r["tokens_per_s"], "minutes": (time.time() - t0) / 60,
            "score": r["score"]}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--data", default="data-v3")
    ap.add_argument("--preset", default="tiny")
    ap.add_argument("--iters", type=int, default=1200)
    ap.add_argument("--windows", type=int, default=120)
    args = ap.parse_args()
    os.makedirs(os.path.join(HERE, "bench"), exist_ok=True)
    rows = []
    for fn in (run_pytorch, run_mlx):
        print(f"running {fn.__name__} ...", flush=True)
        rows.append(fn(args))
        print(rows[-1], flush=True)
    base = rows[0]["tokens_per_s"]
    lines = [f"# Framework benchmark ({platform.node()}, {time.strftime('%Y-%m-%d %H:%M')})", "",
             f"Preset `{args.preset}`, {args.iters} steps, data `{args.data}`, same mix and fixed eval windows.", "",
             "| framework | tokens/s | speedup | wall min | fixed-eval bits/char |", "|---|---:|---:|---:|---:|"]
    for r in rows:
        lines.append(f"| {r['framework']} | {r['tokens_per_s']:,.0f} | {r['tokens_per_s'] / base:.2f}x | "
                     f"{r['minutes']:.1f} | {r['score']:.4f} |")
    text = "\n".join(lines) + "\n"
    with open(os.path.join(HERE, "bench", "RESULTS.md"), "a") as f:
        f.write(text + "\n")
    print(text)


if __name__ == "__main__":
    main()
