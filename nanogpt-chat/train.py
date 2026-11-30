"""Train the tiny GPT on data/ (from prepare.py). Runs on Apple Silicon via MPS.

    uv run python train.py                      # default "small" preset
    uv run python train.py --preset tiny        # ~5 min smoke run
    uv run python train.py --resume             # continue from out/ckpt.pt
"""

from __future__ import annotations

import argparse
import csv
import json
import math
import os
import time
from dataclasses import asdict

import numpy as np
import torch

from model import GPT, GPTConfig

PRESETS = {
    # name: (n_layer, n_head, n_embd, block_size, batch_size, max_iters)
    "tiny": (4, 4, 256, 128, 32, 1500),
    "small": (6, 6, 384, 256, 32, 3000),
    "medium": (8, 8, 512, 512, 16, 6000),
}


def pick_device(requested: str | None) -> str:
    if requested:
        return requested
    if torch.backends.mps.is_available():
        return "mps"
    return "cuda" if torch.cuda.is_available() else "cpu"


class Batches:
    def __init__(self, data_dir: str, block_size: int, batch_size: int, device: str):
        self.data = {s: np.memmap(os.path.join(data_dir, f"{s}.bin"), dtype=np.uint16, mode="r") for s in ("train", "val")}
        self.block_size, self.batch_size, self.device = block_size, batch_size, device

    def get(self, split: str):
        d = self.data[split]
        ix = np.random.randint(0, len(d) - self.block_size - 1, self.batch_size)
        x = torch.from_numpy(np.stack([d[i : i + self.block_size] for i in ix]).astype(np.int64))
        y = torch.from_numpy(np.stack([d[i + 1 : i + 1 + self.block_size] for i in ix]).astype(np.int64))
        return x.to(self.device), y.to(self.device)


@torch.no_grad()
def estimate_loss(model, batches, iters: int):
    model.eval()
    out = {}
    for split in ("train", "val"):
        out[split] = sum(model(*batches.get(split))[1].item() for _ in range(iters)) / iters
    model.train()
    return out


def lr_at(it: int, args) -> float:
    if it < args.warmup:
        return args.lr * (it + 1) / args.warmup
    progress = min(1.0, (it - args.warmup) / max(1, args.max_iters - args.warmup))
    return args.min_lr + 0.5 * (args.lr - args.min_lr) * (1 + math.cos(math.pi * progress))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--preset", choices=PRESETS, default="small")
    ap.add_argument("--data", default="data")
    ap.add_argument("--out", default="out")
    ap.add_argument("--device", default=None)
    ap.add_argument("--n-layer", type=int)
    ap.add_argument("--n-head", type=int)
    ap.add_argument("--n-embd", type=int)
    ap.add_argument("--block-size", type=int)
    ap.add_argument("--batch-size", type=int)
    ap.add_argument("--max-iters", type=int)
    ap.add_argument("--grad-accum", type=int, default=1)
    ap.add_argument("--dropout", type=float, default=0.1)
    ap.add_argument("--lr", type=float, default=1e-3)
    ap.add_argument("--min-lr", type=float, default=1e-4)
    ap.add_argument("--warmup", type=int, default=200)
    ap.add_argument("--weight-decay", type=float, default=0.1)
    ap.add_argument("--eval-every", type=int, default=250)
    ap.add_argument("--eval-iters", type=int, default=20)
    ap.add_argument("--resume", action="store_true")
    ap.add_argument("--seed", type=int, default=1337)
    args = ap.parse_args()

    L, H, E, T, B, iters = PRESETS[args.preset]
    args.n_layer = args.n_layer or L
    args.n_head = args.n_head or H
    args.n_embd = args.n_embd or E
    args.block_size = args.block_size or T
    args.batch_size = args.batch_size or B
    args.max_iters = args.max_iters or iters

    torch.manual_seed(args.seed)
    np.random.seed(args.seed)
    device = pick_device(args.device)
    os.makedirs(args.out, exist_ok=True)
    meta = json.load(open(os.path.join(args.data, "meta.json")))
    ckpt_path = os.path.join(args.out, "ckpt.pt")

    start_iter, best_val = 0, float("inf")
    if args.resume and os.path.exists(ckpt_path):
        ckpt = torch.load(ckpt_path, map_location="cpu")
        cfg = GPTConfig(**ckpt["config"])
        model = GPT(cfg)
        model.load_state_dict(ckpt["model"])
        start_iter, best_val = ckpt["iter"], ckpt["best_val"]
    else:
        cfg = GPTConfig(
            vocab_size=meta["vocab_size"], block_size=args.block_size, n_layer=args.n_layer,
            n_head=args.n_head, n_embd=args.n_embd, dropout=args.dropout,
        )
        model = GPT(cfg)
    model.to(device)
    opt = model.configure_optimizer(args.lr, args.weight_decay)
    if args.resume and os.path.exists(ckpt_path):
        opt.load_state_dict(ckpt["optim"])

    batches = Batches(args.data, cfg.block_size, args.batch_size, device)
    tokens_per_iter = args.batch_size * cfg.block_size * args.grad_accum
    print(f"device={device} params={model.num_params() / 1e6:.2f}M config={asdict(cfg)}")
    print(f"train tokens={meta['train_tokens']:,}  tokens/iter={tokens_per_iter:,}  "
          f"epochs≈{args.max_iters * tokens_per_iter / meta['train_tokens']:.2f}")

    log = open(os.path.join(args.out, "log.csv"), "a", newline="")
    writer = csv.writer(log)
    if log.tell() == 0:
        writer.writerow(["iter", "train_loss", "val_loss", "lr", "elapsed_s"])

    def save(it):
        torch.save({"model": model.state_dict(), "optim": opt.state_dict(), "config": asdict(cfg),
                    "iter": it, "best_val": best_val, "args": vars(args)}, ckpt_path)

    t0 = t_last = time.time()
    x, y = batches.get("train")
    for it in range(start_iter, args.max_iters + 1):
        for g in opt.param_groups:
            g["lr"] = lr_at(it, args)

        if it % args.eval_every == 0 or it == args.max_iters:
            losses = estimate_loss(model, batches, args.eval_iters)
            print(f"[eval] iter {it}: train {losses['train']:.3f}  val {losses['val']:.3f}  "
                  f"(ppl {math.exp(losses['val']):.1f})")
            writer.writerow([it, f"{losses['train']:.4f}", f"{losses['val']:.4f}", lr_at(it, args), int(time.time() - t0)])
            log.flush()
            if losses["val"] < best_val:
                best_val = losses["val"]
                if it > 0:
                    save(it)
                    print(f"  saved {ckpt_path}")
        if it == args.max_iters:
            break

        for _ in range(args.grad_accum):
            _, loss = model(x, y)
            x, y = batches.get("train")  # prefetch next batch while GPU works
            (loss / args.grad_accum).backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
        opt.step()
        opt.zero_grad(set_to_none=True)

        if it % 50 == 0:
            loss_val = loss.item()  # forces an MPS sync, so only do it occasionally
            dt = time.time() - t_last
            t_last = time.time()
            tps = tokens_per_iter * (50 if it else 1) / max(dt, 1e-9)
            print(f"iter {it:5d}  loss {loss_val:.3f}  lr {lr_at(it, args):.2e}  {tps / 1e3:.1f}k tok/s")

    print(f"done in {(time.time() - t0) / 60:.1f} min, best val loss {best_val:.3f}")


if __name__ == "__main__":
    main()
