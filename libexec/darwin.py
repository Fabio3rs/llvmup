"""Official Intel Darwin installation plans and validation."""

import contextlib
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
REPO = "https://github.com/llvm/llvm-project.git"
TOOLS = "clang clang++ llvm-ar llvm-ranlib llvm-strip".split()
spec = importlib.util.spec_from_file_location("selection", HERE / "llvmup-selection.py")
selection = importlib.util.module_from_spec(spec)
spec.loader.exec_module(selection)


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def output(*args, **kw):
    return subprocess.check_output(args, text=True, **kw).strip()


def digest(value):
    return hashlib.sha256(
        json.dumps(value, sort_keys=True, separators=(",", ":")).encode()
    ).hexdigest()


def file_hash(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1048576), b""):
            h.update(block)
    return h.hexdigest()


def environment():
    if platform.system() != "Darwin":
        return {"cross": True}
    deploy = os.getenv("MACOSX_DEPLOYMENT_TARGET") or "15.0"
    require(
        re.fullmatch(r"[0-9]+[.][0-9]+(?:[.][0-9]+)?", deploy),
        "Invalid deployment target",
    )
    sdk = output(
        "/bin/bash",
        "-c",
        'source "$1/llvm-functions.sh"; llvm-macos-sdk-root',
        "sdk",
        HERE.parent,
    )
    require(Path(sdk, "usr/include/stdio.h").is_file(), "No usable macOS SDK")
    return dict(
        os=platform.mac_ver()[0],
        xcode=output("xcodebuild", "-version"),
        sdk=output("xcrun", "--sdk", sdk, "--show-sdk-version"),
        sdk_build=output("xcrun", "--sdk", sdk, "--show-sdk-build-version"),
        compiler=output("xcrun", "--sdk", "macosx", "clang", "--version").splitlines()[
            0
        ],
        deployment=deploy,
    )


def finish(plan, policy):
    plan.update(
        schema=4,
        policy=policy,
        environment=environment(),
        recipe={
            p: file_hash(HERE / p)
            for p in (
                "darwin.py",
                "recipes/official.json",
                "recipes/llvm-release-keys.asc",
                "sh/llvmup-engine.sh",
                "llvmup-components.json",
                "llvmup-selection.py",
                "../llvm-build",
            )
        },
    )
    if os.getenv("LLVMUP_RELEASE_KEYS_FILE"):
        plan["trusted_keys"] = file_hash(Path(os.environ["LLVMUP_RELEASE_KEYS_FILE"]))
    plan["plan_hash"] = digest(plan)
    return plan


def settings(profile, components, targets, jobs, links):
    for n in jobs, links:
        require(
            n == "auto" or re.fullmatch("[1-9][0-9]*", n),
            "Expected positive job count or auto",
        )
    require(targets == "X86", "Only X86 is supported for the Intel build")
    if not profile and not components:
        components = "clang,llvm-ar,llvm-ranlib,llvm-strip"
    s = selection.selection(profile, [components], source=True)
    require(
        s["selective"]
        and "clang" in s["components"]
        and s["runtimes"] == ["compiler-rt"],
        "Expected selective clang profile with compiler-rt only",
    )
    return s


def refs(tag):
    ref = "refs/tags/" + tag
    result = output(
        "git", "ls-remote", "--exit-code", REPO, ref, ref + "^{}", timeout=90
    )
    ids = {r: h for h, r in (line.split() for line in result.splitlines())}
    require(
        ref in ids and all(re.fullmatch("[0-9a-f]{40}", h) for h in ids.values()),
        "Invalid LLVM tag identity",
    )
    return ids[ref], ids.get(ref + "^{}", ids[ref])


