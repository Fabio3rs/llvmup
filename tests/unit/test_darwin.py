"""Offline regression tests for the installed Unix CLI and the Intel lab."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "libexec"))
sys.path.insert(0, str(ROOT / "tests/integration/darwin"))
import darwin
import report

TAG = "llvmorg-19.1.7"
X64 = "LLVM-19.1.7-macOS-X64.tar.xz"
ARM = X64.replace("X64", "ARM64")


def release(tag=TAG, *assets):
    return dict(
        tag_name=tag,
        assets=[
            dict(name=n, id=i, browser_download_url="https://example.invalid/" + n)
            for i, n in enumerate(assets)
        ],
    )


class Darwin(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="test intel ")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.bin = self.home / "bin"
        self.file = self.home / "catalog.json"
        self.sdk = self.home / "SDK root"
        self.sdk.mkdir()
        self.env = dict(
            os.environ,
            HOME=str(self.home),
            LLVM_HOME=str(self.home / "data"),
            LLVMUP_IGNORE_CONFIG="1",
            LLVMUP_DISABLE_AUTOACTIVATE="1",
            LLVMUP_PREFIX=str(self.home),
            LLVMUP_OFFICIAL_RELEASES_FILE=str(self.file),
            PATH=str(self.bin) + os.pathsep + os.environ["PATH"],
        )
        for name in (
            "LLVM_TOOLCHAINS_DIR",
            "LLVMUP_INSTALL_DIR",
            "LLVM_TEST_MODE",
            "SDKROOT",
            "LLVMUP_RELEASES_FILE",
        ):
            self.env.pop(name, None)
        subprocess.run(
            [ROOT / "install.sh", "--ci", "--quiet"],
            cwd=self.home,
            env=self.env,
            check=True,
        )
        self.file.write_text(
            json.dumps(
                [release(TAG, ARM, X64 + ".jsonl", X64, "LLVM-19.1.7-Linux-X64.tar.xz")]
            )
        )
        self.script(
            "git",
            """echo "$*" >>git.calls
