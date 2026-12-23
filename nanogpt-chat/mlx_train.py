"""MLX port of train.py's baseline model, for a like-for-like speed/quality comparison with PyTorch-MPS.

    uv run python mlx_train.py --data data-v3 --preset tiny --max-iters 1200      # prints tok/s + fixed-eval bpc
    uv run python bench_frameworks.py                                              # both frameworks, same config

Same architecture as model.GPT with default options (RMSNorm with weight, interleaved RoPE, causal SDPA, GELU 4x
MLP, tied embeddings, GPT-2 scaled init), same data streams and mix sampling, AdamW (0.9, 0.95) with decay on 2-D
weights only, warmup + cosine LR, grad-norm clip 1.0. The train step is mx.compile'd. Evaluation uses the same
fixed held-out windows as ablate.py, so the bits/char numbers are directly comparable.
References: awni/picochat, scasella/nanochat-mlx, trevin-creator/autoresearch-mlx, openai/parameter-golf
train_gpt_mlx.py (all in ~/corpora/reference).
"""

from __future__ import annotations

import argparse
import json
import math
import os
import random
import time
from functools import partial

import mlx.core as mx
import mlx.nn as nn
import mlx.optimizers as optim
import numpy as np
from mlx.utils import tree_flatten, tree_map

PRESETS = {"tiny": (4, 4, 256, 128, 32), "small": (6, 6, 384, 256, 32), "medium": (8, 8, 512, 512, 16)}


