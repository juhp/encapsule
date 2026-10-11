-- SPDX-License-Identifier: Apache-2.0

module Config (
  Capability(..),
  listCaps,
  listCapsCmd,
  getCapabilities,
  progname,
  resolveCapabilities
  )
where

import Control.Monad (filterM)
import Data.List (delete, intercalate)
import qualified Data.Map.Strict as Map
import Data.Maybe (mapMaybe)
import qualified Data.Text as T
import SimpleCmd (error', (+-+))
import System.Directory (doesFileExist)
import System.Environment.XDG.BaseDir (getAllConfigFiles, getUserConfigFile)
import TOML (Value(..), Table, renderTOMLError, decodeFile)

import Paths_encapsule (getDataFileName)

progname :: String
progname = "encapsule"

data Capability = Capability
  { capVolumes :: [String]
  , capEnvs :: [String]
  , capPaths :: [String]
  , capInits :: [String]
  , capSecurityOpts :: [String]
  , capPodmanOpts :: [String]
  } deriving (Eq, Show) -- needed for tests

loadConfig :: IO (Maybe Table)
loadConfig = do
  userPath <- getUserConfigFile progname "config.toml"
  configPaths <- getAllConfigFiles progname "config.toml" >>= filterM doesFileExist
  paths <- if null $ delete userPath configPaths
           then do
             bundledPath <- getDataFileName "data/config.toml"
             exists <- doesFileExist bundledPath
             return $ configPaths ++ [bundledPath | exists]
           else return configPaths
  if null paths
    then return Nothing
    else do
      tables <- mapM loadTable paths
      return $ Just $ foldr mergeTables Map.empty tables
  where
    loadTable path = do
      result <- decodeFile path
      case result of
        Left e -> error' $ "config parse error in" +-+ path ++ ":" +-+
                          T.unpack (renderTOMLError e)
        Right table -> return table

-- XDG lists the user file first, followed by system files in priority order.
-- Merge nested tables, but replace other values (including arrays).
mergeTables :: Table -> Table -> Table
mergeTables = Map.unionWith mergeValue
  where
    mergeValue (Table preferred) (Table fallback) =
      Table $ mergeTables preferred fallback
    mergeValue preferred _ = preferred

getCapabilities :: IO Table
getCapabilities =
  getCapabilities' <$> loadConfig
  where
    getCapabilities' :: Maybe Table -> Table
    getCapabilities' Nothing = Map.empty
    getCapabilities' (Just table) =
      case Map.lookup (T.pack "capabilities") table of
        Just (Table t) -> t
        _ -> Map.empty

resolveCapabilities :: Table -> [String] -> IO Capability
resolveCapabilities caps capNames = do
  results <- mapM (resolveCap caps) capNames
  return Capability
    { capVolumes = concatMap capVolumes results
    , capEnvs = concatMap capEnvs results
    , capPaths = concatMap capPaths results
    , capInits = concatMap capInits results
    , capSecurityOpts = concatMap capSecurityOpts results
    , capPodmanOpts = concatMap capPodmanOpts results
    }

resolveCap :: Table -> String -> IO Capability
resolveCap caps name =
  case Map.lookup (T.pack name) caps of
    Just (Table cap) ->
      return Capability
        { capVolumes = getStringList "volumes" cap
        , capEnvs = getStringList "env" cap
        , capPaths = getStringList "path" cap
        , capInits = case getStringVal "init" cap of
            Just s -> [s]
            Nothing -> []
        , capSecurityOpts = getStringList "security_opts" cap
        , capPodmanOpts = getStringList "podman_opts" cap
        }
    _ -> do
      let available = if Map.null caps
                      then "(none defined)"
                      else intercalate ", " $ map T.unpack $ Map.keys caps
      error' $ "unknown capability '" ++ name ++ "'. Available:" +-+ available

getStringList :: String -> Table -> [String]
getStringList key table =
  case Map.lookup (T.pack key) table of
    Just (Array arr) -> mapMaybe valueToString arr
    _ -> []

getStringVal :: String -> Table -> Maybe String
getStringVal key table =
  case Map.lookup (T.pack key) table of
    Just (String t) -> Just (T.unpack t)
    _ -> Nothing

valueToString :: Value -> Maybe String
valueToString (String t) = Just (T.unpack t)
valueToString _ = Nothing

listCaps :: IO [String]
listCaps = map T.unpack . Map.keys <$> getCapabilities

listCapsCmd :: IO ()
listCapsCmd = do
  caps <- listCaps
  if null caps
    then putStrLn "No capabilities defined"
    else do
      putStrLn "Available capabilities:"
      mapM_ (putStrLn . ("  " ++)) caps