def source(tag, policy, mode, *args):
    s = settings(*args)
    obj, commit = refs(tag)
    triple = "x86_64-apple-darwin"
    options = dict(
        CMAKE_BUILD_TYPE="Release",
        CMAKE_C_FLAGS_RELEASE="-O2 -DNDEBUG",
        CMAKE_CXX_FLAGS_RELEASE="-O2 -DNDEBUG",
        CMAKE_OSX_ARCHITECTURES="x86_64",
        LLVM_TARGETS_TO_BUILD="X86",
        LLVM_ENABLE_PROJECTS=";".join(s["projects"]),
        LLVM_ENABLE_RUNTIMES="compiler-rt",
        LLVM_DISTRIBUTION_COMPONENTS=";".join(s["targets"] + ["builtins", "runtimes"]),
        DARWIN_osx_ARCHS="x86_64",
        DARWIN_osx_BUILTIN_ARCHS="x86_64",
        LLVM_EXTERNAL_PROJECT_PASSTHROUGH="LLVM_PARALLEL_COMPILE_JOBS;LLVM_PARALLEL_LINK_JOBS;CMAKE_OSX_ARCHITECTURES;CMAKE_OSX_DEPLOYMENT_TARGET;CMAKE_OSX_SYSROOT",
        CMAKE_C_FLAGS="-march=x86-64",
        CMAKE_CXX_FLAGS="-march=x86-64",
    )
    for key in (
        "LLVM_ENABLE_ASSERTIONS LLVM_INCLUDE_TESTS LLVM_INCLUDE_EXAMPLES LLVM_INCLUDE_BENCHMARKS LLVM_INCLUDE_DOCS LLVM_ENABLE_LTO LLVM_ENABLE_ZLIB LLVM_ENABLE_ZSTD LLVM_ENABLE_LIBXML2 LLVM_ENABLE_LIBEDIT LLVM_ENABLE_LIBPFM COMPILER_RT_BUILD_SANITIZERS COMPILER_RT_BUILD_XRAY COMPILER_RT_BUILD_LIBFUZZER COMPILER_RT_BUILD_MEMPROF COMPILER_RT_BUILD_GWP_ASAN COMPILER_RT_BUILD_ORC"
    ).split():
        options[key] = "OFF"
    for family in "IOS MACCATALYST WATCHOS TVOS XROS".split():
        options["COMPILER_RT_ENABLE_" + family] = "OFF"
    p = finish(
        dict(
            provider="official",
            install_kind="source",
            release_tag=tag,
            llvm_version=tag[8:],
            variant=dict(
                profile=s["profile"],
                crt="system",
                cxx_stdlib="libc++",
                default_compiler="clang",
            ),
            source_commit=commit,
            tag_object=obj,
            host=dict(os="macos", arch="x64"),
            default_target=triple,
            supported_targets=[triple],
            selection=s,
            options=options,
        ),
        policy,
    )
    p.update(
        canonical_id="source-" + tag + "-" + p["plan_hash"],
        fallback_reason="no-host-asset" if mode == "auto" else "",
    )
    return p


def prebuilt(policy):
    p = json.load(sys.stdin)
    # GitHub updates download counts on each request.
    for item in p["verification_assets"].values():
        if item:
            for key in list(item):
                if key not in ("name", "id", "browser_download_url", "digest", "size"):
                    del item[key]
    p.update(
        install_kind="prebuilt",
        fallback_reason="",
        selection={"profile": "full", "components": ["*"], "strip": False},
    )
    return finish(p, policy)


def event(phase, state, **data):
    path = os.getenv("LLVMUP_REPORT")
    if path:
        rec = dict(
            phase=phase,
            state=state,
            ns=time.monotonic_ns(),
            utc=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            **data,
        )
        with open(Path(path) / "events.jsonl", "a") as f:
            print(json.dumps(rec), file=f, flush=True)


@contextlib.contextmanager
def phase(name):
    event(name, "start")
    try:
        yield
    except BaseException as exc:
        event(name, "error", code=getattr(exc, "returncode", 1))
        raise
    event(name, "end")


def inventory(root):
    require(root.is_dir() and not root.is_symlink(), "Invalid prefix")
    entries = {}
    hashes = {}
    for path in sorted(root.rglob("*")):
        key = path.relative_to(root).as_posix()
        st = path.lstat()
        require(
            not any(c in key for c in "\r\n")
            and path.name not in (".git", "CMakeCache.txt"),
            "Unsafe cached path",
        )
        if path.is_symlink():
            link = os.readlink(path)
            require(
                not os.path.isabs(link)
                and root.resolve() in path.resolve(strict=True).parents,
                "Invalid link " + key,
            )
            value = link
        elif path.is_file():
            if key == ".llvmup-inventory.json":
                continue
            inode = (st.st_dev, st.st_ino)
            if inode not in hashes:
                hashes[inode] = file_hash(path)
            value = hashes[inode]
        else:
            require(path.is_dir(), "Unexpected file type " + key)
            value = None
        entries[key] = [st.st_mode, value]
    return entries


