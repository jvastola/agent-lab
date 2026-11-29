-- | Offline tests, base only. Run with: runhaskell test/Spec.hs
module Main (main) where

import AgentLab
import Control.Exception (SomeException, try)
import System.Exit (exitFailure, exitSuccess)

assert :: String -> Bool -> IO Bool
assert name cond = do
  putStrLn ((if cond then "PASS " else "FAIL ") ++ name)
  return cond

fakeLlm :: String -> IO String
fakeLlm prompt = return ("FAKE:" ++ take 20 prompt)

boomLlm :: String -> IO String
boomLlm _ = ioError (userError "ollama down")

main :: IO ()
main = do
  r1 <- assert "normalize trims/collapses/lowercases"
    (normalizeQuery "  Godot   RIGID Body\n" == "godot rigid body")
  r2 <- assert "search hit"
    (results (searchNode defaultKnowledgeBase (AgentState "Godot Rigid Body" "" "")) == "Use RigidBody3D with a joint for physics rigs.")
  r3 <- assert "search miss"
    (results (searchNode defaultKnowledgeBase (AgentState "unknown thing" "" "")) == "No exact match for 'unknown thing'.")
  r4 <- assert "prompt contains context"
    (let p = buildPrompt (AgentState "langgraph" "Graphs route agents." "")
     in "langgraph" `isInfixOf` p && "Graphs route agents." `isInfixOf` p)
  st5 <- answerWith fakeLlm (AgentState "q" "r" "")
  r5 <- assert "answer uses injected llm" (take 5 (answer st5) == "FAKE:")
  st6 <- answerWith boomLlm (AgentState "q" "r" "")
  r6 <- assert "answer falls back on llm failure" (answer st6 == "Based on search results: r")
  st7 <- runGraph defaultKnowledgeBase fakeLlm "langgraph"
  r7 <- assert "graph threads search->answer"
    (results st7 == "Graphs route agents: nodes do work, edges decide control flow."
      && take 5 (answer st7) == "FAKE:")
  if and [r1, r2, r3, r4, r5, r6, r7]
    then putStrLn "All tests passed." >> exitSuccess
    else putStrLn "Some tests failed." >> exitFailure
  where
    isInfixOf needle hay = any (startsWith needle) (tails hay)
    startsWith [] _ = True
    startsWith _ [] = False
    startsWith (x : xs) (y : ys) = x == y && startsWith xs ys
    tails [] = [[]]
    tails s@(_ : xs) = s : tails xs
