# nanogpt-chat

A tiny GPT trained **from scratch** on your own LLM conversation history, sized for an M1 (MPS backend).
It's a learning demo in the spirit of nanoGPT, not a useful assistant. A ~11M-param model trained on a few
million tokens picks up your phrasing, your projects' vocabulary (Godot, physics rigs, path tracers...) and the
rhythm of agent replies ("I'm going to inspect the..."), but it won't reason.

Your data stays local. `data/`, `out/` and `*.log` are gitignored, and secrets/emails are redacted during prep.

## Quickstart

```bash
cd nanogpt-chat
uv sync

# 1. build the dataset (Claude Code incl. subagents + Codex sessions by default)
uv run python prepare.py
#    or pick sources explicitly / add exports:
uv run python prepare.py --claude-code --codex \
    --chatgpt ~/Downloads/chatgpt-export/conversations.json \
    --claude-ai ~/Downloads/claude-export/conversations.json \
    --text ~/notes
less data/corpus_sample.txt          # eyeball exactly what the model will see

# 2. train
uv run python train.py --preset tiny     # ~5 min smoke test
uv run python train.py --preset small    # ~11M params, ~1h on M1
uv run python train.py --resume --max-iters 6000   # keep going

# 3. talk to it
uv run python chat.py                    # model plays the assistant
uv run python chat.py --role user        # model plays *you*
uv run python chat.py --raw --prompt "The VR hand"   # free-running text
uv run pytest
```

## Pipeline

| file | what it does |
|---|---|
| `prepare.py` | Loads conversations and keeps only human-visible text: no tool calls/results, thinking, system reminders, `<environment_context>` or AGENTS.md injections. Redacts keys/JWTs/emails, truncates huge pastes (`--max-chars`) and dedups resumed sessions. Formats each conversation as `<\|user\|>\n…<\|end\|>\n<\|assistant\|>\n…<\|end\|>…<\|endoftext\|>`, trains an 8192-token byte-level BPE on it and writes `uint16` `train.bin`/`val.bin`. |
| `model.py` | Decoder-only transformer: RMSNorm, RoPE, `scaled_dot_product_attention` (causal), GELU MLP, tied embeddings, GPT-2 residual init. |
| `train.py` | AdamW, warmup + cosine LR, grad clipping, optional grad accumulation, random-window batches from a memmap. Periodic train/val eval; saves `out/ckpt.pt` whenever val loss improves and logs to `out/log.csv`. |
| `chat.py` | Streams samples with temperature/top-k and stops at `<\|end\|>`. Keeps a rolling chat history inside the context window (`/reset` clears it). |

## Presets (M1, 16 GB, fp32)

| preset | layers × heads × dim | context | params | iters | wall time |
|---|---|---|---|---|---|
| tiny | 4×4×256 | 128 | 5.3M | 1500 | ~10 min |
| small | 6×6×384 | 256 | 13.8M | 3000 | ~1h+ |
| medium | 8×8×512 | 512 | ~30M | 6000 | several hours |

Any field can be overridden, e.g. `--n-layer 8 --block-size 512 --batch-size 16`.

Notes from benchmarking on the M1:
- fp16/bf16 autocast gave no speedup on MPS (bf16 was slower), so training runs in fp32.
- Watch the train/val gap in the eval lines. With little data it opens fast, so stop early, raise `--dropout`
  or add more sources. Your ChatGPT/Claude.ai exports are the cheapest way to add more data.
- Claude Code deletes transcripts after `cleanupPeriodDays` (default 30). Raise it in `~/.claude/settings.json`
  if you want to keep accumulating training data.
- The loss covers both sides of each conversation. To bias the model toward one voice, use `chat.py --role`.