def native_smoke(root, p):
    tools = (
        TOOLS
        if p["install_kind"] == "prebuilt"
        else ["clang++"] + p["selection"]["components"]
    )
    for t in tools:
        path = root / "bin" / t
        require(os.access(path, os.X_OK), "Missing " + str(path))
        output("lipo", path, "-verify_arch", "x86_64")
        deps = output("otool", "-L", path).splitlines()[1:]
        require(
            not any(
                x in str(deps)
                for x in (
                    "/usr/local/",
                    "/opt/homebrew/",
                    "installing.",
                    "llvmup-txn",
                    str(root),
                )
            ),
            "Private dependency: " + str(deps),
        )
    cc = root / "bin/clang"
    cxx = root / "bin/clang++"
    require(
        "clang version " + p["llvm_version"] in output(cc, "--version"),
        "Wrong Clang version",
    )
    resource = Path(output(cc, "-print-resource-dir")).resolve()
    require(
        root.resolve() in resource.parents
        and (resource / "include/stddef.h").is_file(),
        "Missing resource headers",
    )
    runtime = resource / "lib/darwin/libclang_rt.osx.a"
    output("lipo", runtime, "-verify_arch", "x86_64")
    sdk = os.environ.get("SDKROOT") or output(
        "xcrun", "--sdk", "macosx", "--show-sdk-path"
    )
    with tempfile.TemporaryDirectory() as d:
        src = Path(d) / "check.cpp"
        src.write_text(
            "#include <vector>\nint main(){return std::vector<int>{0}.at(0);}"
        )
        exe = Path(d) / "check"
        args = [
            cxx,
            "-std=c++23",
            "-arch",
            "x86_64",
            "-isysroot",
            sdk,
            "-mmacosx-version-min=" + p["environment"]["deployment"],
            src,
            "-o",
            exe,
        ]
        log = output(*args, "-###", stderr=subprocess.STDOUT)
        require("ld.lld" not in log and '/ld"' in log, "Expected Darwin linker: " + log)
        log += "\n" + output(
            cxx,
            "-isysroot",
            sdk,
            "-v",
            "-E",
            "-x",
            "c++",
            "/dev/null",
            stderr=subprocess.STDOUT,
        )
        if os.getenv("LLVMUP_REPORT"):
            (Path(os.environ["LLVMUP_REPORT"]) / "linker.log").write_text(log)
        output(*args)
        output(exe)


def validate(root, p, seal=False):
    entries = inventory(root)
    marker = root / ".llvmup-inventory.json"
    if not seal:
        require(
            marker.is_file()
            and not marker.is_symlink()
            and json.loads(marker.read_text()) == entries,
            "Cache inventory mismatch",
        )
    m = json.loads((root / ".llvmup-toolchain.json").read_text())
    s = json.loads((root / selection.MARKER).read_text())
    for key, value in dict(
        schema=1,
        id=p["canonical_id"],
        host=p["host"],
        provider="official",
        provider_release=p["release_tag"],
        llvm_version=p["llvm_version"],
        install_kind=p["install_kind"],
        plan_hash=p["plan_hash"],
    ).items():
        require(m.get(key) == value, "Manifest mismatch: " + key)
    require(
        m["verification"]["policy"] == p["policy"]
        and s["schema"] == 1
        and all(s[k] == v for k, v in p["selection"].items()),
        "Selection or verification mismatch",
    )
    require(
        m["origin"] == ("source" if p["install_kind"] == "source" else "managed"),
        "Invalid installation origin",
    )
    for tool in m["tools"].values():
        if isinstance(tool, str) and tool:
            require(
                root.resolve() in (root / tool).resolve(strict=True).parents,
                "Invalid manifest path",
            )
    if p["install_kind"] == "source":
        require(
            m["source_commit"] == p["source_commit"]
            and m["tag_object"] == p["tag_object"],
            "Changed source identity",
        )
    else:
        require(m["asset"] == p["asset"], "Changed asset")
    for t in TOOLS:
        if t in m["tools"]:
            require(m["tools"][t] == "bin/" + t, "Invalid tool mapping")
    native_smoke(root, p)
    if seal:
        with marker.open("x") as f:
            json.dump(entries, f, sort_keys=True)


