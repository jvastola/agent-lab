"""Turn your LLM conversation history into a tokenized training set.

Sources (combine any of them):
  --claude-code [DIR]     Claude Code transcripts incl. subagents (default ~/.claude/projects)
  --codex [DIR]           Codex CLI/Desktop sessions (default ~/.codex/sessions)
  --chatgpt FILE          ChatGPT export: conversations.json from Settings > Data controls > Export
  --claude-ai FILE        Claude.ai export: conversations.json from Settings > Privacy > Export data
  --text DIR              any folder of .txt / .md files (used as raw text)

Output (in data/, which is gitignored):
  train.bin / val.bin     uint16 token ids
  tokenizer.json          byte-level BPE trained on your corpus
  corpus_sample.txt       first ~20 KB of the formatted corpus, to eyeball what the model sees
  meta.json               stats
"""

from __future__ import annotations

import argparse
import glob
import hashlib
import json
import os
import random
import re
from pathlib import Path

import numpy as np

USER, ASSISTANT, END, EOT = "<|user|>", "<|assistant|>", "<|end|>", "<|endoftext|>"
SPECIAL_TOKENS = [EOT, USER, ASSISTANT, END]

Turn = tuple[str, str]  # (role, text) where role is "user" | "assistant"

# ---------------------------------------------------------------- cleaning

