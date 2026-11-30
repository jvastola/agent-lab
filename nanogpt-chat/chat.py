"""Talk to the model you trained.

    uv run python chat.py                          # interactive chat (it plays the assistant)
    uv run python chat.py --role user              # it plays *you*: you type the assistant side
    uv run python chat.py --prompt "how do I..."   # single reply
    uv run python chat.py --raw                    # free-running text, no chat format
"""

from __future__ import annotations

import argparse
import os
import sys

import torch
from tokenizers import Tokenizer

from model import GPT, GPTConfig
from prepare import ASSISTANT, END, EOT, USER
from train import pick_device


def load(out_dir: str, data_dir: str, device: str):
    ckpt = torch.load(os.path.join(out_dir, "ckpt.pt"), map_location="cpu")
    model = GPT(GPTConfig(**ckpt["config"]))
    model.load_state_dict(ckpt["model"])
    model.to(device).eval()
    tok = Tokenizer.from_file(os.path.join(data_dir, "tokenizer.json"))
    return model, tok, ckpt


def stream(model, tok, ids: list[int], args, device) -> str:
    stop = {tok.token_to_id(END), tok.token_to_id(EOT)}
    x = torch.tensor([ids], device=device)
    out: list[int] = []
    printed = ""
    for t in model.generate(x, args.max_tokens, args.temperature, args.top_k, stop_ids=stop):
        if t in stop:
            break
        out.append(t)
        text = tok.decode(out)
        if not text.endswith("�"):  # wait for complete UTF-8 sequences
            sys.stdout.write(text[len(printed):])
            sys.stdout.flush()
            printed = text
    print()
    return tok.decode(out)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="out")
    ap.add_argument("--data", default="data")
    ap.add_argument("--device", default=None)
    ap.add_argument("--prompt")
    ap.add_argument("--role", choices=["assistant", "user"], default="assistant", help="which side the model plays")
    ap.add_argument("--raw", action="store_true")
    ap.add_argument("--temperature", type=float, default=0.8)
    ap.add_argument("--top-k", type=int, default=50)
    ap.add_argument("--max-tokens", type=int, default=300)
    ap.add_argument("--seed", type=int, default=None)
    args = ap.parse_args()

    if args.seed is not None:
        torch.manual_seed(args.seed)
    device = pick_device(args.device)
    model, tok, ckpt = load(args.out, args.data, device)
    print(f"loaded {model.num_params() / 1e6:.1f}M params, iter {ckpt['iter']}, val loss {ckpt['best_val']:.3f}",
          file=sys.stderr)

    if args.raw:
        ids = tok.encode(args.prompt or "").ids or [tok.token_to_id(EOT)]
        sys.stdout.write(args.prompt or "")
        stream(model, tok, ids, args, device)
        return

    me, bot = (USER, ASSISTANT) if args.role == "assistant" else (ASSISTANT, USER)
    history = ""
    while True:
        if args.prompt is not None:
            msg = args.prompt
        else:
            try:
                msg = input("\nyou> ")
            except (EOFError, KeyboardInterrupt):
                print()
                return
            if msg.strip() in ("/reset", "/clear"):
                history = ""
                print("(history cleared)")
                continue
        history += f"{me}\n{msg}{END}\n{bot}\n"
        ids = tok.encode(history).ids[-(model.cfg.block_size - 1):]  # keep the most recent context
        print("bot> ", end="", flush=True)
        reply = stream(model, tok, ids, args, device)
        history += f"{reply}{END}\n"
        if args.prompt is not None:
            return


if __name__ == "__main__":
    main()