def signature(repo, p, tmp):
    tag = p["release_tag"]
    git = ["git", "-C", repo]
    for rev, expected in [
        (f"refs/tags/{tag}", p["tag_object"]),
        ("HEAD", p["source_commit"]),
        (f"refs/tags/{tag}^{{commit}}", p["source_commit"]),
    ]:
        require(
            output(*git, "rev-parse", rev) == expected,
            "Source identity changed: " + rev,
        )
    require(not output(*git, "status", "--porcelain"), "Dirty checkout")
    policy = p["policy"]
    v = dict(
        policy=policy,
        scope="git-tag",
        methods=["commit-match"],
        gpg="skipped" if policy == "skip" else "unavailable",
        authenticated_identity=None,
    )
    if policy == "skip":
        return v
    if p["tag_object"] != p["source_commit"] and shutil.which("gpg"):
        home = Path(tempfile.mkdtemp(prefix="llvmup-gpg-"))

        env = dict(os.environ, GNUPGHOME=str(home))
        keys = (
            env.get("LLVMUP_RELEASE_KEYS_FILE")
            or HERE / "recipes/llvm-release-keys.asc"
        )
        try:
            output(
                "gpg", "--batch", "--no-autostart", "--quiet", "--import", keys, env=env
            )
            r = subprocess.run(
                [*git, "-c", "gpg.program=gpg", "verify-tag", "--raw", tag],
                env=env,
                text=True,
                capture_output=True,
            )
        finally:
            shutil.rmtree(home, ignore_errors=True)
        match = re.search(r"\[GNUPG:\] VALIDSIG ([A-F0-9]+)", r.stderr)
        require(
            not re.search(
                r"\[GNUPG:\] (BADSIG|EXPSIG|EXPKEYSIG|REVKEYSIG|NODATA)", r.stderr
            ),
            "Invalid LLVM tag signature",
        )
        if r.returncode == 0 and match and keys:
            v.update(
                gpg="valid",
                authenticated_identity="gpg:" + match[1],
                methods=["commit-match", "gpg"],
            )
            return v
        require(
            not re.search(
                r"\[GNUPG:\] (BADSIG|EXPSIG|EXPKEYSIG|REVKEYSIG|NODATA)", r.stderr
            )
            and ("ERRSIG" not in r.stderr or "NO_PUBKEY" in r.stderr),
            "Invalid LLVM tag signature",
        )
    require(
        policy != "strict",
        "strict source verification requires a signed tag from a trusted LLVM key",
    )
    print(
        "Warning: Git tag unauthenticated. Only the resolved commit was checked.",
        file=sys.stderr,
    )
    return v


def record_cmake(build):
    report = os.getenv("LLVMUP_REPORT")
    if not report:
        return
    for directory in (
        build,
        build / "runtimes/builtins-bins",
        build / "runtimes/runtimes-bins",
    ):
        cache = directory / "CMakeCache.txt"
        if cache.exists():
            lines = [
                line
                for line in cache.read_text().splitlines()
                if line.startswith(
                    (
                        "CMAKE_OSX_",
                        "LLVM_TARGETS_",
                        "LLVM_ENABLE_",
                        "LLVM_PARALLEL_",
                        "COMPILER_RT_ENABLE_",
                        "DARWIN_osx",
                        "LLVM_DISTRIBUTION_",
                        "CMAKE_BUILD_TYPE:",
                    )
                )
            ]
            (Path(report) / (directory.name + "-cache.txt")).write_text(
                "\n".join(lines)
            )
        log = directory / "CMakeFiles/CMakeConfigureLog.yaml"
        if log.exists():
            (Path(report) / (directory.name + "-CMakeConfigureLog.yaml")).write_text(
                log.read_text(errors="replace")[-60000:]
            )