[ "$1" = ls-remote ] || exit 13
printf '%s\\trefs/tags/llvmorg-19.1.7\\n%s\\trefs/tags/llvmorg-19.1.7^{}\\n' """
            + "1" * 40
            + " "
            + "2" * 40,
        )
        self.script("cmake", "touch configured; exit 22")
        self.script("curl", "touch downloaded; exit 23")
        self.script(
            "uname",
            'case "$1" in -s) echo Darwin;; -m) echo x86_64;; *) echo Darwin;; esac',
        )
        self.script("xcrun", f'echo "{self.sdk}"')
        (self.home / ".llvmup-config").write_text("[profile]\ntype = full\n")

    def script(self, name, text):
        path = self.bin / name
        path.write_text("#!/bin/sh\n" + text + "\n")
        path.chmod(0o755)

    def cli(self, *args, fail=False):
        r = subprocess.run(
            [os.getenv("TEST_BASH", "/bin/bash"), self.bin / "llvmup", *args],
            env=self.env,
            cwd=self.home,
            capture_output=True,
            text=True,
            timeout=20,
        )
        self.assertEqual(r.returncode != 0, fail, (args, r.stdout, r.stderr))
        return r.stderr if fail else r.stdout

    def plan(self, *args):
        return json.loads(self.cli("resolve", *args, "--format", "plan"))

    def test_assets(self):
        for arch in ("X64", "x64", "x86_64", "amd64"):
            self.assertEqual(
                self.plan("official@19", "--arch", arch, "--fallback-to-source")[
                    "asset"
                ]["name"],
                X64,
            )
        self.assertEqual(
            self.plan("official@19", "--arch", "arm64")["asset"]["name"], ARM
        )
        self.assertFalse((self.home / "git.calls").exists())
        legacy = "clang+llvm-19.1.7-x86_64-apple-darwin.tar.xz"
        self.file.write_text(json.dumps(release(TAG, legacy)))
        self.assertEqual(self.plan("official@19")["asset"]["name"], legacy)

    def test_newest_vs_compatible(self):
        self.file.write_text(
            json.dumps(
                [
                    release(TAG, ARM, X64 + ".jsonl"),
                    release("llvmorg-19.1.6", X64.replace(".7-", ".6-")),
                ]
            )
        )
        self.assertIn(
            "--fallback-to-source", self.cli("install", "official@19.1.7", fail=True)
        )
        self.assertEqual(self.plan("official@19")["llvm_version"], "19.1.6")
        p = self.plan("official@~19.1", "--fallback-to-source")
        self.assertEqual(p["fallback_reason"], "no-host-asset")
        self.assertEqual(p["tag_object"], "1" * 40)
        self.assertEqual(p["source_commit"], "2" * 40)
        self.assertNotIn("asset", p)
        self.assertEqual(p["release_tag"], TAG)
        q = self.plan(
            "official@19",
            "--from-source",
            "--source-components",
            "llvm-strip,llvm-ranlib,llvm-ar,clang",
        )
        self.assertEqual(q["plan_hash"], p["plan_hash"])
        self.assertEqual(q["fallback_reason"], "")
        self.assertNotEqual(
            self.plan("official@19", "--from-source", "--verify", "strict")[
                "plan_hash"
            ],
            q["plan_hash"],
        )
        self.assertFalse((self.home / "configured").exists())

    def test_fail_closed(self):
        for args in [
            ("official@18",),
            ("official@bogus",),
            ("official@18", "--release", TAG),
            ("winlibs@19",),
            ("official@19", "--platform", "linux"),
            ("official@19", "--source-profile", "full"),
            ("official@19", "--source-targets", "all"),
            ("official@19", "--source-jobs", "-1"),
            ("official@19", "--profile", "minimal"),
            ("official@19", "--from-source"),
            ("official@19", "--target", "wrong"),
        ]:
            self.cli("install", "--fallback-to-source", *args, fail=True)
        self.env["LLVMUP_ASSET_FORMATS"] = "zip"
        self.assertIn(
            "extractor",
            self.cli("install", "--fallback-to-source", "official@19", fail=True),
        )
        self.env.pop("LLVMUP_ASSET_FORMATS")
        for payload in ("[]", "{", '[{"tag_name":"llvmorg-19.1.7"}]'):
            self.file.write_text(payload)
            self.cli("resolve", "--fallback-to-source", "official@19", fail=True)
        self.env.pop("LLVMUP_OFFICIAL_RELEASES_FILE")
        for status in ("403", "429", "500"):
            self.script(
                "curl",
                f"""while [ "$1" != -D ]; do shift; done
