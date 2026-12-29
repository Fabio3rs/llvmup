"""Composite Action adapter. The installed CLI owns selection and installation."""

import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import time

from darwin import event, output, phase, require, validate

env = os.environ
state = Path(env["LLVM_HOME"]) / "intel.json"


def put(key, value, file="GITHUB_OUTPUT"):
    require(not re.search(r"[\r\n]", value), "Multiline output")
    with open(env[file], "a") as f:
        print(key + "=" + value, file=f)


def arg(k):
    return env["INPUT_" + k.upper().replace("-", "_")]


def plan():
    require(
        arg("strip") == "false" and arg("verbose") in ("true", "false"),
        "Invalid strip or verbose",
    )
    require(
        arg("compiler") in ("", "clang") and not arg("crt"),
        "Unsupported compiler or CRT",
    )
    mode = arg("install-mode")
    args = ["official@" + (arg("version") or "latest")]
    if mode != "prebuilt":
        args.append("--from-source" if mode == "source" else "--fallback-to-source")
        for k in (
            "source-profile",
            "source-components",
            "source-targets",
            "source-jobs",
            "source-link-jobs",
        ):
            if arg(k):
                args.extend(["--" + k, arg(k)])
    for k in ("profile", "release", "target", "verify", "extractor"):
        if arg(k):
            args.extend(["--" + k, arg(k)])
    for c in arg("components").replace(",", " ").split():
        args.extend(["--component", c])
    if arg("verbose") == "true":
        args.append("--verbose")
    with phase("resolution"):
        p = json.loads(output("llvmup", "resolve", *args, "--format", "plan"))
    if os.getenv("LLVMUP_REPORT"):
        print(
            "Plan",
            p["plan_hash"],
            p["install_kind"],
            p["release_tag"],
            p.get("source_commit") or p["asset"]["name"],
            flush=True,
        )
    key = "-".join(
        [
            "llvmup-v4-macos-x64",
            p["install_kind"],
            arg("cache-namespace"),
            p["plan_hash"],
        ]
    )
    cache = arg("cache") == "true" and arg("verify") != "strict"
    tc = (
        Path.home() / ".cache/llvmup-ci" / key if cache else state.parent / "toolchains"
    )
    root = tc / p["canonical_id"]
    require(
        not root.exists()
        and not root.is_symlink()
        and not tc.is_symlink()
        and (not cache or not tc.exists()),
        "Intel cache destination already exists",
    )
    require(
        not cache or not tc.parent.is_symlink(), "Refusing redirected cache directory"
    )
    put("LLVM_TOOLCHAINS_DIR", str(tc), "GITHUB_ENV")
    state.parent.mkdir(parents=True, exist_ok=True)
    state.write_text(
        json.dumps(
            dict(
                plan=p,
                key=key,
                args=args,
                cache=cache,
                required=arg("require-cache-hit") == "true",
            )
        )
    )
    for k, v in {
        "key": key,
        "cache": str(cache).lower(),
        "toolchain-id": root.name,
        "release": p["release_tag"],
        "llvm-version": p["llvm_version"],
        "provider": "official",
        "install-kind": p["install_kind"],
        "fallback-reason": p["fallback_reason"],
        "plan-hash": p["plan_hash"],
        "source-commit": p.get("source_commit", ""),
    }.items():
        put(k, v)
    if env.get("LLVMUP_REPORT"):
        (Path(env["LLVMUP_REPORT"]) / "plan.json").write_text(
            json.dumps(
                {k: v for k, v in p.items() if k != "verification_assets"}, indent=2
            )
        )
    event("restore", "start")


def sample():
    free = min(
        shutil.disk_usage(path).free
        for path in (state.parent, Path.home(), env["RUNNER_TEMP"])
    )
    memory = output("vm_stat")
    pages = {
        line.split(":")[0]: int(line.split(":")[1].strip(" ."))
        for line in memory.splitlines()
        if ":" in line and line.split(":")[1].strip(" .").isdigit()
    }
    page_size = int(output("sysctl", "-n", "hw.pagesize"))
    used = (
        sum(
            pages.get(k, 0)
            for k in (
                "Pages active",
                "Pages wired down",
                "Pages occupied by compressor",
            )
        )
        * page_size
    )
    event("sample", "progress", free=free, active_wired_compressed=used)
    return free


def watched(args):
    start = time.monotonic()
    proc = subprocess.Popen(args, start_new_session=True)
    try:
        while True:
            try:
                rc = proc.wait(timeout=60)
                if rc:
                    raise subprocess.CalledProcessError(rc, args)
                return
            except subprocess.TimeoutExpired:
                free = sample()
                print(
                    "Installation elapsed",
                    int(time.monotonic() - start),
                    "seconds, free bytes",
                    free,
                    flush=True,
                )
                require(
                    free > 2 * 1024**3, "Insufficient disk margin, use a larger runner"
                )
                require(
                    time.monotonic() - start < 315 * 60, "Installation watchdog expired"
                )
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGTERM)
            try:
                proc.wait(timeout=20)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)


def install():
    event("restore", "end")
    data = json.loads(state.read_text())
    p = data["plan"]
    root = Path(env["LLVM_TOOLCHAINS_DIR"]) / p["canonical_id"]
    if env.get("LLVMUP_REPORT"):
        sample()
    hit = env["HIT"] == "true"
    require(
        (hit and env["MATCHED"] == data["key"]) or (not hit and not env["MATCHED"]),
        "Partial cache match",
    )
    if hit:
        require(data["cache"] and not root.parent.is_symlink(), "Unexpected cache")
        with phase("validation"):
            validate(root, p)
    else:
        require(not data["required"], "Required exact cache entry unavailable")
        require(
            not root.exists() and not root.is_symlink(), "Unexpected local installation"
        )
        env["LLVMUP_EXPECTED_PLAN_HASH"] = p["plan_hash"]
        if p["install_kind"] == "prebuilt":
            a = p["asset"]
            env["LLVMUP_EXPECTED_ASSET_JSON"] = json.dumps(
                dict(
                    canonical_id=p["canonical_id"],
                    release=p["release_tag"],
                    asset_name=a["name"],
                    asset_id=a["id"],
                    asset_digest=a["digest"],
                )
            )
        with phase("installation"):
            watched(["llvmup", "install", *data["args"], "--no-cache"])
        if p["install_kind"] == "prebuilt" and (
            data["cache"] or not p["asset"]["url"].startswith("file:")
        ):
            with phase("validation"):
                validate(root, p, True)
    if env.get("LLVMUP_REPORT"):
        sample()
    put("cache-hit", str(hit).lower())
    put("cache-status", "hit" if hit else ("miss" if data["cache"] else "off"))
    event("activation", "start")


if __name__ == "__main__":
    env["LLVMUP_IGNORE_CONFIG"] = "1"
    for (
        name
    ) in "CC CXX LD CFLAGS CXXFLAGS LDFLAGS CPATH CPLUS_INCLUDE_PATH C_INCLUDE_PATH LIBRARY_PATH CMAKE_PREFIX_PATH CMAKE_TOOLCHAIN_FILE CMAKE_C_COMPILER_LAUNCHER CMAKE_CXX_COMPILER_LAUNCHER PKG_CONFIG_PATH".split():
        env.pop(name, None)
    try:
        {"plan": plan, "install": install}[sys.argv[1]]()
    except subprocess.CalledProcessError as exc:
        print("Command failed with exit code", exc.returncode, file=sys.stderr)
        sys.exit(exc.returncode)
