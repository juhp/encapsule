-- SPDX-License-Identifier: Apache-2.0

module Main (main) where

import Control.Exception (finally)
import Control.Monad (unless)
import Data.List (isInfixOf)
import Data.Maybe (fromMaybe)
import System.Directory (canonicalizePath, createDirectoryIfMissing,
                         removeDirectoryRecursive)
import System.Exit (ExitCode(..))
import System.FilePath ((</>))
import System.Posix.Process (getProcessID)
import System.Posix.Temp (mkdtemp)
import System.Process (readProcessWithExitCode)
import Test.Hspec

import EncapsuleTest
import qualified CommandSpec
import qualified CompletionSpec
import qualified ConfigSpec
import qualified EnterSpec
import qualified VolumeSpec

main :: IO ()
main = hspec spec

spec :: Spec
spec = do
  CommandSpec.spec
  CompletionSpec.spec
  ConfigSpec.spec
  EnterSpec.spec
  VolumeSpec.spec
  describe "dryrun" $ do
    it "shares host networking with --network-host" $
      withGenericImage $ \img -> do
        out <- dryrun ["--network-host", img]
        out `shouldContain` "--net host"

    it "podman run has keep-id, TERM & LANG" $
      withGenericImage $ \img -> do
        out <- dryrun [img]
        out `shouldContain` "podman run"
        out `shouldContain` "--userns=keep-id"
        out `shouldContain` "-e TERM"
        out `shouldContain` "-e LANG=C.UTF-8"

    it "applies --name" $
      withGenericImage $ \img -> do
        pid <- getProcessID
        let n = "testhost" ++ show pid
        out <- dryrun ["--name", n, img]
        out `shouldContain` ("--name encapsule-" ++ n)

    it "applies --name ^ without encapsule- prefix" $
      withGenericImage $ \img -> do
        out <- dryrun ["--name", "^bare-encap-test", img]
        out `shouldContain` "--name bare-encap-test"

    it "sets --project workdir and container name" $
      withGenericImage $ \img ->
        withTestDir $ \tmp -> do
          let proj = tmp </> "proj"
          createDirectoryIfMissing True proj
          out <- dryrun ["--project", proj, img]
          out `shouldContain` "--workdir"
          out `shouldContain` "--name encapsule-"
          out `shouldContain` "-proj"

    it "runs directly as root with --user root" $
      withGenericImage $ \img -> do
        out <- dryrun ["--user", "root", img]
        debugField out "user" `shouldBe` Just "root"
        debugField out "switch" `shouldBe` Just "none"
        debugField out "container home" `shouldBe` Just "/root"
        out `shouldContain` "--user=root"
        out `shouldNotContain` "runuser -u root"
        out `shouldNotContain` "sudo -n --preserve-env -u root"

    it "treats --root as shorthand for --user root" $
      withGenericImage $ \img -> do
        out <- dryrun ["--root", img]
        debugField out "user" `shouldBe` Just "root"
        debugField out "switch" `shouldBe` Just "none"
        debugField out "container home" `shouldBe` Just "/root"
        out `shouldContain` "--user=root"

  describe "ubuntu" $ do
    it "uses ubuntu user and passwd home for UID 1000" $ do
      img <- ubuntuImg
      requireImage img
      uid <- hostUid
      unless (uid == "1000") $
        pendingWith $ "host uid is " ++ uid ++ ", not 1000"
      user <- hostUser
      out <- dryrun [img]
      case debugField out "image user" of
        Just "ubuntu" -> do
          assertUserSwitch out "ubuntu"
          out `shouldNotContain` ("runuser -u " ++ user)
          out `shouldContain` "--workdir /home/ubuntu"
          case debugField out "HOME" of
            Just hosthome ->
              out `shouldNotContain` ("-e=HOME=" ++ hosthome)
            Nothing -> expectationFailure "ubuntu debug HOME line"
          debugField out "container home" `shouldBe` Just "/home/ubuntu"
        other ->
          pendingWith $ "image user is " ++ fromMaybe "unknown" other ++ ", not ubuntu"

    it "mounts --home on /home/ubuntu" $ do
      img <- ubuntuImg
      requireImage img
      uid <- hostUid
      unless (uid == "1000") $
        pendingWith $ "host uid is " ++ uid ++ ", not 1000"
      out0 <- dryrun [img]
      unless (debugField out0 "image user" == Just "ubuntu") $
        pendingWith "image user is not ubuntu"
      withTestDir $ \tmp -> do
        let homeTmp = tmp </> "home"
        createDirectoryIfMissing True homeTmp
        homeAbs <- canonicalizePath homeTmp
        let mHost = debugField out0 "HOME"
        out <- dryrun ["--home", homeTmp, img]
        out `shouldContain` (homeAbs ++ ":/home/ubuntu")
        out `shouldContain` "label=level:s0"
        case mHost of
          Just h -> out `shouldNotContain` (homeAbs ++ ":" ++ h)
          Nothing -> return ()

    it "live $HOME is /home/ubuntu" $ do
      img <- ubuntuImg
      requireImage img
      uid <- hostUid
      unless (uid == "1000") $
        pendingWith $ "host uid is " ++ uid ++ ", not 1000"
      out0 <- dryrun [img]
      unless (debugField out0 "image user" == Just "ubuntu") $
        pendingWith "image user is not ubuntu"
      assertLiveHome "ubuntu" img "/home/ubuntu"

  describe "fedora" $ do
    it "falls back to host user and HOME when passwd has no UID" $ do
      img <- fedoraImg
      requireImage img
      user <- hostUser
      out <- dryrun [img]
      case debugField out "image user" of
        Just "(none)" -> do
          debugField out "user" `shouldBe` Just user
          debugField out "passwd home" `shouldBe` Just "(none)"
          case (debugField out "switch", debugField out "HOME") of
            (Just "none", _) ->
              pendingWith "fedora image has no runuser or sudo"
            (_, Just hosthome) -> do
              assertUserSwitch out user
              out `shouldContain` ("-e=HOME=" ++ hosthome)
              out `shouldNotContain` ("--workdir " ++ hosthome)
              out `shouldContain` "--passwd-entry"
              out `shouldContain` (":" ++ hosthome ++ ":/bin/sh")
            (_, Nothing) ->
              expectationFailure "fedora debug HOME line"
        other ->
          pendingWith $ "image has uid user " ++ fromMaybe "unknown" other

    it "live $HOME is the host home" $ do
      img <- fedoraImg
      requireImage img
      out0 <- dryrun [img]
      case debugField out0 "image user" of
        Just "(none)" ->
          case (debugField out0 "switch", debugField out0 "container home") of
            (Just "none", _) ->
              pendingWith "fedora image has no runuser or sudo"
            (_, Just home) ->
              assertLiveHome "fedora" img home
            (_, Nothing) ->
              expectationFailure "fedora debug container home line"
        other ->
          pendingWith $ "image has uid user " ++ fromMaybe "unknown" other

  describe "sudo" $ do
    it "only writes sudoers when --sudo is given and sudo is present" $
      withGenericImage $ \img -> do
        out <- dryrun [img]
        out `shouldNotContain` "NOPASSWD:ALL"
        case debugField out "sudo" of
          Just "True" -> do
            outSudo <- dryrun ["--sudo", img]
            outSudo `shouldContain` "NOPASSWD:ALL"
          Just "False" -> do
            outSudo <- dryrun ["--sudo", img]
            outSudo `shouldNotContain` "NOPASSWD:ALL"
          other ->
            expectationFailure $
              "debug sudo line for " ++ img ++ " (got: " ++
              show other ++ ")"

  describe "enter" $ do
    it "offers an optional command" $ do
      out <- encapsule ["enter", "--help"]
      out `shouldContain` "[--] CMD"

    it "offers explicit user and root selection" $ do
      out <- encapsule ["enter", "--help"]
      out `shouldContain` "[--root | --user USER]"
      out `shouldContain` "--user USER"
      out `shouldContain` "--root"

  describe "commit" $ do
    it "offers --name" $ do
      out <- encapsule ["commit", "--help"]
      out `shouldContain` "-n,--name NAME"

    it "names the image encapsule-CONTAINER by default" $
      withScratchContainer $ \cname -> do
        out <- encapsule ["commit", "--dryrun", cname]
        out `shouldContain` "podman commit"
        out `shouldContain` ("encapsule-" ++ cname)

    it "applies --name to the encapsule image" $
      withScratchContainer $ \cname -> do
        pid <- getProcessID
        let n = "commitname" ++ show pid
        out <- encapsule ["commit", "--dryrun", "--name", n, cname]
        out `shouldContain` ("encapsule-" ++ n)

    it "applies --name ^ without encapsule- prefix" $
      withScratchContainer $ \cname -> do
        out <- encapsule ["commit", "--dryrun", "--name", "^bare-encap-img", cname]
        out `shouldContain` "bare-encap-img"
        out `shouldNotContain` "encapsule-bare-encap-img"

  describe "live" $ do
    it "runs id -un in the container" $
      withGenericImage $ \img -> do
        requireLive
        pid <- getProcessID
        let name = "^encap-live-" ++ show pid
        out <- encapsule
          ["run", "--no-skel", "--name", name, img, "--", "id", "-un"]
        let names = commandOutputLines out
            ttyWarn = "not a TTY" `isInfixOf` out
        uid <- hostUid
        uimg <- ubuntuImg
        let mUser
              | img == uimg && uid == "1000" = Just "ubuntu"
              | otherwise = Nothing
        case (names, mUser) of
          ([], _)
            | ttyWarn -> pendingWith "not a TTY"
            | otherwise -> expectationFailure "live run produced no command output"
          (ns, Just u) -> ns `shouldContain` [u]
          (ns, Nothing) -> last ns `shouldSatisfy` (not . null)

