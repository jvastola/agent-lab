"""Offline tests for the search-then-answer agent."""
from main import (
    build_graph,
    build_prompt,
    make_answer_node,
    normalize_query,
    search_node,
)


def test_normalize_query():
    assert normalize_query("  Godot   RIGID Body\n") == "godot rigid body"
    assert normalize_query("LangGraph") == "langgraph"


def test_search_hit():
    out = search_node({"query": "Godot Rigid Body", "results": "", "answer": ""})
    assert "RigidBody3D" in out["results"]


def test_search_miss():
    out = search_node({"query": "unknown thing", "results": "", "answer": ""})
    assert "No exact match" in out["results"]


def test_build_prompt_contains_context():
    prompt = build_prompt("langgraph", "Graphs route agents.")
    assert "langgraph" in prompt
    assert "Graphs route agents." in prompt


class _FakeLLM:
    def invoke(self, prompt: str) -> str:
        return f"FAKE:{prompt[:20]}"


def test_answer_node_uses_factory():
    node = make_answer_node(llm_factory=_FakeLLM)
    out = node({"query": "q", "results": "r", "answer": ""})
    assert out["answer"].startswith("FAKE:")


def test_answer_node_falls_back_when_llm_fails():
    class _Boom:
        def invoke(self, prompt: str):
            raise ConnectionError("ollama down")

    node = make_answer_node(llm_factory=_Boom)
    out = node({"query": "q", "results": "r", "answer": ""})
    assert out["answer"] == "Based on search results: r"


def test_graph_runs_offline_with_fake_llm():
    graph = build_graph(answer_node_fn=make_answer_node(llm_factory=_FakeLLM))
    result = graph.invoke({"query": "langgraph"})
    assert "Graphs route agents" in result["results"]
    assert result["answer"].startswith("FAKE:")
