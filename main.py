"""agent-lab: tiny LangGraph search-then-answer agent.

Graph: START -> search -> answer -> END
"""
from __future__ import annotations

import argparse
import logging
import os
import sys
from collections.abc import Callable
from typing import TypedDict

from langchain_ollama import OllamaLLM
from langgraph.graph import END, START, StateGraph

MODEL = os.environ.get("OLLAMA_MODEL", "qwen3:4b")

KNOWLEDGE_BASE: dict[str, str] = {
    "godot rigid body": "Use RigidBody3D with a joint for physics rigs.",
    "llama.cpp server": "Run `llama-server -m model.gguf` for an OpenAI/Anthropic API.",
    "langgraph": "Graphs route agents: nodes do work, edges decide control flow.",
}

logger = logging.getLogger(__name__)


class AgentState(TypedDict):
    query: str
    results: str
    answer: str


def normalize_query(query: str) -> str:
    """Normalize for knowledge-base lookup: trim + collapse whitespace + lowercase."""
    return " ".join(query.strip().lower().split())


def search_node(state: AgentState) -> dict:
    """Pure node: look up the normalized query in the knowledge base."""
    query = state["query"]
    key = normalize_query(query)
    results = KNOWLEDGE_BASE.get(key, f"No exact match for '{query}'.")
    return {"results": results}


def build_prompt(query: str, results: str) -> str:
    return (
        "You are a concise coding assistant. Using only the search results below, "
        f"answer the user's question.\n\nQuery: {query}\n"
        f"Results: {results}\n\nAnswer:"
    )


def make_answer_node(
    llm_factory: Callable[[], object] | None = None,
) -> Callable[[AgentState], dict]:
    """Return an answer node; llm_factory injection keeps unit tests offline."""

    def answer_node(state: AgentState) -> dict:
        factory = llm_factory or (lambda: OllamaLLM(model=MODEL))
        llm = factory()
        prompt = build_prompt(state["query"], state["results"])
        try:
            answer = llm.invoke(prompt)
        except Exception as exc:  # Ollama down, model missing, etc.
            logger.warning("LLM call failed (%s); using fallback answer.", exc)
            answer = f"Based on search results: {state['results']}"
        return {"answer": str(answer)}

    return answer_node


def build_graph(answer_node_fn: Callable[[AgentState], dict] | None = None) -> object:
    graph = StateGraph(AgentState)
    graph.add_node("search", search_node)
    graph.add_node("answer", answer_node_fn or make_answer_node())
    graph.add_edge(START, "search")
    graph.add_edge("search", "answer")
    graph.add_edge("answer", END)
    return graph.compile()


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Run the search-then-answer agent.")
    parser.add_argument(
        "query",
        nargs="?",
        default=os.environ.get("QUERY", "godot rigid body"),
        help="User question (default: $QUERY or 'godot rigid body')",
    )
    parser.add_argument(
        "--model",
        default=MODEL,
        help=f"Ollama model (default: $OLLAMA_MODEL or '{MODEL}')",
    )
    parser.add_argument(
        "--offline",
        action="store_true",
        help="Skip the LLM and just print search results.",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    logging.basicConfig(level=logging.INFO, format="%(levelname)s: %(message)s")
    args = parse_args(argv)

    if args.offline:
        result = {"query": args.query, "results": search_node({"query": args.query, "results": "", "answer": ""})["results"]}
        print(f"\nQuery: {args.query}\nResults: {result['results']}")
        return 0

    global MODEL
    MODEL = args.model
    try:
        result = build_graph().invoke({"query": args.query})
    except Exception as exc:
        logger.error("Agent run failed: %s", exc)
        return 1
    print(f"\nQuery: {args.query}\nAnswer: {result['answer']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