echo 'HTTP/2 {status}' > "$2"; exit 22""",
            )
            self.assertIn(
                "Could not query",
                self.cli("resolve", "--fallback-to-source", "official@19", fail=True),
            )
        self.env["LLVMUP_MAX_RELEASE_PAGES"] = "1"
        self.script(
            "curl",
            '''while [ "$1" != -D ]; do shift; done
echo 'link: <https://api.github.com/next>; rel="next"' > "$2"; echo '[]' > "$4"''',
        )
        self.assertIn(
            "pagination",
            self.cli("resolve", "--fallback-to-source", "official@19", fail=True),
        )
        for f in ("git.calls", "configured", "downloaded"):
            self.assertFalse((self.home / f).exists())

    def test_installed_fixture(self):
        self.env.update(
            RUNNER_TEMP=str(self.home),
            LLVMUP_ALLOW_FILE_URLS="1",
            LLVM_CONFIG_NAME="other",
        )
        subprocess.run(
            [sys.executable, ROOT / "tests/integration/action_fixture.py"],
            env=self.env,
            check=True,
        )
        self.script("curl", 'exec /usr/bin/curl "$@"')
        fixture = json.loads((self.home / "llvmup-action-releases.json").read_text())
        a = fixture[0]["assets"][0]
        a["name"] = X64
        self.file.write_text(json.dumps(fixture))
        self.env["LLVMUP_EXPECTED_PLAN_HASH"] = "wrong"
        self.assertIn(
            "plan changed",
            self.cli("install", "official@20", "--fallback-to-source", fail=True),
        )
        self.env.pop("LLVMUP_EXPECTED_PLAN_HASH")
        self.cli("install", "official@20", "--fallback-to-source", "--verbose")
        tag = fixture[0]["tag_name"]
        delta = json.loads(self.cli("env", tag, "--format", "json"))
        self.assertEqual(delta["set"]["SDKROOT"], str(self.sdk))
        self.assertNotIn("LD", delta["set"])
        self.assertIn("20.1.8", self.cli("run", tag, "--", "clang", "--version"))
        self.assertTrue(Path(self.cli("where", tag).strip()).is_dir())
        self.assertFalse((self.home / "git.calls").exists())

    def test_inventory(self):
        root = self.home / "prefix"
        root.mkdir()
        (root / "tool").write_text("ok")
        (root / "alias").symlink_to("tool")
        old = darwin.inventory(root)
        dest = root.rename(self.home / "new")
        self.assertEqual(darwin.inventory(dest), old)
        (dest / "tool").write_text("no")
        self.assertNotEqual(darwin.inventory(dest), old)
        (dest / "tool").unlink()
        with self.assertRaises(OSError):
            darwin.inventory(dest)
        (dest / "tool").symlink_to("../catalog.json")
        with self.assertRaises(ValueError):
            darwin.inventory(dest)

    def test_tag_verification(self):
        repo = self.home / "git"

        def git(*args):
            return darwin.output(
                "git",
                "-C",
                repo,
                "-c",
                "commit.gpgsign=false",
                "-c",
                "tag.gpgSign=false",
                *args,
            )

        repo.mkdir()
        git("init", "-q")
        git(
            "-c",
            "user.name=test",
            "-c",
            "user.email=test@example.org",
            "commit",
            "--allow-empty",
            "-m",
            "a",
        )
        for tag, flags in [("light", []), ("annotated", ["-a", "-m", "test"])]:
            git(
                "-c",
                "user.name=test",
                "-c",
                "user.email=test@example.org",
                "tag",
                *flags,
                tag,
            )
            with patch.object(darwin, "REPO", str(repo)):
                obj, commit = darwin.refs(tag)
            self.assertEqual(commit, git("rev-parse", "HEAD"))
            p = dict(
                release_tag=tag, tag_object=obj, source_commit=commit, policy="warn"
            )
            with tempfile.TemporaryDirectory() as tmp:
                self.assertIsNone(
                    darwin.signature(repo, p, tmp)["authenticated_identity"]
                )
            with self.assertRaises(ValueError), tempfile.TemporaryDirectory() as tmp:
                darwin.signature(repo, dict(p, policy="strict"), tmp)
            with self.assertRaises(ValueError):
                darwin.signature(
                    repo, dict(p, policy="skip", source_commit="0" * 40), self.home
                )
            self.assertEqual(
                darwin.signature(repo, dict(p, policy="skip"), self.home)["gpg"],
                "skipped",
            )

    def test_legacy_builder_warnings(self):
        self.env.update(
            LLVM_SOURCES_DIR=str(self.home / "src"),
            LLVM_CONFIG_CMAKE_FLAGS="-DPOISON=ON",
            LLVM_CONFIG_PROFILE="bogus",
        )
        src = self.home / "src" / TAG
        src.mkdir(parents=True)
        self.script(
            "git",
            """case "$1" in
