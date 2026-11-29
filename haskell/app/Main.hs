-- | Executable: runs search-then-answer. No extra deps beyond base.
module Main (main) where

import AgentLab (AgentState (..), defaultKnowledgeBase, runGraph)
import System.Environment (getArgs, lookupEnv)

-- | Stand-in LLM: echoes the prompt so the program runs without Ollama.
-- Replace with a real HTTP call to Ollama (POST /api/generate)
-- when you want live answers.
stubLlm :: String -> IO String
stubLlm prompt = return ("[stub-llm] " ++ prompt)

main :: IO ()
main = do
  args <- getArgs
  envQuery <- lookupEnv "QUERY"
  let query = case args of
        (q : _) | take 2 q /= "--" -> q
        _ -> maybe "godot rigid body" id envQuery
      offline = "--offline" `elem` args
      llm = if offline then (\p -> return ("[offline] " ++ p)) else stubLlm
  st <- runGraph defaultKnowledgeBase llm query
  if offline
    then putStrLn ("\nQuery: " ++ query st ++ "\nResults: " ++ results st)
    else putStrLn ("\nQuery: " ++ query st ++ "\nAnswer: " ++ answer st)