withTestDir :: (FilePath -> IO a) -> IO a
withTestDir act = do
  d <- mkdtemp "/tmp/encapsule-test-XXXXXX"
  act d `finally` removeDirectoryRecursive d

withScratchContainer :: (String -> IO ()) -> IO ()
withScratchContainer act =
  withGenericImage $ \img -> do
    (code, out, err) <- readProcessWithExitCode "podman"
      ["create", img, "true"] ""
    unless (code == ExitSuccess) $
      pendingWith $ "podman create failed: " ++ err
    case lines out of
      cid:_ | not (null cid) ->
        act cid `finally` do
          _ <- readProcessWithExitCode "podman" ["rm", "-f", cid] ""
          return ()
      _ -> pendingWith "podman create produced no id"

assertLiveHome :: String -> String -> String -> IO ()
assertLiveHome tag img expected = do
  requireLive
  pid <- getProcessID
  let name = "^encap-home-" ++ tag ++ "-" ++ show pid
  out <- encapsuleChecked
    ["run", "--name", name, img, "--",
     "sh", "-c", "printf '%s\\n%s\\n' \"$HOME\" \"$(pwd)\""]
  let got = commandOutputLines out
      ttyWarn = "not a TTY" `isInfixOf` out
  case got of
    []
      | ttyWarn -> pendingWith "not a TTY"
      | otherwise -> expectationFailure "live run produced no command output"
    _ -> do
      got `shouldContain` [expected]
      last got `shouldBe` expected

assertUserSwitch :: String -> String -> Expectation
assertUserSwitch out user =
  case debugField out "switch" of
    Just "runuser" -> do
      out `shouldContain` ("runuser -u " ++ user)
      out `shouldContain` "--user=root"
    Just "sudo" -> do
      out `shouldContain` ("sudo -n --preserve-env -u " ++ user)
      out `shouldContain` "--user=root"
    Just "none" -> pendingWith "image has no runuser or sudo"
    other ->
      expectationFailure $ "debug switch line (got: " ++ show other ++ ")"
