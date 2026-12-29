"""Native Intel preflight and isolated consumer."""

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
env = os.environ
OUT = Path(env.get("LLVMUP_REPORT", "intel-report")).absolute()
OUT.mkdir(parents=True, exist_ok=True)
target = env.get("MACOSX_DEPLOYMENT_TARGET") or "15.0"


def save(name, data):
    (OUT / name).write_text(json.dumps(data, indent=2) + "\n")


def check(test, msg):
    if not test:
        raise ValueError(msg)


def run(*args, optional=False, **kwargs):
    r = subprocess.run(
        args, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, **kwargs
    )
    if not optional and r.returncode:
        print(r.stdout[-5000:], flush=True)
        r.check_returncode()
    return r.stdout.strip()


def xcrun(*args):
    return run("xcrun", "--sdk", "macosx", *args)


def sdk():
    path = run(
        "/bin/bash",
        "-c",
        'source "$1/llvm-functions.sh"; llvm-macos-sdk-root',
        "sdk",
        ROOT,
    )
    check(Path(path, "usr/include/stdio.h").is_file(), "No usable macOS SDK")
    return path


def smoke(prefix=None):
    sdkroot = sdk()
    flags = [
        "-DCMAKE_BUILD_TYPE=Release",
        "-DCMAKE_EXPORT_COMPILE_COMMANDS=ON",
        "-DCMAKE_OSX_ARCHITECTURES=x86_64",
        "-DCMAKE_OSX_SYSROOT=" + sdkroot,
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=" + target,
    ]
    tools = {}
    for var, tool in zip(
        ("C_COMPILER", "CXX_COMPILER", "AR", "RANLIB"),
        ("clang", "clang++", "llvm-ar", "llvm-ranlib"),
    ):
        if not prefix and var in ("AR", "RANLIB"):
            continue
        tools[tool] = str(prefix / "bin" / tool) if prefix else xcrun("--find", tool)
        flags.append("-DCMAKE_" + var + "=" + tools[tool])
    if prefix:
        check(
            env["SDKROOT"] == sdkroot
            and env["CC"] == tools["clang"]
            and env["CXX"] == tools["clang++"],
            "Action environment mismatch",
        )
        for name, path in tools.items():
            check(shutil.which(name) == path, "Wrong tool on PATH: " + name)
        check(
            shutil.which("llvm-strip") == str(prefix / "bin/llvm-strip"), "Wrong strip"
        )
        flags.append("-DEXPECT_VERSION=19.1.7")
        ident = env["LLVMUP_ACTIVE_ID"]
        check(run("llvmup", "where", ident) == str(prefix), "Wrong prefix")
        check(
            "19.1.7" in run("llvmup", "run", ident, "--", "clang", "--version"),
            "Wrong clang",
        )
        save(
            "activation.json",
            json.loads(run("llvmup", "env", ident, "--format", "json")),
        )
    with tempfile.TemporaryDirectory(prefix="consumer space ") as tmp:
        b = Path(tmp) / "build"
        with phase("consumer-configure" if prefix else "bootstrap-configure"):
            run("cmake", "-S", HERE, "-B", b, "-G", "Ninja", *flags)
        if prefix:
            shutil.copy2(b / "compile_commands.json", OUT)
        with phase("consumer-build" if prefix else "bootstrap-build"):
            log = run("ninja", "-C", b, "-v")
        (OUT / ("consumer.log" if prefix else "bootstrap.log")).write_text(log)
        for path in tools.values():
            check(path in log, "Missing invocation " + path)
        if prefix:
            check(
                "answer.c" in run(tools["llvm-ar"], "t", b / "libanswer.a"),
                "Wrong archive",
            )
        exe = b / "probe"
        info = run("file", exe)
        check("Mach-O" in info and "x86_64" in info, info)
        run("lipo", exe, "-verify_arch", "x86_64")
        with phase("consumer-execute" if prefix else "bootstrap-execute"):
            check(run(exe) == "42", "Runtime check failed")
        if prefix:
            with phase("consumer-strip"):
                run(prefix / "bin/llvm-strip", "-x", exe)
            check(run(exe) == "42", "Post-strip check failed")
        isolated = shutil.copy2(exe, Path(tmp) / "standalone")
        check(run(isolated, env={"PATH": "/usr/bin:/bin"}) == "42", "Relocation failed")
        deps = run("otool", "-L", exe)
        loads = run("otool", "-l", exe)
        check(
            not any(
                x in deps + loads
                for x in (
                    "/usr/local",
                    "/opt/homebrew",
                    ".llvmup-txn",
                    str(prefix) if prefix else "llvmup-data",
                )
            ),
            "Private runtime dependency",
        )
        check(
            re.search(
                r"(?:minos|version)\s+" + re.escape(target) + r"(?:\.0)?\s", loads
            ),
            "Deployment mismatch",
        )
        save(
            "consumer.json" if prefix else "bootstrap.json",
            dict(file=info, dependencies=deps, loads=loads, result=42, tools=tools),
        )