class Attention(nn.Module):
    def __init__(self, d, h):
        super().__init__()
        self.h = h
        self.qkv = nn.Linear(d, 3 * d, bias=False)
        self.proj = nn.Linear(d, d, bias=False)
        self.rope = nn.RoPE(d // h, traditional=True, base=10000.0)  # interleaved pairs, like model.apply_rope

    def __call__(self, x, mask):
        B, T, C = x.shape
        q, k, v = mx.split(self.qkv(x), 3, axis=-1)
        q, k, v = (t.reshape(B, T, self.h, C // self.h).transpose(0, 2, 1, 3) for t in (q, k, v))
        q, k = self.rope(q), self.rope(k)
        y = mx.fast.scaled_dot_product_attention(q, k, v, scale=(C // self.h) ** -0.5, mask=mask)
        return self.proj(y.transpose(0, 2, 1, 3).reshape(B, T, C))


class Block(nn.Module):
    def __init__(self, d, h):
        super().__init__()
        self.ln1, self.ln2 = nn.RMSNorm(d, eps=1e-6), nn.RMSNorm(d, eps=1e-6)
        self.attn = Attention(d, h)
        self.fc = nn.Linear(d, 4 * d, bias=False)
        self.fc_proj = nn.Linear(4 * d, d, bias=False)

    def __call__(self, x, mask):
        x = x + self.attn(self.ln1(x), mask)
        return x + self.fc_proj(nn.gelu(self.fc(self.ln2(x))))


class GPT(nn.Module):
    def __init__(self, vocab, d, h, n_layer):
        super().__init__()
        self.wte = nn.Embedding(vocab, d)
        self.blocks = [Block(d, h) for _ in range(n_layer)]
        self.ln_f = nn.RMSNorm(d, eps=1e-6)
        # init like model.GPT: N(0, 0.02), residual projections scaled by 1/sqrt(2L)
        for path, p in tree_flatten(self.parameters()):
            if p.ndim == 2:
                std = 0.02 / math.sqrt(2 * n_layer) if path.endswith(("proj.weight", "fc_proj.weight")) else 0.02
                self.update(_set(self.parameters(), path, mx.random.normal(p.shape) * std))

    def __call__(self, idx):
        T = idx.shape[1]
        mask = nn.MultiHeadAttention.create_additive_causal_mask(T).astype(mx.float32)
        x = self.wte(idx)
        for b in self.blocks:
            x = b(x, mask)
        return self.wte.as_linear(self.ln_f(x))  # tied output head


def _set(tree, path, value):
    """Return a copy of a nested params dict/list with `path` ("a.b.0.c") replaced."""
    keys = path.split(".")

    def rec(node, i):
        k = keys[i]
        if isinstance(node, list):
            k = int(k)
            out = list(node)
        else:
            out = dict(node)
        out[k] = value if i == len(keys) - 1 else rec(node[k], i + 1)
        return out

    return rec(tree, 0)


def loss_fn(model, x, y):
    logits = model(x)
    return nn.losses.cross_entropy(logits.reshape(-1, logits.shape[-1]), y.reshape(-1)).mean()


def lr_at(it, args):
    if it < args.warmup:
        return args.lr * (it + 1) / args.warmup
    p = min(1.0, (it - args.warmup) / max(1, args.max_iters - args.warmup))
    return args.min_lr + 0.5 * (args.lr - args.min_lr) * (1 + math.cos(math.pi * p))


def fixed_eval(model, data, streams, T, windows):
    """Same windows and scoring as ablate.fixed_eval (bits/char, second half of each window)."""
    from tokenizers import Tokenizer

    tok = Tokenizer.from_file(os.path.join(data, "tokenizer.json"))
    out = {}
    for g in streams:
        ids = np.fromfile(os.path.join(data, f"val_{g}.bin"), dtype=np.uint16).astype(np.int64)
        cpt = len(tok.decode(ids[:100_000].tolist(), skip_special_tokens=False)) / min(len(ids), 100_000)
        starts = sorted(random.Random(0).sample(range(0, len(ids) - T - 1, T), min(windows, (len(ids) - T - 1) // T)))
        nll = n = 0.0
        for i in range(0, len(starts), 16):
            s = starts[i : i + 16]
            x = mx.array(np.stack([ids[a : a + T] for a in s]))
            y = mx.array(np.stack([ids[a + 1 : a + 1 + T] for a in s]))
            logits = model(x)[:, T // 2 :].astype(mx.float32)
            ce = nn.losses.cross_entropy(logits.reshape(-1, logits.shape[-1]), y[:, T // 2 :].reshape(-1), reduction="sum")
            nll += ce.item()
            n += y[:, T // 2 :].size
        out[g] = nll / n / math.log(2) / cpt
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--data", default="data-v3")
    ap.add_argument("--preset", choices=PRESETS, default="tiny")
    ap.add_argument("--max-iters", type=int, default=1200)
    ap.add_argument("--lr", type=float, default=1e-3)
    ap.add_argument("--min-lr", type=float, default=1e-4)
    ap.add_argument("--warmup", type=int, default=100)
    ap.add_argument("--weight-decay", type=float, default=0.1)
    ap.add_argument("--mix", default="chat=0.40,code=0.10,history=0.12,godot=0.08,rust=0.08,lean=0.08,docs=0.09,c=0.05")
    ap.add_argument("--windows", type=int, default=120)
    ap.add_argument("--seed", type=int, default=1337)
    ap.add_argument("--json", help="write results here")
    args = ap.parse_args()

    L, H, D, T, B = PRESETS[args.preset]
    mx.random.seed(args.seed)
    np.random.seed(args.seed)
    meta = json.load(open(os.path.join(args.data, "meta.json")))
    mix = {k: float(v) for k, v in (kv.split("=") for kv in args.mix.split(","))}
    mix = {k: v / sum(mix.values()) for k, v in mix.items()}
    train = {g: np.memmap(os.path.join(args.data, f"train_{g}.bin"), dtype=np.uint16, mode="r") for g in mix}

    model = GPT(meta["vocab_size"], D, H, L)
    mx.eval(model.parameters())
    n_params = sum(p.size for _, p in tree_flatten(model.parameters()))
    # AdamW with weight decay only on 2-D weights (as model.configure_optimizer / optim.build)
    decay_opt = optim.AdamW(learning_rate=args.lr, betas=[0.9, 0.95], weight_decay=args.weight_decay)
    flat_opt = optim.AdamW(learning_rate=args.lr, betas=[0.9, 0.95], weight_decay=0.0)
    opt = optim.MultiOptimizer([decay_opt, flat_opt], [lambda path, p: p.ndim >= 2])
    state = [model.state, opt.state]

    @partial(mx.compile, inputs=state, outputs=state)
    def step(x, y):
        loss, grads = nn.value_and_grad(model, loss_fn)(model, x, y)
        grads, _ = optim.clip_grad_norm(grads, 1.0)
        opt.update(model, grads)
        return loss

    def batch():
        choice = np.random.choice(list(mix), size=B, p=list(mix.values()))
        xs, ys = [], []
        for g in choice:
            d = train[g]
            i = np.random.randint(0, len(d) - T - 1)
            xs.append(d[i : i + T])
            ys.append(d[i + 1 : i + 1 + T])
        return mx.array(np.stack(xs).astype(np.int32)), mx.array(np.stack(ys).astype(np.int32))

    print(f"mlx {mx.__version__} device={mx.default_device()} params={n_params / 1e6:.2f}M "
          f"preset={args.preset} tokens/iter={B * T:,}", flush=True)
    t0 = time.time()
    t_mark, it_mark = None, 0
    for it in range(args.max_iters):
        lr = lr_at(it, args)
        decay_opt.learning_rate = lr
        flat_opt.learning_rate = lr
        x, y = batch()
        loss = step(x, y)
        mx.eval(state)
        if it == 10:  # exclude compile/warm-up from throughput
            t_mark, it_mark = time.time(), it
        if it % 100 == 0:
            print(f"iter {it:5d}  loss {loss.item():.3f}  lr {lr:.2e}", flush=True)
    train_s = time.time() - t0
    tps = (args.max_iters - it_mark) * B * T / (time.time() - t_mark) if t_mark else float("nan")
    scores = fixed_eval(model, args.data, list(mix), T, args.windows)
    score = sum(scores[g] * w for g, w in mix.items())
    res = {"framework": "mlx", "preset": args.preset, "iters": args.max_iters, "params": n_params,
           "tokens_per_s": tps, "train_minutes": train_s / 60, "score": score, "per_stream": scores}
    print(f"done: {tps / 1e3:.1f}k tok/s, {train_s / 60:.1f} min, fixed-eval {score:.4f} bits/char", flush=True)
    if args.json:
        json.dump(res, open(args.json, "w"), indent=2)


if __name__ == "__main__":
    main()
