-- SPDX-License-Identifier: Apache-2.0

module ConfigSpec (spec) where

import Control.Exception (bracket)
import qualified Data.Map.Strict as Map
import System.Directory (createDirectoryIfMissing, removeDirectoryRecursive)
import System.Environment (lookupEnv, setEnv, unsetEnv)
import System.FilePath ((</>), takeDirectory)
import System.Posix.Temp (mkdtemp)
import Test.Hspec

import Config (Capability(..), getCapabilities, listCaps, resolveCapabilities)
import EncapsuleTest (encapsule, encapsuleChecked, withGenericImage)

spec :: Spec
spec = describe "config" $ do
  it "combines podman options in capability selection order and replaces overridden arrays" $
    withConfigDirs $ \user system _ -> do
      writeConfig system $ unlines
        [ "[capabilities.network]"
        , "env = ['HOST_NETWORK']"
        , "podman_opts = ['--network=none']"
        , "[capabilities.ipc]"
        , "podman_opts = ['--ipc', 'host']"
        ]
      writeConfig user "[capabilities.network]\npodman_opts = ['--network=host']\n"
      resolve ["ipc", "network"] `shouldReturn`
        emptyCapability { capEnvs = ["HOST_NETWORK"], capPodmanOpts = ["--ipc", "host", "--network=host"] }
      writeConfig user "[capabilities.network]\npodman_opts = []\n"
      resolve ["network"] `shouldReturn` emptyCapability { capEnvs = ["HOST_NETWORK"] }

  it "passes capability podman options before explicit CLI options for run and create" $
    withGenericImage $ \img ->
      withConfigDirs $ \user _ _ -> do
        writeConfig user "[capabilities.ipc]\npodman_opts = ['--ipc=host']\n"
        mapM_ (\subcmd -> do
          out <- encapsuleChecked
            [subcmd, "--dryrun", "--cap", "ipc", "--podman-opt=--ipc=private", img]
          out `shouldContain` "--ipc=host --ipc=private")
          ["run", "create"]

  it "completes bundled capability names for run and create with --cap and -c" $
    withConfigDirs $ \user _ _ -> do
      writeBundledConfig user "[capabilities.ssh]\n[capabilities.git]\n"
      mapM_ (\(subcmd, flag) -> do
        completeCap subcmd flag "" `shouldReturn` ["git", "ssh"]
        completeCap subcmd flag "s" `shouldReturn` ["ssh"]
        completeCap subcmd flag "unknown" `shouldReturn` [])
        [(subcmd, flag) | subcmd <- ["run", "create"], flag <- ["--cap", "-c"]]

  it "completes merged capabilities once and respects system config precedence" $
    withConfigDirs $ \user system _ -> do
      writeBundledConfig user "[capabilities.bundled]\n"
      writeConfig system "[capabilities.shared]\nenv = ['SYSTEM']\n[capabilities.system]\n"
      writeConfig user "[capabilities.shared]\nenv = ['USER']\n[capabilities.user]\n"
      completeCap "run" "--cap" "" `shouldReturn` ["shared", "system", "user"]

  it "returns no capability completions when no config exists" $
    withConfigDirs $ \_ _ _ ->
      completeCap "run" "--cap" "" `shouldReturn` []

  it "returns Nothing when no config files exist, including bundled defaults" $
    withConfigDirs $ \_ _ _ ->
      listCaps `shouldReturn` []

  it "loads bundled defaults when no user or system config exists" $
    withConfigDirs $ \user _ _ -> do
      writeBundledConfig user "[capabilities.bundled]\nenv = ['BUNDLED']\n"
      resolve ["bundled"] `shouldReturn` emptyCapability { capEnvs = ["BUNDLED"] }
      out <- encapsule ["list-caps"]
      out `shouldBe` "Available capabilities:\n  bundled\n"

  it "merges user overrides over bundled defaults without a system config" $
    withConfigDirs $ \user _ _ -> do
      writeBundledConfig user $ unlines
        [ "[capabilities.shared]"
        , "env = ['BUNDLED']"
        , "path = ['/bundled/bin']"
        , "[capabilities.bundled]"
        , "volumes = ['bundled-volume']"
        ]
      writeConfig user "[capabilities.shared]\nenv = ['USER']\n"
      resolve ["shared", "bundled"] `shouldReturn`
        emptyCapability { capVolumes = ["bundled-volume"], capEnvs = ["USER"], capPaths = ["/bundled/bin"] }

  it "ignores bundled defaults when a system config exists" $
    withConfigDirs $ \user _ system -> do
      writeBundledConfig user "[capabilities.bundled]\nenv = ['BUNDLED']\n"
      writeConfig system "[capabilities.system]\nenv = ['SYSTEM']\n"
      out <- encapsule ["list-caps"]
      out `shouldBe` "Available capabilities:\n  system\n"

  it "lets an empty system config suppress bundled defaults" $
    withConfigDirs $ \user system _ -> do
      writeBundledConfig user "[capabilities.bundled]\nenv = ['BUNDLED']\n"
      writeConfig system ""
      getCapabilities `shouldReturn` Map.empty

  it "reports malformed bundled defaults when no system config exists" $
    withConfigDirs $ \user _ _ -> do
      writeBundledConfig user "[broken\n"
      out <- encapsule ["list-caps"]
      out `shouldContain` "config parse error in"
      out `shouldContain` (takeDirectory user </> "bundled" </> "data" </> "config.toml")

  it "ignores malformed bundled defaults when a system config exists" $
    withConfigDirs $ \user system _ -> do
      writeBundledConfig user "[broken\n"
      writeConfig system "[capabilities.system]\nenv = ['SYSTEM']\n"
      resolve ["system"] `shouldReturn` emptyCapability { capEnvs = ["SYSTEM"] }

  it "loads a user config without a system config" $
    withConfigDirs $ \user _ _ -> do
      writeConfig user "[capabilities.user]\nenv = ['USER_ONLY']\n"
      resolve ["user"] `shouldReturn` emptyCapability { capEnvs = ["USER_ONLY"] }

  it "loads a system config without a user config" $
    withConfigDirs $ \_ system _ -> do
      writeConfig system "[capabilities.system]\nenv = ['SYSTEM_ONLY']\n"
      resolve ["system"] `shouldReturn` emptyCapability { capEnvs = ["SYSTEM_ONLY"] }

  it "merges capability fields and replaces arrays and scalar values" $
    withConfigDirs $ \user system _ -> do
      writeConfig system $ unlines
        [ "[capabilities.shared]"
        , "volumes = ['system-volume']"
        , "env = ['SYSTEM_ENV']"
        , "path = ['/system/bin']"
        , "init = 'system-init'"
        , "security_opts = ['label=disable']"
        , "[capabilities.system]"
        , "env = ['SYSTEM_ONLY']"
        ]
      writeConfig user $ unlines
        [ "[capabilities.shared]"
        , "volumes = []"
        , "env = ['USER_ENV']"
        , "init = 'user-init'"
        , "[capabilities.user]"
        , "env = ['USER_ONLY']"
        ]
      resolve ["shared"] `shouldReturn`
        emptyCapability { capEnvs = ["USER_ENV"], capPaths = ["/system/bin"], capInits = ["user-init"], capSecurityOpts = ["label=disable"] }
      resolve ["system", "user"] `shouldReturn`
        emptyCapability { capEnvs = ["SYSTEM_ONLY", "USER_ONLY"] }

  it "respects system directory order and user precedence" $
    withConfigDirs $ \user first second -> do
      writeConfig second "[capabilities.shared]\nenv = ['SECOND']\npath = ['/second/bin']\n"
      writeConfig first "[capabilities.shared]\nenv = ['FIRST']\n"
      resolve ["shared"] `shouldReturn` emptyCapability { capEnvs = ["FIRST"], capPaths = ["/second/bin"] }
      writeConfig user "[capabilities.shared]\nenv = ['USER']\n"
      resolve ["shared"] `shouldReturn` emptyCapability { capEnvs = ["USER"], capPaths = ["/second/bin"] }

  it "lets a user value replace a system table" $
    withConfigDirs $ \user system _ -> do
      writeConfig system "[capabilities.shared]\nenv = ['SYSTEM']\n"
      writeConfig user "capabilities = []\n"
      getCapabilities `shouldReturn` Map.empty

  it "reports the path of a malformed system config even with a user config" $
    withConfigDirs $ \user system _ -> do
      writeConfig user "[capabilities.user]\nenv = ['USER']\n"
      writeConfig system "[broken\n"
      out <- encapsule ["list-caps"]
      out `shouldContain` "config parse error in"
      out `shouldContain` (system </> "encapsule" </> "config.toml")

