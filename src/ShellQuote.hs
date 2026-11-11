-- SPDX-License-Identifier: Apache-2.0

module ShellQuote (shellQuote) where

import Data.Char (isAsciiLower, isAsciiUpper, isDigit)

shellQuote :: String -> String
shellQuote "" = "''"
shellQuote s
  | all isSafe s = s
  | otherwise = "'" ++ concatMap escSQ s ++ "'"
  where
    isSafe c = isAsciiUpper c || isAsciiLower c || isDigit c ||
               c `elem` "-_./=:@,+"
    escSQ '\'' = "'\\''"
    escSQ c = [c]