ls-remote) printf '1234\\trefs/tags/llvmorg-19.1.7\\n' ;;
*) exit 1;;
esac""",
        )
        self.script("cmake", 'printf "%s\\n" "$@" > cmake.log; exit 17')
        for policy, rc in (("1", 1), ("0", 17)):
            r = subprocess.run(
                [
                    os.getenv("TEST_BASH", "/bin/bash"),
                    self.bin / "llvm-build",
                    TAG,
                    "--profile",
                    "minimal",
                ],
                cwd=self.home,
                env=dict(self.env, LLVMUP_REQUIRE_VERIFY=policy),
                capture_output=True,
                text=True,
            )
            self.assertEqual(r.returncode, rc, (r.stdout, r.stderr))
            self.assertTrue(src.is_dir())
            self.assertNotIn("command not found", r.stderr)
            self.assertIn("Warning:", r.stderr)
        self.assertNotIn("POISON", (self.home / "cmake.log").read_text())

    def test_builder_errors(self):
        import io

        repo = self.home / "repo"
        repo.mkdir()

        def git(*args):
            return darwin.output(
                "git",
                "-C",
                repo,
                "-c",
                "commit.gpgsign=false",
                "-c",
                "tag.gpgSign=false",
                "-c",
                "user.name=test",
                "-c",
                "user.email=test@example.org",
                *args,
            )

        git("init", "-q")
        git("commit", "--allow-empty", "-m", "test")
        git("tag", TAG)
        self.script("xcrun", "echo /apple/clang")
        self.script(
            "sysctl",
            'case "$2" in hw.machine) echo x86_64;;hw.logicalcpu) echo 4;;*) echo 15032385536;; esac',
        )
        self.script(
            "ninja",
            """for target in distribution install-distribution clang clang-resource-headers llvm-ar llvm-ranlib llvm-strip llvm-objcopy builtins runtimes; do echo "$target: phony"; done""",
        )
        self.script(
            "cmake",
            """echo "$@" >> "$TRACE"
if [ "$1" = -S ]; then
  [ "$FAIL" != configure ] || exit 17
  mkdir -p "$4"
  echo "COMMAND = builtins-bins runtimes-bins $*" > "$4/build.ninja"