_SYSTEM_TAGS = re.compile(
    r"<(system-reminder|local-command-stdout|local-command-caveat|command-name|command-message|"
    r"command-args|pasted_content[^>]*|environment_context|user_instructions|turn_aborted|permissions[^>]*)>.*?</\1>",
    re.S,
)
_REDACTIONS = [
    (re.compile(r"\b(sk-(?:ant-)?[A-Za-z0-9_\-]{20,})"), "<API_KEY>"),
    (re.compile(r"\b(gh[pousr]_[A-Za-z0-9]{30,})"), "<GITHUB_TOKEN>"),
    (re.compile(r"\b(AKIA[0-9A-Z]{16})\b"), "<AWS_KEY>"),
    (re.compile(r"\beyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}"), "<JWT>"),
    (re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----", re.S), "<PRIVATE_KEY>"),
    (re.compile(r"[\w.+-]+@[\w-]+\.[\w.-]+"), "<EMAIL>"),
]


def clean(text: str, max_chars: int) -> str:
    text = _SYSTEM_TAGS.sub("", text)
    for pat, repl in _REDACTIONS:
        text = pat.sub(repl, text)
    # strip our own control tokens if they ever appear literally
    for tok in SPECIAL_TOKENS:
        text = text.replace(tok, "")
    text = re.sub(r"\n{3,}", "\n\n", text).strip()
    if max_chars and len(text) > max_chars:
        text = text[:max_chars].rstrip() + "\n[...]"
    return text


def merge_turns(turns: list[Turn]) -> list[Turn]:
    """Drop empties and merge consecutive same-role turns."""
    out: list[Turn] = []
    for role, text in turns:
        if not text:
            continue
        if out and out[-1][0] == role:
            out[-1] = (role, out[-1][1] + "\n\n" + text)
        else:
            out.append((role, text))
    return out


def format_conversation(turns: list[Turn]) -> str:
    parts = []
    for role, text in turns:
        parts.append(f"{USER if role == 'user' else ASSISTANT}\n{text}{END}\n")
    return "".join(parts) + EOT


# ---------------------------------------------------------------- loaders


def _block_text(content) -> str:
    """Text from a str or a list of content blocks; ignores tool calls/results/thinking."""
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text")
    return ""


def load_claude_code(root: str, subagents: bool = True) -> list[list[Turn]]:
    root = os.path.expanduser(root)
    paths = sorted(glob.glob(os.path.join(root, "*", "*.jsonl")))
    if subagents:  # <project>/<session>/subagents/agent-*.jsonl; the "user" side is the parent agent's prompt
        paths += sorted(glob.glob(os.path.join(root, "*", "*", "subagents", "*.jsonl")))
    convs = []
    for path in paths:
        in_subagent_file = f"{os.sep}subagents{os.sep}" in path
        turns: list[Turn] = []
        try:
            lines = open(path, encoding="utf-8", errors="replace").readlines()
        except OSError:
            continue
        for line in lines:
            try:
                d = json.loads(line)
            except json.JSONDecodeError:
                continue
            kind = d.get("type")
            if kind not in ("user", "assistant") or d.get("isMeta"):
                continue
            if d.get("isSidechain") and not in_subagent_file:
                continue
            msg = d.get("message") or {}
            content = msg.get("content")
            if kind == "user" and isinstance(content, list) and any(
                isinstance(b, dict) and b.get("type") == "tool_result" for b in content
            ):
                continue  # tool output, not something you typed
            text = _block_text(content)
            if kind == "user" and text.lstrip().startswith(("<command-", "<local-command", "Caveat:")):
                continue
            turns.append((kind, text))
        convs.append(turns)
    return convs


_CODEX_INJECTED = ("<environment_context>", "# AGENTS.md instructions", "<user_instructions>", "<turn_aborted>", "<permissions")


def load_codex(root: str) -> list[list[Turn]]:
    convs = []
    for path in sorted(glob.glob(os.path.join(os.path.expanduser(root), "**", "*.jsonl"), recursive=True)):
        turns: list[Turn] = []
        try:
            fh = open(path, encoding="utf-8", errors="replace")
        except OSError:
            continue
        with fh:
            for line in fh:
                if '"message"' not in line:  # cheap skip: most lines are tool calls / token counts
                    continue
                try:
                    d = json.loads(line)
                except json.JSONDecodeError:
                    continue
                p = d.get("payload") or {}
                role = p.get("role")
                if d.get("type") != "response_item" or p.get("type") != "message" or role not in ("user", "assistant"):
                    continue
                texts = [b.get("text", "") for b in p.get("content") or [] if isinstance(b, dict)
                         and b.get("type") in ("input_text", "output_text")]
                texts = [t for t in texts if not t.lstrip().startswith(_CODEX_INJECTED)]
                turns.append((role, "\n".join(texts)))
        convs.append(turns)
    return convs


def load_chatgpt(path: str) -> list[list[Turn]]:
    convs = []
    for conv in json.load(open(path, encoding="utf-8")):
        mapping = conv.get("mapping") or {}
        node_id = conv.get("current_node")
        chain = []
        while node_id and node_id in mapping:  # follow the branch you actually ended on
            node = mapping[node_id]
            if node.get("message"):
                chain.append(node["message"])
            node_id = node.get("parent")
        turns: list[Turn] = []
        for m in reversed(chain):
            role = (m.get("author") or {}).get("role")
            if role not in ("user", "assistant"):
                continue
            c = m.get("content") or {}
            if c.get("content_type") not in (None, "text", "multimodal_text"):
                continue
            text = "\n".join(p for p in c.get("parts") or [] if isinstance(p, str))
            turns.append((role, text))
        convs.append(turns)
    return convs


def load_claude_ai(path: str) -> list[list[Turn]]:
    convs = []
    for conv in json.load(open(path, encoding="utf-8")):
        turns: list[Turn] = []
        for m in conv.get("chat_messages") or []:
            role = {"human": "user", "assistant": "assistant"}.get(m.get("sender"))
            if not role:
                continue
            text = _block_text(m.get("content")) or m.get("text", "")
            turns.append((role, text))
        convs.append(turns)
    return convs


def load_text_dir(root: str) -> list[str]:
    docs = []
    for p in sorted(Path(root).expanduser().rglob("*")):
        if p.suffix.lower() in (".txt", ".md") and p.is_file():
            docs.append(p.read_text(encoding="utf-8", errors="replace"))
    return docs


# ---------------------------------------------------------------- main


def build_documents(args) -> tuple[list[str], dict]:
    stats: dict[str, int] = {}
    raw: list[list[Turn]] = []
    if args.claude_code:
        c = load_claude_code(args.claude_code, subagents=not args.no_subagents)
        stats["claude_code_files"] = len(c)
        raw += c
    if args.codex:
        c = load_codex(args.codex)
        stats["codex_sessions"] = len(c)
        raw += c
    for f in args.chatgpt or []:
        c = load_chatgpt(f)
        stats["chatgpt_conversations"] = stats.get("chatgpt_conversations", 0) + len(c)
        raw += c
    for f in args.claude_ai or []:
        c = load_claude_ai(f)
        stats["claude_ai_conversations"] = stats.get("claude_ai_conversations", 0) + len(c)
        raw += c

    docs, seen = [], set()
    for turns in raw:
        turns = merge_turns([(r, clean(t, args.max_chars)) for r, t in turns])
        if len(turns) < 2:
            continue
        doc = format_conversation(turns)
        h = hashlib.sha1(doc.encode()).hexdigest()
        if h in seen:  # resumed/forked sessions duplicate whole transcripts
            continue
        seen.add(h)
        docs.append(doc)
    for d in args.text or []:
        for t in load_text_dir(d):
            t = clean(t, 0)
            if t:
                docs.append(t + EOT)
    stats["documents"] = len(docs)
    return docs, stats


def train_tokenizer(docs: list[str], vocab_size: int):
    from tokenizers import Tokenizer, decoders, models, pre_tokenizers, trainers

    tok = Tokenizer(models.BPE())
    tok.pre_tokenizer = pre_tokenizers.ByteLevel(add_prefix_space=False)
    tok.decoder = decoders.ByteLevel()
    trainer = trainers.BpeTrainer(
        vocab_size=vocab_size,
        special_tokens=SPECIAL_TOKENS,
        initial_alphabet=pre_tokenizers.ByteLevel.alphabet(),
        show_progress=True,
    )
    tok.train_from_iterator(docs, trainer=trainer)
    return tok


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--claude-code", nargs="?", const="~/.claude/projects", default=None, metavar="DIR")
    ap.add_argument("--no-subagents", action="store_true", help="skip Claude Code subagent transcripts")
    ap.add_argument("--codex", nargs="?", const="~/.codex/sessions", default=None, metavar="DIR")
    ap.add_argument("--chatgpt", action="append", metavar="FILE")
    ap.add_argument("--claude-ai", action="append", metavar="FILE")
    ap.add_argument("--text", action="append", metavar="DIR")
    ap.add_argument("--out", default="data")
    ap.add_argument("--vocab-size", type=int, default=8192)
    ap.add_argument("--max-chars", type=int, default=4000, help="truncate any single message (pasted logs etc.)")
    ap.add_argument("--val-frac", type=float, default=0.05)
    ap.add_argument("--seed", type=int, default=1337)
    args = ap.parse_args()
    if not (args.claude_code or args.codex or args.chatgpt or args.claude_ai or args.text):
        args.claude_code, args.codex = "~/.claude/projects", "~/.codex/sessions"
        print("no source given; defaulting to --claude-code ~/.claude/projects --codex ~/.codex/sessions")

    docs, stats = build_documents(args)
    if not docs:
        raise SystemExit("no conversations found")
    random.Random(args.seed).shuffle(docs)
    n_val = max(1, int(len(docs) * args.val_frac))
    val_docs, train_docs = docs[:n_val], docs[n_val:]
    print(f"{len(docs)} documents, {sum(map(len, docs)) / 1e6:.1f}M chars")

    os.makedirs(args.out, exist_ok=True)
    with open(os.path.join(args.out, "corpus_sample.txt"), "w") as f:
        f.write("".join(train_docs)[:20_000])

    tok = train_tokenizer(train_docs, args.vocab_size)
    tok.save(os.path.join(args.out, "tokenizer.json"))
    assert tok.get_vocab_size() <= 65535

    for name, split in (("train", train_docs), ("val", val_docs)):
        ids = [i for enc in tok.encode_batch(split) for i in enc.ids]
        np.array(ids, dtype=np.uint16).tofile(os.path.join(args.out, f"{name}.bin"))
        stats[f"{name}_tokens"] = len(ids)
        print(f"{name}: {len(ids):,} tokens")

    stats["vocab_size"] = tok.get_vocab_size()
    json.dump(stats, open(os.path.join(args.out, "meta.json"), "w"), indent=2)
    print(json.dumps(stats, indent=2))


if __name__ == "__main__":
    main()