def doctor():
    inherited = "CC CXX LD CFLAGS CXXFLAGS LDFLAGS CPATH CPLUS_INCLUDE_PATH C_INCLUDE_PATH LIBRARY_PATH CMAKE_PREFIX_PATH CMAKE_TOOLCHAIN_FILE CMAKE_C_COMPILER_LAUNCHER CMAKE_CXX_COMPILER_LAUNCHER PKG_CONFIG_PATH".split()
    info = {
        "inherited": {k: "set" for k in inherited if env.pop(k, None)},
        "runner": env.get("RUNNER_ARCH"),
        "image": env.get("ImageVersion"),
        "label": "macos-15-intel",
        "system": run("uname", "-sm"),
        "os": run("sw_vers"),
        "target": target,
        "tools": {},
    }
    try:
        for key in ["hw.machine", "hw.logicalcpu", "hw.memsize"]:
            info[key] = run("sysctl", "-n", key)
        info["translated"] = run(
            "sysctl", "-n", "sysctl.proc_translated", optional=True
        )
        check(
            info["system"] == "Darwin x86_64"
            and info["hw.machine"] == "x86_64"
            and info["translated"] != "1"
            and info["runner"] in (None, "X64"),
            "Native Intel required",
        )
        for (
            name
        ) in "/bin/bash git jq python3 cmake ninja tar xz zstd shasum gh gpg file lipo otool xcrun".split():
            path = shutil.which(name)
            if not path:
                check(
                    name in ("xz", "gh", "gpg", "zstd"), "Provide " + name + " on PATH"
                )
                continue
            if name in ("lipo", "otool"):
                info["tools"][name] = [
                    xcrun("--find", name),
                    run("xcodebuild", "-version"),
                ]
                continue
            info["tools"][name] = [
                path,
                run(
                    path,
                    "-v" if name == "shasum" else "--version",
                    optional=True,
                )[:180],
            ]
        info["developer"] = run("xcode-select", "-p")
        info["xcode"] = run("xcodebuild", "-version")
        info["sdk"] = sdk()
        check(re.fullmatch(r"[0-9]+[.][0-9]+", target), "Invalid deployment target")
        check("<" not in info["sdk"] and "\n" not in info["sdk"], "Unexpected SDK path")
        info["sdk_version"] = xcrun("--show-sdk-version")
        info["bootstrap"] = {t: xcrun("--find", t) for t in ("clang", "clang++", "ld")}
        info["volumes"] = [
            run("df", "-Pk", path) for path in (Path.home(), tempfile.gettempdir(), OUT)
        ]
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            (t / "a").write_text("ok")
            (t / "link").symlink_to("a")
            (t / "out").mkdir()
            run("tar", "-cJf", "test.tar.xz", "a", "link", cwd=t)
            run("tar", "-xf", "test.tar.xz", "-C", "out", cwd=t)
            check(
                (t / "out/link").is_symlink() and (t / "out/link").read_text() == "ok",
                "tar.xz failed",
            )
        smoke()
        if env.get("GITHUB_ENV"):
            with open(env["GITHUB_ENV"], "a") as f:
                for key in inherited:
                    print(key + "=", file=f)
                print("MACOSX_DEPLOYMENT_TARGET=" + target, file=f)
    finally:
        print(json.dumps(info, indent=2))
        save("doctor.json", info)


sys.path.insert(0, str(ROOT / "libexec"))
from darwin import event, phase

PIN = "cd708029e0b2869e80abe31ddb175f7c35361f90"
ASSET = "LLVM-19.1.7-macOS-X64.tar.xz"


