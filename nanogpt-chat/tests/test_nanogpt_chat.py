import json
import sys
from pathlib import Path

import torch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import prepare as P  # noqa: E402
from model import GPT, GPTConfig  # noqa: E402


def test_model_forward_and_generate():
    cfg = GPTConfig(vocab_size=64, block_size=16, n_layer=2, n_head=2, n_embd=32, dropout=0.0)
    m = GPT(cfg).eval()
    x = torch.randint(0, 64, (2, 16))
    logits, loss = m(x, x)
    assert logits.shape == (2, 16, 64) and loss.item() > 0
    out = list(m.generate(x[:1, :4], max_new_tokens=20))  # longer than block_size is fine
    assert len(out) == 20


def test_clean_redacts_and_strips_injections():
    t = "hi <system-reminder>secret</system-reminder> me@x.com sk-ant-abcdefghijklmnopqrstuvwxyz <|end|>"
    out = P.clean(t, 0)
    assert "secret" not in out and "<EMAIL>" in out and "<API_KEY>" in out and "<|end|>" not in out


def test_claude_code_loader(tmp_path):
    proj = tmp_path / "-proj"
    (proj / "s1" / "subagents").mkdir(parents=True)
    rows = [
        {"type": "user", "message": {"content": "fix the bug"}},
        {"type": "assistant", "message": {"content": [{"type": "thinking", "thinking": "hmm"}, {"type": "tool_use"}]}},
        {"type": "user", "message": {"content": [{"type": "tool_result", "content": "lots of output"}]}},
        {"type": "assistant", "message": {"content": [{"type": "text", "text": "fixed it"}]}},
        {"type": "user", "isMeta": True, "message": {"content": "meta"}},
    ]
    (proj / "s1.jsonl").write_text("\n".join(map(json.dumps, rows)))
    sub = [{"type": "user", "isSidechain": True, "message": {"content": "explore"}},
           {"type": "assistant", "isSidechain": True, "message": {"content": [{"type": "text", "text": "found"}]}}]
    (proj / "s1" / "subagents" / "agent-a.jsonl").write_text("\n".join(map(json.dumps, sub)))
    convs = [P.merge_turns(c) for c in P.load_claude_code(str(tmp_path))]
    assert convs[0] == [("user", "fix the bug"), ("assistant", "fixed it")]
    assert convs[1] == [("user", "explore"), ("assistant", "found")]
    assert len(P.load_claude_code(str(tmp_path), subagents=False)) == 1


def test_codex_loader(tmp_path):
    def msg(role, kind, text):
        return {"type": "response_item", "payload": {"type": "message", "role": role, "content": [{"type": kind, "text": text}]}}
    rows = [msg("developer", "input_text", "sys"), msg("user", "input_text", "<environment_context>x</environment_context>"),
            msg("user", "input_text", "make it faster"), {"type": "response_item", "payload": {"type": "function_call"}},
            msg("assistant", "output_text", "done")]
    (tmp_path / "a.jsonl").write_text("\n".join(map(json.dumps, rows)))
    convs = [P.merge_turns(c) for c in P.load_codex(str(tmp_path))]
    assert convs == [[("user", "make it faster"), ("assistant", "done")]]


def test_chatgpt_loader_follows_current_branch(tmp_path):
    def node(role, text, parent):
        return {"message": {"author": {"role": role}, "content": {"content_type": "text", "parts": [text]}}, "parent": parent}
    conv = {"current_node": "c", "mapping": {"a": node("user", "hi", None), "b": node("assistant", "old", "a"),
                                             "c": node("assistant", "new", "a")}}
    f = tmp_path / "conversations.json"
    f.write_text(json.dumps([conv]))
    assert P.load_chatgpt(str(f)) == [[("user", "hi"), ("assistant", "new")]]
