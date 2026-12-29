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
import stat
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
REPO = "https://github.com/llvm/llvm-project.git"
TOOLS = "clang clang++ llvm-ar llvm-ranlib llvm-strip".split()
spec = importlib.util.spec_from_file_location("selection", HERE/"llvmup-selection.py")
selection = importlib.util.module_from_spec(spec)
spec.loader.exec_module(selection)


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def output(*args, **kw):
    return subprocess.check_output(args, text=True, **kw).strip()


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def file_hash(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1048576), b""):
            h.update(block)
    return h.hexdigest()


def environment():
    if platform.system() != "Darwin":
        return {"cross": True}
    return dict(os=platform.mac_ver()[0], xcode=output("xcodebuild","-version"),
                sdk=output("xcrun","--sdk","macosx","--show-sdk-version"),
                deployment=os.getenv("MACOSX_DEPLOYMENT_TARGET") or "15.0")


def finish(plan, policy):
    plan.update(schema=4, policy=policy, environment=environment(),
                recipe={p:file_hash(HERE/p) for p in ("darwin.py","recipes/official.json","sh/llvmup-engine.sh","llvmup-components.json","llvmup-selection.py","../llvm-build")})
    plan["plan_hash"]=digest(plan)
    return plan


def settings(profile, components, targets, jobs, links):
    for n in jobs, links:
        require(n=="auto" or re.fullmatch("[1-9][0-9]*",n),"Expected positive job count or auto")
    require(targets=="X86","Only X86 is supported for the Intel build")
    if not profile and not components:
        components="clang,llvm-ar,llvm-ranlib,llvm-strip"
    s=selection.selection(profile,[components],source=True)
    require(s["selective"] and "clang" in s["components"] and s["runtimes"]==["compiler-rt"],"Expected selective clang profile with compiler-rt only")
    return s


def refs(tag):
    ref="refs/tags/"+tag
    result=output("git","ls-remote","--exit-code",REPO,ref,ref+"^{}",timeout=90)
    ids={r:h for h,r in (line.split() for line in result.splitlines())}
    require(ref in ids and all(re.fullmatch("[0-9a-f]{40}",h) for h in ids.values()),"Invalid LLVM tag identity")
    return ids[ref], ids.get(ref+"^{}",ids[ref])


def source(tag,policy,mode,*args):
    s=settings(*args)
    obj,commit=refs(tag)
    triple="x86_64-apple-darwin"
    options=dict(CMAKE_BUILD_TYPE="Release",CMAKE_OSX_ARCHITECTURES="x86_64",
        LLVM_TARGETS_TO_BUILD="X86",LLVM_ENABLE_PROJECTS=";".join(s["projects"]),
        LLVM_ENABLE_RUNTIMES="compiler-rt",LLVM_DISTRIBUTION_COMPONENTS=";".join(s["targets"]+["builtins","runtimes"]),
        DARWIN_osx_ARCHS="x86_64",DARWIN_osx_BUILTIN_ARCHS="x86_64",
        LLVM_EXTERNAL_PROJECT_PASSTHROUGH="LLVM_PARALLEL_COMPILE_JOBS;LLVM_PARALLEL_LINK_JOBS;CMAKE_OSX_ARCHITECTURES;CMAKE_OSX_DEPLOYMENT_TARGET;CMAKE_OSX_SYSROOT",
        CMAKE_C_FLAGS="-march=x86-64",CMAKE_CXX_FLAGS="-march=x86-64")
    for key in ("LLVM_ENABLE_ASSERTIONS LLVM_INCLUDE_TESTS LLVM_INCLUDE_EXAMPLES LLVM_INCLUDE_BENCHMARKS LLVM_INCLUDE_DOCS LLVM_ENABLE_LTO LLVM_ENABLE_ZLIB LLVM_ENABLE_ZSTD LLVM_ENABLE_LIBXML2 LLVM_ENABLE_TERMINFO LLVM_ENABLE_LIBEDIT LLVM_ENABLE_LIBPFM COMPILER_RT_BUILD_SANITIZERS COMPILER_RT_BUILD_XRAY COMPILER_RT_BUILD_LIBFUZZER COMPILER_RT_BUILD_MEMPROF").split():
        options[key]="OFF"
    for family in "IOS MACCATALYST WATCHOS TVOS XROS".split():
        options["COMPILER_RT_ENABLE_"+family]="OFF"
    p=finish(dict(provider="official",install_kind="source",release_tag=tag,llvm_version=tag[8:],
        variant=dict(profile=s["profile"],crt="system",cxx_stdlib="libc++",default_compiler="clang"),
        source_commit=commit,tag_object=obj,host=dict(os="macos",arch="x64"),default_target=triple,
        supported_targets=[triple],selection=s,options=options),policy)
    p.update(canonical_id="source-"+tag+"-"+p["plan_hash"],fallback_reason="no-host-asset" if mode=="auto" else "")
    return p


def prebuilt(policy):
    p=json.load(sys.stdin)
    p.update(install_kind="prebuilt",fallback_reason="",selection={"profile":"full","components":["*"],"strip":False})
    return finish(p,policy)


def main(cmd,*args):
    if cmd=="selection": return settings(*args)
    if cmd=="plan": return source(*args)
    if cmd=="prebuilt": return prebuilt(*args)
    return dispatch(cmd,*args)


if __name__=="__main__":
    try:
        result=main(*sys.argv[1:])
        if result is not None: print(json.dumps(result,sort_keys=True))
    except (ValueError,OSError,subprocess.SubprocessError) as exc:
        print("Error:",exc,file=sys.stderr)
        sys.exit(getattr(exc,"returncode",1))