completeCap :: String -> String -> String -> IO [String]
completeCap subcmd flag prefix =
  lines <$> encapsuleChecked
    (["--bash-completion-index", "3"] ++
     concatMap (\word -> ["--bash-completion-word", word])
       ["encapsule", subcmd, flag, prefix])

emptyCapability :: Capability
emptyCapability = Capability
  { capVolumes = []
  , capEnvs = []
  , capPaths = []
  , capInits = []
  , capSecurityOpts = []
  , capPodmanOpts = []
  }

resolve :: [String] -> IO Capability
resolve names = do
  caps <- getCapabilities
  resolveCapabilities caps names

writeConfig :: FilePath -> String -> IO ()
writeConfig dir contents = do
  let appDir = dir </> "encapsule"
  createDirectoryIfMissing True appDir
  writeFile (appDir </> "config.toml") contents

writeBundledConfig :: FilePath -> String -> IO ()
writeBundledConfig user contents = do
  let dataDir = takeDirectory user </> "bundled" </> "data"
  createDirectoryIfMissing True dataDir
  writeFile (dataDir </> "config.toml") contents

withConfigDirs :: (FilePath -> FilePath -> FilePath -> IO a) -> IO a
withConfigDirs action =
  bracket (mkdtemp "/tmp/encapsule-config-test-XXXXXX") removeDirectoryRecursive $ \tmp -> do
    let user = tmp </> "user"
        first = tmp </> "system-first"
        second = tmp </> "system-second"
    withEnv "XDG_CONFIG_HOME" user $
      withEnv "XDG_CONFIG_DIRS" (first ++ ":" ++ second) $
        withEnv "encapsule_datadir" (tmp </> "bundled") $
          action user first second

withEnv :: String -> String -> IO a -> IO a
withEnv key value action =
  bracket (lookupEnv key) restore $ \_ -> do
    setEnv key value
    action
  where
    restore Nothing = unsetEnv key
    restore (Just old) = setEnv key old
