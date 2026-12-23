"""Autoresearch-style ablation loop: hypotheses in experiments.toml -> small training runs -> one report.

    uv run python ablate.py run                    # every experiment not done yet (resumable)
    uv run python ablate.py run --shard 0/2        # half the queue (the other Mac runs --shard 1/2)
    uv run python ablate.py run --only muon,qk_norm
    uv run python ablate.py report                 # ablations/REPORT.md from every ablations/results*.jsonl
    uv run python ablate.py confirm                # re-run apparent winners on seeds 1-2 (paired vs baseline)
    ./remote.sh ablate [--shard 1/2]               # on the remote Mac, detached (ablate.log)

Each experiment = [base] flags + its own flags, trained for the same token budget, then evaluated on FIXED
held-out windows (same for every run, unlike train.py's random eval batches), per stream, in bits/char. Also
measured for every run: bits/char after rounding the weights to int8 and int4 (post-training quantization),
so QAT experiments have a baseline to beat. The baseline runs with several seeds; the spread of those runs is
the noise band each result is judged against.

Inspired by karpathy/autoresearch (fixed budget, one metric, keep/discard) - here the hypotheses are written
down with a prediction *before* the run, and the report scores the prediction.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import random
import shlex
import socket
import subprocess
import sys
import time
import tomllib

import numpy as np
import torch
import torch.nn.functional as F

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "ablations")


def load_plan(path: str) -> tuple[dict, list[dict]]:
    plan = tomllib.load(open(path, "rb"))
    return plan["base"], plan["experiment"]


@torch.no_grad()
def fixed_eval(ckpt_dir: str, data: str, streams: list[str], windows: int, device: str) -> dict:
    """bits/char per stream on fixed windows, at full precision and after int8 / int4 weight rounding."""
    from tokenizers import Tokenizer

    from model import GPT, GPTConfig

    ckpt = torch.load(os.path.join(ckpt_dir, "ckpt.pt"), map_location="cpu")
    tok = Tokenizer.from_file(os.path.join(data, "tokenizer.json"))
    out = {}
    import dataclasses

    known = {f.name for f in dataclasses.fields(GPTConfig)}
    cfg = {k: v for k, v in ckpt["config"].items() if k in known}  # tolerate code pushed mid-run (version skew)
    if set(ckpt["config"]) - known:
        raise SystemExit(f"checkpoint uses options this code doesn't have: {set(ckpt['config']) - known}; "
                         "restart ablate.py so it loads the current model.py")
    for label, bits in (("fp32", 0), ("int8", 8), ("int4", 4)):
        model = GPT(GPTConfig(**cfg))
        model.load_state_dict(ckpt["model"])
        if bits:
            model.quantize_weights_(bits)
        model.to(device).eval()
        # named_parameters() lists a tied embedding/head once; MTP modules are training-only
        out["params"] = sum(p.numel() for n, p in model.named_parameters() if not n.startswith("mtp."))
        T = model.cfg.block_size
        if label == "fp32" and "chat" in streams:
            out.update(agent_bpc(model, tok, data, T, windows, device))
        for g in streams:
            ids = np.fromfile(os.path.join(data, f"val_{g}.bin"), dtype=np.uint16).astype(np.int64)
            cpt = len(tok.decode(ids[:100_000].tolist(), skip_special_tokens=False)) / min(len(ids), 100_000)
            starts = sorted(random.Random(0).sample(range(0, len(ids) - T - 1, T), min(windows, (len(ids) - T - 1) // T)))
            nll = n = 0.0
            for i in range(0, len(starts), 16):
                s = starts[i : i + 16]
                x = torch.from_numpy(np.stack([ids[a : a + T] for a in s])).to(device)
                y = torch.from_numpy(np.stack([ids[a + 1 : a + 1 + T] for a in s])).to(device)
                logits, _ = model(x, y)
                lp = F.cross_entropy(logits[:, T // 2 :].reshape(-1, logits.size(-1)).float(),
                                     y[:, T // 2 :].reshape(-1), reduction="sum")
                nll += lp.item()
                n += y[:, T // 2 :].numel()
            out[f"{label}_{g}"] = nll / n / math.log(2) / cpt
    return out


@torch.no_grad()
def agent_bpc(model, tok, data: str, T: int, windows: int, device: str) -> dict:
    """bits/char on chat tokens that are user / assistant / tool-call text only (tool output excluded): what an agent
    actually has to *write*. Same fixed windows as the stream metric."""
    import prepare as P

    ids = np.fromfile(os.path.join(data, "val_chat.bin"), dtype=np.uint16).astype(np.int64)
    roles = P.role_ids(ids, tok)
    keep = np.isin(roles, (1, 2, 3))
    lens = np.array([len(tok.decode([i], skip_special_tokens=False)) for i in range(tok.get_vocab_size())])
    starts = sorted(random.Random(0).sample(range(0, len(ids) - T - 1, T), min(windows, (len(ids) - T - 1) // T)))
    nll = chars = 0.0
    for i in range(0, len(starts), 16):
        s = starts[i : i + 16]
        x = torch.from_numpy(np.stack([ids[a : a + T] for a in s])).to(device)
        y = np.stack([ids[a + 1 : a + 1 + T] for a in s])
        m = np.stack([keep[a + 1 : a + 1 + T] for a in s])[:, T // 2 :]
        logits, _ = model(x, torch.from_numpy(y).to(device))
        lp = F.cross_entropy(logits[:, T // 2 :].reshape(-1, logits.size(-1)).float(),
                             torch.from_numpy(y[:, T // 2 :].reshape(-1)).to(device), reduction="none").cpu().numpy()
        nll += float((lp * m.reshape(-1)).sum())
        chars += float(lens[y[:, T // 2 :]][m].sum())
    return {"fp32_chat_agent": nll / math.log(2) / max(1.0, chars)}


def weighted(metrics: dict, weights: dict, prefix: str = "fp32") -> float:
    tot = sum(weights.values())
    return sum(metrics[f"{prefix}_{g}"] * w for g, w in weights.items()) / tot


def parse_weights(spec: str) -> dict:
    """"chat=0.4,code=0.1" -> {"chat": 0.4, "code": 0.1}"""
    return {k: float(v) for k, v in (kv.split("=") for kv in spec.split(",") if kv)}


def apply_target(base: dict, recs: list[dict]) -> str | None:
    """With `target = "chat=0.4,..."` in [base], score every run on that one fixed weighting instead of its own
    --mix. Mixture searches need this: scoring each run by its own mix would let a run win by moving weight
    onto easy streams. Runs missing a target stream keep their own score (and are flagged)."""
    if not base.get("target"):
        return None
    t = parse_weights(base["target"])
    for r in recs:
        if all(f"fp32_{g}" in r["metrics"] for g in t):
            r["score"] = weighted(r["metrics"], t)
            r["score_int4"] = weighted(r["metrics"], t, "int4") if all(f"int4_{g}" in r["metrics"] for g in t) else r["score_int4"]
        else:
            r["name"] += " (own mix: missing target streams)"
    return base["target"]


def parse_mix(flags: str) -> dict:
    a = shlex.split(flags)
    spec = a[a.index("--mix") + 1] if "--mix" in a else "chat=0.7,code=0.3"
    return {k: float(v) for k, v in (kv.split("=") for kv in spec.split(","))}


def run(args):
    base, exps = load_plan(args.plan)
    os.makedirs(OUT, exist_ok=True)
    results_path = os.path.join(OUT, f"results-{socket.gethostname().split('.')[0]}.jsonl")
    done = set()
    for f in os.listdir(OUT):
        if f.startswith("results") and f.endswith(".jsonl"):
            for line in open(os.path.join(OUT, f)):
                r = json.loads(line)
                done.add((r["name"], r["seed"]))
    jobs = []
    extra = getattr(args, "extra_seeds", {})
    for e in exps:
        for seed in range(max(e.get("seeds", 1), extra.get(e["name"], 0))):
            jobs.append((e, seed))
    if args.only:
        keep = set(args.only.split(","))
        jobs = [j for j in jobs if j[0]["name"] in keep]
    if args.shard:
        i, n = map(int, args.shard.split("/"))
        jobs = [j for k, j in enumerate(jobs) if k % n == i]
    jobs = [j for j in jobs if (j[0]["name"], j[1]) not in done]
    print(f"{len(jobs)} runs to do -> {results_path}", flush=True)
    from train import pick_device

    device = pick_device(None)
    for e, seed in jobs:
        flags = f"{base['flags']} {e.get('flags', '')}"
        ckpt_dir = os.path.join(OUT, "runs", f"{e['name']}-s{seed}")
        cmd = [sys.executable, "-u", os.path.join(HERE, "train.py"), *shlex.split(flags), "--out", ckpt_dir,
               "--seed", str(1337 + seed)]
        print(f"\n== {e['name']} seed {seed}: {flags.strip()}  ({time.strftime('%H:%M')})", flush=True)
        t0 = time.time()
        os.makedirs(os.path.join(OUT, "runs"), exist_ok=True)
        log = open(os.path.join(OUT, "runs", f"{e['name']}-s{seed}.log"), "w")
        rc =subprocess.run(cmd, stdout=log, stderr=subprocess.STDOUT, cwd=HERE).returncode
        log.close()
        minutes = (time.time() - t0) / 60
        if rc != 0 or not os.path.exists(os.path.join(ckpt_dir, "ckpt.pt")):
            print(f"   !! failed (exit {rc}), see {log.name}", flush=True)
            continue
        a = shlex.split(flags)
        data = a[a.index("--data") + 1] if "--data" in a else "data"
        mix = parse_mix(flags)
        try:
            m = fixed_eval(ckpt_dir, data, list(mix), args.windows, device)
        except (SystemExit, Exception) as err:  # one bad evaluation must not kill the rest of the queue
            print(f"   !! evaluation failed: {err}", flush=True)
            continue
        params = m.pop("params")
        rec = {"name": e["name"], "seed": seed, "flags": e.get("flags", ""), "base": base["flags"],
               "hypothesis": e.get("hypothesis", ""), "prediction": e.get("prediction", ""),
               "metrics": m, "score": weighted(m, mix), "score_int4": weighted(m, mix, "int4"),
               "score_agent": m.get("fp32_chat_agent"),
               "score_int8": weighted(m, mix, "int8"), "params": params, "minutes": round(minutes, 1),
               "host": socket.gethostname(), "time": time.time()}
        with open(results_path, "a") as f:
            f.write(json.dumps(rec) + "\n")
        print(f"   score {rec['score']:.4f} bits/char (int8 {rec['score_int8']:.4f}, int4 {rec['score_int4']:.4f})"
              f"  {minutes:.1f} min", flush=True)
        if not args.keep_checkpoints:
            os.remove(os.path.join(ckpt_dir, "ckpt.pt"))
    report(args)


def report(args):
    base, exps = load_plan(args.plan)
    recs = []
    for f in sorted(os.listdir(OUT)) if os.path.isdir(OUT) else []:
        if f.startswith("results") and f.endswith(".jsonl"):
            recs += [json.loads(l) for l in open(os.path.join(OUT, f))]
    if not recs:
        print("no results yet")
        return
    target = apply_target(base, recs)
    by: dict[str, list] = {}
    for r in recs:
        by.setdefault(r["name"], []).append(r)
    order = {e["name"]: i for i, e in enumerate(exps)}
    baseline = by.get("baseline", [])
    b_scores = [r["score"] for r in baseline]
    b = sum(b_scores) / len(b_scores) if b_scores else None
    noise = (max(b_scores) - min(b_scores)) / 2 if len(b_scores) > 1 else None
    b4 = sum(r["score_int4"] for r in baseline) / len(baseline) if baseline else None
    lines = ["# Ablation report", "",
             f"Base: `{base['flags']}`. Score = " + (f"bits/char weighted by the fixed target `{target}`" if target
             else "mix-weighted bits/char") + " on fixed held-out windows (lower is better).",
             f"Baseline {b:.4f} over {len(b_scores)} seeds" + (f", noise band ±{noise:.4f}" if noise else "") +
             (f"; baseline after int4 rounding {b4:.4f}." if b4 else "."), "",
             "| experiment | runs | score | Δ vs baseline | verdict | agent-only | int4 | Δ int4 | params | min | prediction |",
             "|---|---:|---:|---:|---|---:|---:|---:|---:|---:|---|"]
    for name in sorted(by, key=lambda n: order.get(n, 999)):
        rs = by[name]
        s = sum(r["score"] for r in rs) / len(rs)
        s4 = sum(r["score_int4"] for r in rs) / len(rs)
        d = s - b if b is not None else float("nan")
        d4 = s4 - b4 if b4 is not None else float("nan")
        band = max(noise or 0.0, 0.002)
        verdict = "—" if name == "baseline" else ("**better**" if d < -band else ("worse" if d > band else "within noise"))
        ag = [r["score_agent"] for r in rs if r.get("score_agent") is not None]
        ag_s = f"{sum(ag) / len(ag):.4f}" if ag else "—"
        lines.append(f"| {name} | {len(rs)} | {s:.4f} | {d:+.4f} | {verdict} | {ag_s} | {s4:.4f} | {d4:+.4f} | "
                     f"{rs[0]['params'] / 1e6:.2f}M | {sum(r['minutes'] for r in rs) / len(rs):.1f} | "
                     f"{rs[0].get('prediction', '')} |")
    # paired comparison: same seed, experiment minus baseline (removes most of the seed-to-seed noise)
    base_by_seed = {r["seed"]: r["score"] for r in baseline}
    ref_of = {e["name"]: e.get("compare", "baseline") for e in exps}
    lines += ["", "## Paired vs reference (same seed; reference = baseline unless the experiment sets `compare`)", "",
              "Δ per seed = experiment − baseline with the same seed. t = mean / (sd/√n); with 3 seeds, |t| > 2.9 is "
              "p < 0.05 one-sided. A result is *confirmed* only with ≥ 3 paired seeds.", "",
              "| experiment | vs | paired seeds | mean Δ | sd | t | status |", "|---|---|---:|---:|---:|---:|---|"]
    for name in sorted(by, key=lambda n: order.get(n, 999)):
        ref = ref_of.get(name, "baseline")
        if name == ref or name == "baseline":
            continue
        ref_by_seed = {r["seed"]: r["score"] for r in by.get(ref, [])}
        ds = [r["score"] - ref_by_seed[r["seed"]] for r in by[name] if r["seed"] in ref_by_seed]
        if not ds:
            continue
        n = len(ds)
        mean = sum(ds) / n
        sd = (sum((d - mean) ** 2 for d in ds) / (n - 1)) ** 0.5 if n > 1 else float("nan")
        t = mean / (sd / n ** 0.5) if n > 1 and sd > 0 else float("nan")
        if n >= 3 and t < -2.9:
            status = "**confirmed better**"
        elif n >= 3 and t > 2.9:
            status = "confirmed worse"
        elif n >= 2 and not math.isnan(t):
            status = "likely better" if t < -2 else ("likely worse" if t > 2 else "unclear")
        else:
            status = "1 seed: run `ablate.py confirm`" if mean < 0 else "1 seed"
        lines.append(f"| {name} | {ref} | {n} | {mean:+.4f} | {sd:.4f} | {t:+.1f} | {status} |")
    lines += ["", "Per-stream bits/char (mean over runs):", ""]
    streams = sorted({k[5:] for r in recs for k in r["metrics"] if k.startswith("fp32_")})
    lines += ["| experiment | " + " | ".join(streams) + " |", "|---|" + "---:|" * len(streams)]
    for name in sorted(by, key=lambda n: order.get(n, 999)):
        rs = by[name]
        def cell(g):  # older results lack newer metrics (e.g. chat_agent)
            vals = [r["metrics"][f"fp32_{g}"] for r in rs if f"fp32_{g}" in r["metrics"]]
            return f"{sum(vals) / len(vals):.3f}" if vals else "—"

        lines.append(f"| {name} | " + " | ".join(cell(g) for g in streams) + " |")
    text = "\n".join(lines) + "\n"
    open(os.path.join(OUT, "REPORT.md"), "w").write(text)
    print(text)


def confirm(args):
    """Re-run every experiment that beat the baseline on its first seed with seeds 1 and 2 (paired by seed)."""
    base, exps = load_plan(args.plan)
    recs = []
    for f in os.listdir(OUT) if os.path.isdir(OUT) else []:
        if f.startswith("results") and f.endswith(".jsonl"):
            recs += [json.loads(l) for l in open(os.path.join(OUT, f))]
    apply_target(base, recs)
    ref_of = {e["name"]: e.get("compare", "baseline") for e in exps}
    by_seed: dict[str, dict[int, float]] = {}
    for r in recs:
        by_seed.setdefault(r["name"], {})[r["seed"]] = r["score"]
    base = by_seed.get("baseline", {})
    noise = 0.002
    if len(base) > 1:
        noise = max(noise, (max(base.values()) - min(base.values())) / 2)
    winners = sorted({r["name"] for r in recs
                      if r["name"] != ref_of.get(r["name"], "baseline") and r["name"] != "baseline"
                      and r["seed"] in by_seed.get(ref_of.get(r["name"], "baseline"), {})
                      and r["score"] - by_seed[ref_of.get(r["name"], "baseline")][r["seed"]] < -args.margin * noise})
    print(f"apparent winners (beat baseline by > {args.margin}x noise {noise:.4f}): {winners or 'none'}")
    if not winners:
        return
    args.extra_seeds = {w: args.seeds for w in winners}
    args.only = ",".join(winners)
    run(args)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cmd", choices=("run", "report", "confirm"))
    ap.add_argument("--plan", default=os.path.join(HERE, "experiments.toml"))
    ap.add_argument("--results-dir", help="results, run logs and REPORT.md (default ablations/; e.g. ablations-mix)")
    ap.add_argument("--only")
    ap.add_argument("--shard", help="i/n: run every n-th job starting at i (split the queue across machines)")
    ap.add_argument("--windows", type=int, default=120, help="fixed eval windows per stream")
    ap.add_argument("--keep-checkpoints", action="store_true")
    ap.add_argument("--seeds", type=int, default=3, help="confirm: total seeds per winner")
    ap.add_argument("--margin", type=float, default=0.5, help="confirm: re-run if Δ < -margin x noise band")
    args = ap.parse_args()
    global OUT
    OUT = os.path.abspath(args.results_dir) if args.results_dir else OUT
    {"run": run, "report": report, "confirm": confirm}[args.cmd](args)


if __name__ == "__main__":
    main()