elif [ "$4" = "$FAIL" ]; then exit 18; fi""",
        )
        git_real = shutil.which("git")
        self.script("git", f'exec "{git_real}" "$@"')
        with patch.object(
            darwin.shutil,
            "disk_usage",
            return_value=type("Space", (), {"free": 100 * 1024**3}),
        ), patch.object(darwin, "REPO", str(repo)), patch.object(
            darwin.platform, "system", return_value="Darwin"
        ), patch.object(
            darwin.platform, "machine", return_value="x86_64"
        ), patch.object(
            darwin, "environment", return_value={"deployment": "15.0"}
        ), patch.dict(
            os.environ, PATH=self.env["PATH"], TRACE=str(self.home / "trace")
        ):
            p = darwin.source(TAG, "warn", "auto", "", "", "X86", "auto", "auto")
            for failure, code in (
                ("configure", 17),
                ("distribution", 18),
                ("install-distribution", 18),
            ):
                with patch.dict(os.environ, FAIL=failure), patch.object(
                    sys, "stdin", io.StringIO(json.dumps(p))
                ), self.assertRaises(subprocess.CalledProcessError) as err:
                    darwin.build(self.home / "prefix", "auto", "auto")
                self.assertEqual(err.exception.returncode, code)
                self.assertFalse((self.home / "prefix").exists())
                self.assertFalse(list(self.home.glob(".llvmup-source-*")))
            log = (self.home / "trace").read_text()
            self.assertIn("-DLLVM_PARALLEL_LINK_JOBS=1", log)
            self.assertNotIn("native", log)
            self.assertIn("-DLLVM_ENABLE_PROJECTS=clang", log)

    def test_signature_invalid(self):
        from unittest.mock import Mock

        def fake(*args, **kwargs):
            return (
                "1" * 40
                if "rev-parse" in args and args[-1] == "refs/tags/" + TAG
                else ("2" * 40 if "rev-parse" in args else "")
            )

        with patch.object(darwin, "output", side_effect=fake), patch.object(
            darwin.shutil, "which", return_value="gpg"
        ), patch.object(
            darwin.subprocess,
            "run",
            return_value=Mock(returncode=1, stderr="[GNUPG:] BADSIG invalid"),
        ), self.assertRaisesRegex(
            ValueError, "Invalid LLVM"
        ):
            darwin.signature(
                self.home,
                dict(
                    release_tag=TAG,
                    policy="warn",
                    source_commit="2" * 40,
                    tag_object="1" * 40,
                ),
                self.home,
            )

    def test_cache_contract(self):
        import importlib

        with patch.dict(
            os.environ,
            LLVM_HOME=str(self.home),
            LLVM_TOOLCHAINS_DIR=str(self.home / "tc"),
            GITHUB_OUTPUT=str(self.home / "output"),
            HIT="",
            MATCHED="",
        ):
            import intel_action

            adapter = importlib.reload(intel_action)
            data = dict(
                cache=True,
                required=True,
                key="expected",
                args=[],
                plan=dict(canonical_id="id", install_kind="source", plan_hash="hash"),
            )
            adapter.state.write_text(json.dumps(data))
            with patch.object(adapter, "watched") as install, patch.object(
                adapter, "validate"
            ) as validate:
                for hit, matched in [
                    ("", ""),
                    ("false", ""),
                    ("false", "prefix"),
                    ("true", "other"),
                ]:
                    with patch.dict(
                        os.environ, HIT=hit, MATCHED=matched
                    ), self.assertRaises(ValueError):
                        adapter.install()
                with patch.dict(os.environ, HIT="true", MATCHED="expected"):
                    adapter.install()
                    validate.assert_called_once()
                    validate.side_effect = ValueError("corrupt")
                    with self.assertRaisesRegex(ValueError, "corrupt"):
                        adapter.install()
                install.assert_not_called()
                adapter.state.write_text(
                    json.dumps(dict(data, required=False, cache=False))
                )
                adapter.install()
                install.assert_called_once()
                self.assertIn("cache-status=off", (self.home / "output").read_text())

    def test_immutable_metadata(self):
        p = self.plan("official@19")
        data = json.loads(self.file.read_text())
        data[0]["assets"][1]["download_count"] = 999
        self.file.write_text(json.dumps(data))
        self.assertEqual(p["plan_hash"], self.plan("official@19")["plan_hash"])
        data[0]["assets"][2]["id"] = 42
        self.file.write_text(json.dumps(data))
        self.assertNotEqual(p["plan_hash"], self.plan("official@19")["plan_hash"])
        self.assertNotEqual(
            darwin.finish({"sdk": "15.5"}, "warn")["plan_hash"],
            darwin.finish({"sdk": "15.6"}, "warn")["plan_hash"],
        )

    def test_report(self):
        cold = dict(
            scenario="prebuilt",
            sha="a",
            warm=False,
            cache="miss",
            origin="prebuilt",
            counters={"installation": 1, "acquisition": 1},
            plan_hash="b",
            ready=6,
            seconds={"total": 7},
            sdk="15.5",
            xcode="16",
            environment={},
            runner="a",
        )
        warm = dict(cold, warm=True, cache="hit", counters={}, runner="b", ready=3)
        rows = {"prebuilt-cold": cold, "prebuilt-warm": warm}
        self.assertEqual(
            report.assess("prebuilt", rows, "a")[0]["prebuilt"]["ratio"], 2
        )
        for bad in (
            dict(counters={"build": 1}),
            dict(ready=None),
            dict(sdk="16"),
            dict(runner="a"),
        ):
            rows["prebuilt-warm"] = dict(warm, **bad)
            self.assertTrue(report.assess("prebuilt", rows, "a")[1])


if __name__ == "__main__":
    unittest.main()