def run_cmake(args, build):
    import collections

    tail = collections.deque(maxlen=60)
    first = None
    try:
        with subprocess.Popen(
            args,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        ) as proc:
            for line in proc.stdout:
                if not first and re.search(r"FAILED:|error:|CMake Error", line):
                    first = line
                tail.append(line)
                print(line, end="", flush=True)
            if proc.wait():
                raise subprocess.CalledProcessError(proc.returncode, args)
    finally:
        if os.getenv("LLVMUP_REPORT"):
            path = Path(os.environ["LLVMUP_REPORT"]) / "ninja-tail.log"
            with path.open("a") as f:
                f.writelines([first or "", *tail])
            record_cmake(build)


def build(dest, jobs, links):
    p = json.load(sys.stdin)
    root = Path(dest)
    require(
        platform.system() == "Darwin" and platform.machine() == "x86_64",
        "Native Intel required",
    )
    require(
        output("sysctl", "-n", "hw.machine") == "x86_64",
        "Native Intel hardware required",
    )
    for key in (
        "CFLAGS",
        "CXXFLAGS",
        "LDFLAGS",
        "CMAKE_PREFIX_PATH",
        "CPATH",
        "CPLUS_INCLUDE_PATH",
        "LIBRARY_PATH",
        "CMAKE_TOOLCHAIN_FILE",
        "CMAKE_C_COMPILER_LAUNCHER",
        "CMAKE_CXX_COMPILER_LAUNCHER",
        "GITHUB_TOKEN",
        "GH_TOKEN",
        "ACTIONS_RUNTIME_TOKEN",
        "ACTIONS_ID_TOKEN_REQUEST_TOKEN",
    ):
        os.environ.pop(key, None)
    if root.exists():
        require(p["policy"] != "strict", "Strict mode needs a fresh installation")
        return validate(root, p)
    require(not root.is_symlink(), "Refusing linked destination")
    cpu = int(output("sysctl", "-n", "hw.logicalcpu"))
    memory = int(output("sysctl", "-n", "hw.memsize"))
    jobs = min(4, cpu, max(1, memory // (3 * 1024**3))) if jobs == "auto" else int(jobs)
    links = 1 if links == "auto" else int(links)
    require(jobs > 0 and links > 0, "Invalid parallelism")
    event(
        "parallelism", "context", jobs=jobs, links=links, cpu=cpu, memory_bytes=memory
    )
    os.environ.update(CMAKE_BUILD_PARALLEL_LEVEL=str(jobs))
    require(
        shutil.disk_usage(root.parent).free > 16 * 1024**3,
        "Source needs at least 16 GiB free including a safety margin",
    )
    with tempfile.TemporaryDirectory(dir=root.parent, prefix=".llvmup-source-") as d:
        tmp = Path(d)
        repo = tmp / p["source_commit"]
        b = tmp / "build"
        stage = tmp / "prefix"
        s = p["selection"]
        with phase("checkout"):
            subprocess.run(
                [
                    "git",
                    "clone",
                    "--depth",
                    "1",
                    "--single-branch",
                    "--filter=blob:none",
                    "--sparse",
                    "--branch",
                    p["release_tag"],
                    REPO,
                    repo,
                ],
                check=True,
            )
            subprocess.run(
                ["git", "-C", repo, "sparse-checkout", "set", *s["checkout"]],
                check=True,
            )
        with phase("verification"):
            v = signature(repo, p, tmp)
        flags = dict(
            p["options"],
            CMAKE_INSTALL_PREFIX=stage,
            CMAKE_C_COMPILER=output("xcrun", "--sdk", "macosx", "--find", "clang"),
            CMAKE_CXX_COMPILER=output("xcrun", "--sdk", "macosx", "--find", "clang++"),
            CMAKE_OSX_SYSROOT=os.getenv("SDKROOT")
            or output("xcrun", "--sdk", "macosx", "--show-sdk-path"),
            CMAKE_OSX_DEPLOYMENT_TARGET=p["environment"]["deployment"],
            LLVM_PARALLEL_COMPILE_JOBS=jobs,
            LLVM_PARALLEL_LINK_JOBS=links,
        )
        with phase("configure"):
            run_cmake(
                [
                    "cmake",
                    "-S",
                    repo / "llvm",
                    "-B",
                    b,
                    "-G",
                    "Ninja",
                    *["-D" + k + "=" + str(val) for k, val in flags.items()],
                ],
                build=b,
            )
            targets = output("ninja", "-C", b, "-t", "targets", "all")
            for target in [
                "distribution",
                "install-distribution",
                "builtins",
                "runtimes",
                *s["targets"],
            ]:
                require(
                    re.search("^" + re.escape(target) + ":", targets, re.M),
                    "Missing Ninja target " + target,
                )
            dry = output("ninja", "-C", b, "-n", "distribution", "install-distribution")
            if os.getenv("LLVMUP_REPORT"):
                (Path(os.environ["LLVMUP_REPORT"]) / "targets.log").write_text(
                    "\n".join(dry.splitlines()[-30:])
                )
            config = (b / "build.ninja").read_text()
            for name in ("builtins", "runtimes"):
                lines = [
                    line
                    for line in config.splitlines()
                    if "COMMAND =" in line
                    and name + "-bins" in line
                    and "DARWIN_osx" in line
                ]
                require(
                    any(
                        all(
                            "-D" + k + "=" + options in line
                            for k, options in flags.items()
                            if k.startswith(("DARWIN_", "COMPILER_RT_ENABLE_"))
                        )
                        for line in lines
                    ),
                    "Missing Darwin restrictions for " + name,
                )
        for label, target in [
            ("build", "distribution"),
            ("install", "install-distribution"),
        ]:
            with phase(label):
                run_cmake(
                    [
                        "cmake",
                        "--build",
                        b,
                        "--target",
                        target,
                        "--parallel",
                        str(jobs),
                    ],
                    build=b,
                )
        for alias, tool in [
            ("clang++", "clang"),
            ("llvm-ranlib", "llvm-ar"),
            ("llvm-strip", "llvm-objcopy"),
        ]:
            link = stage / "bin" / alias
            if (alias == "clang++" or alias in s["components"]) and not link.exists():
                link.symlink_to(tool)
        for project in ("builtins", "runtimes"):
            cache = (
                b / "runtimes" / (project + "-bins") / "CMakeCache.txt"
            ).read_text()
            for k, value in flags.items():
                if k.startswith(("DARWIN_osx", "COMPILER_RT_ENABLE_")):
                    require(
                        re.search("^" + k + r":[^=]+=" + value + "$", cache, re.M),
                        "Unexpected runtime option " + k,
                    )
        selection.finalize(stage, s)
        manifest = dict(
            schema=1,
            id=root.name,
            install_name=root.name,
            origin="source",
            provider="official",
            provider_release=p["release_tag"],
            capabilities=dict(compilers=["clang"], discovered_targets=[]),
            verification=v,
            tools={name: "bin/" + name for name in ["clang++", *s["components"]]},
            **{
                k: p[k]
                for k in (
                    "install_kind",
                    "plan_hash",
                    "llvm_version",
                    "host",
                    "supported_targets",
                    "default_target",
                    "variant",
                    "source_commit",
                    "tag_object",
                )
            },
        )
        (stage / ".llvmup-toolchain.json").write_text(json.dumps(manifest))
        with phase("validation"):
            validate(stage, p, True)
        stage.rename(root)
        try:
            native_smoke(root, p)
        except BaseException:
            root.rename(stage)
            raise


def dispatch(cmd, *args):
    if cmd == "smoke":
        return native_smoke(Path(args[0]), json.load(sys.stdin))
    if cmd == "event":
        return event(*args)
    if cmd == "build":
        return build(*args)
    if cmd in ("seal", "validate"):
        return validate(Path(args[0]), json.load(sys.stdin), cmd == "seal")
    raise ValueError(cmd)


def main(cmd, *args):
    if cmd == "selection":
        return settings(*args)
    if cmd == "plan":
        return source(*args)
    if cmd == "prebuilt":
        return prebuilt(*args)
    return dispatch(cmd, *args)


if __name__ == "__main__":
    try:
        result = main(*sys.argv[1:])
        if result is not None:
            print(json.dumps(result, sort_keys=True))
    except (ValueError, OSError, subprocess.SubprocessError) as exc:
        print("Error:", exc, file=sys.stderr)
        sys.exit(getattr(exc, "returncode", 1))