def prepare():
    src = env["SCENARIO"] != "prebuilt"
    check(
        shutil.disk_usage(Path.home()).free > (18 if src else 12) * 1024**3,
        "Insufficient free space, use a larger runner",
    )
    if env["SCENARIO"] == "fallback":
        release = json.loads(
            run("gh", "api", "repos/llvm/llvm-project/releases/tags/llvmorg-19.1.7")
        )
        names = {ASSET, ASSET + ".jsonl"}
        removed = [a for a in release["assets"] if a["name"] in names]
        check(
            len(removed) == 2 and {a["name"] for a in removed} == names,
            "Unexpected upstream assets",
        )
        save("removed.json", removed)
        release["assets"] = [a for a in release["assets"] if a not in removed]
        (Path(env["RUNNER_TEMP"]) / "without-x64.json").write_text(json.dumps(release))
    check(shutil.which("zstd"), "Provide zstd for cache reproducibility")
    if src:
        from darwin import refs

        check(refs("llvmorg-19.1.7")[1] == PIN, "Unexpected upstream tag")
    event("sample", "progress", free=shutil.disk_usage(Path.home()).free)
    event("total", "start")


def consume():
    event("save", "end")
    warm = bool(env["EXPECTED"])
    check(env["CACHE"] == ("hit" if warm else "miss"), "Unexpected cache result")
    check(not warm or env["HASH"] == env["EXPECTED"], "Fingerprint changed")
    src = env["SCENARIO"] != "prebuilt"
    check(env["KIND"] == ("source" if src else "prebuilt"), "Unexpected origin")
    check(
        env["REASON"] == ("no-host-asset" if env["SCENARIO"] == "fallback" else ""),
        "Unexpected fallback",
    )
    p = json.loads((OUT / "plan.json").read_text())
    check(
        env["COMMIT"] == PIN if src else p["asset"]["name"] == ASSET,
        "Unexpected upstream identity",
    )
    prefix = Path(env["PREFIX"])
    save(
        "result.json",
        dict(
            cache=env["CACHE"],
            verification=env["VERIFICATION"],
            size=int(run("du", "-sk", prefix).split()[0]) * 1024,
        ),
    )
    with phase("consumer"):
        smoke(prefix)
    event("total", "end")


def summary():
    events = OUT / "events.jsonl"
    rows = (
        [json.loads(line) for line in events.read_text().splitlines()]
        if events.exists()
        else []
    )
    times = {
        k: None
        for k in "resolution restore acquisition verification extraction checkout configure build install validation activation save consumer total".split()
    }
    start = {}
    counters = {}
    for r in rows:
        k = r["phase"]
        if r["state"] == "start":
            start[k] = r["ns"]
            counters[k] = counters.get(k, 0) + 1
        elif k in start and r["state"] == "end":
            times[k] = (r["ns"] - start[k]) / 1e9

    def read(name):
        path = OUT / (name + ".json")
        return json.loads(path.read_text()) if path.exists() else {}

    plan = read("plan")
    info = read("doctor")
    ready = (start["save"] - start["total"]) / 1e9 if "save" in start else None
    if env["EXPECTED"]:
        times["save"] = None
    result = dict(
        schema=1,
        scenario=env["SCENARIO"],
        warm=bool(env["EXPECTED"]),
        sha=env["GITHUB_SHA"],
        runner=env["RUNNER_NAME"],
        sdk=info.get("sdk_version"),
        xcode=info.get("xcode"),
        environment=plan.get("environment"),
        plan_hash=plan.get("plan_hash"),
        asset=plan.get("asset"),
        commit=plan.get("source_commit"),
        origin=plan.get("install_kind"),
        policy=plan.get("policy"),
        compressed_bytes=None,
        ready=ready,
        seconds=times,
        counters=counters,
        last=rows[-1] if rows else None,
        free_min=min([r["free"] for r in rows if "free" in r] or [None]),
        **read("result")
    )
    archive = OUT / "archive-bytes.txt"
    result["archive_bytes"] = int(archive.read_text()) if archive.exists() else None
    result["memory_peak_sampled"] = max(
        [r["active_wired_compressed"] for r in rows if "active_wired_compressed" in r]
        or [None]
    )
    result["memory_method"] = (
        "Host active, wired and compressed pages from vm_stat at installation boundaries and 60 s intervals"
    )
    result["image"] = info.get("image")
    result["hardware"] = {k: v for k, v in info.items() if k.startswith("hw.")}
    result["execution"] = [r for r in rows if r["phase"] == "parallelism"]
    save("summary.json", result)
    print(json.dumps(result))


if __name__ == "__main__":
    os.environ.setdefault("LLVMUP_REPORT", str(OUT))
    if sys.argv[1] == "smoke":
        smoke(Path(sys.argv[2]))
    else:
        {"doctor": doctor, "prepare": prepare, "consume": consume, "summary": summary}[
            sys.argv[1]
        ]()
