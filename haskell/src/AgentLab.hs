-- | Core logic for agent-lab, kept dependency-free (base only).
--
-- Mirrors the Python LangGraph pipeline: @search -> answer@.
-- 'searchNode' is pure; 'runGraph' takes the LLM as a function argument
-- so tests can inject a fake, just like the Python @make_answer_node@.
module AgentLab
  ( AgentState (..)
  , KnowledgeBase
  , defaultKnowledgeBase
  , normalizeQuery
  , searchNode
  , buildPrompt
  , answerWith
  , runGraph
  ) where

import Control.Exception (SomeException, catch)
import Data.Char (isSpace, toLower)
import Data.List (dropWhileEnd)

-- | Agent state threaded through the pipeline.
data AgentState = AgentState
  { query   :: String
  , results :: String
  , answer  :: String
  } deriving (Show, Eq)

-- | Lookup table from normalized query to canned result.
type KnowledgeBase = [(String, String)]

-- | Default knowledge base. Keys must already be normalized.
defaultKnowledgeBase :: KnowledgeBase
defaultKnowledgeBase =
  [ ("godot rigid body", "Use RigidBody3D with a joint for physics rigs.")
  , ("llama.cpp server", "Run `llama-server -m model.gguf` for an OpenAI/Anthropic API.")
  , ("langgraph", "Graphs route agents: nodes do work, edges decide control flow.")
  ]

-- | Trim, collapse internal whitespace, and lowercase.
normalizeQuery :: String -> String
normalizeQuery = unwords . words . map toLower . trim
  where
    trim = dropWhileEnd isSpace . dropWhile isSpace

-- | Pure search step: fill in 'results' from the knowledge base.
searchNode :: KnowledgeBase -> AgentState -> AgentState
searchNode kb st =
  case lookup (normalizeQuery (query st)) kb of
    Just r  -> st { results = r }
    Nothing -> st { results = "No exact match for '" ++ query st ++ "'." }

-- | Build the LLM prompt from query + search results.
buildPrompt :: AgentState -> String
buildPrompt st =
  "You are a concise coding assistant. Using only the search results below, "
  ++ "answer the user's question.\n\nQuery: " ++ query st ++ "\n"
  ++ "Results: " ++ results st ++ "\n\nAnswer:"

-- | Answer step with an injected LLM function.
-- Falls back to echoing search results when the LLM throws.
answerWith :: (String -> IO String) -> AgentState -> IO AgentState
answerWith llm st =
  catch (fmap (\a -> st { answer = a }) (llm (buildPrompt st)))
        (\(_ :: SomeException) ->
          return st { answer = "Based on search results: " ++ results st })

-- | Full pipeline: search, then answer.
runGraph :: KnowledgeBase -> (String -> IO String) -> String -> IO AgentState
runGraph kb llm q = answerWith llm (searchNode kb (AgentState q "" ""))
