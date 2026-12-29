"""Native Intel preflight and isolated consumer."""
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

HERE=Path(__file__).resolve().parent
ROOT=HERE.parents[2]
env=os.environ
OUT=Path(env.get("LLVMUP_REPORT","intel-report")).absolute()
OUT.mkdir(parents=True,exist_ok=True)
target=env.get("MACOSX_DEPLOYMENT_TARGET") or "15.0"


def save(name,data):
    (OUT/name).write_text(json.dumps(data,indent=2)+"\n")


def check(test,msg):
    if not test: raise ValueError(msg)


def run(*args, optional=False, **kwargs):
    r=subprocess.run(args,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,**kwargs)
    if not optional and r.returncode:
        print(r.stdout[-5000:],flush=True)
        r.check_returncode()
    return r.stdout.strip()


def xcrun(*args):
    return run("xcrun","--sdk","macosx",*args)


def sdk():
    path=run("/bin/bash","-c",'source "$1/llvm-functions.sh"; llvm-macos-sdk-root',"sdk",ROOT)
    check(Path(path,"usr/include/stdio.h").is_file(),"No usable macOS SDK")
    return path


def smoke(prefix=None):
    sdkroot=sdk()
    flags=["-DCMAKE_BUILD_TYPE=Release","-DCMAKE_EXPORT_COMPILE_COMMANDS=ON",
           "-DCMAKE_OSX_ARCHITECTURES=x86_64","-DCMAKE_OSX_SYSROOT="+sdkroot,
           "-DCMAKE_OSX_DEPLOYMENT_TARGET="+target]
    tools={}
    for var,tool in zip(("C_COMPILER","CXX_COMPILER","AR","RANLIB"),("clang","clang++","llvm-ar","llvm-ranlib")):
        if not prefix and var in ("AR","RANLIB"): continue
        tools[tool]=str(prefix/"bin"/tool) if prefix else xcrun("--find",tool)
        flags.append("-DCMAKE_"+var+"="+tools[tool])
    if prefix:
        check(env["SDKROOT"]==sdkroot and env["CC"]==tools["clang"] and env["CXX"]==tools["clang++"],"Action environment mismatch")
        for name,path in tools.items():
            check(shutil.which(name)==path,"Wrong tool on PATH: "+name)
        check(shutil.which("llvm-strip")==str(prefix/"bin/llvm-strip"),"Wrong strip")
        flags.append("-DEXPECT_VERSION=19.1.7")
        ident=env["LLVMUP_ACTIVE_ID"]
        check(run("llvmup","where",ident)==str(prefix),"Wrong prefix")
        check("19.1.7" in run("llvmup","run",ident,"--","clang","--version"),"Wrong clang")
        save("activation.json",json.loads(run("llvmup","env",ident,"--format","json")))
    with tempfile.TemporaryDirectory(prefix="consumer space ") as tmp:
        b=Path(tmp)/"build"
        run("cmake","-S",HERE,"-B",b,"-G","Ninja",*flags)
        log=run("ninja","-C",b,"-v")
        (OUT/("consumer.log" if prefix else "bootstrap.log")).write_text(log)
        for path in tools.values(): check(path in log,"Missing invocation "+path)
        if prefix:
            check("answer.c" in run(tools["llvm-ar"],"t",b/"libanswer.a"),"Wrong archive")
        exe=b/"probe"
        info=run("file",exe)
        check("Mach-O" in info and "x86_64" in info,info)
        run("lipo",exe,"-verify_arch","x86_64")
        check(run(exe)=="42","Runtime check failed")
        if prefix:
            run(prefix/"bin/llvm-strip","-x",exe)
            check(run(exe)=="42","Post-strip check failed")
        isolated=shutil.copy2(exe,Path(tmp)/"standalone")
        check(run(isolated,env={"PATH":"/usr/bin:/bin"})=="42","Relocation failed")
        deps=run("otool","-L",exe)
        loads=run("otool","-l",exe)
        check(not any(x in deps+loads for x in ("/usr/local","/opt/homebrew",".llvmup-txn",str(prefix) if prefix else "llvmup-data")), "Private runtime dependency")
        check(re.search(r"(?:minos|version)\s+"+re.escape(target)+r"(?:\.0)?\s",loads),"Deployment mismatch")
        save("consumer.json" if prefix else "bootstrap.json",dict(file=info,dependencies=deps,loads=loads,result=42,tools=tools))


def doctor():
    info={"runner":env.get("RUNNER_ARCH"),"image":env.get("ImageVersion"),"label":"macos-15-intel",
          "system":run("uname","-sm"),"os":run("sw_vers"),"target":target,"tools":{}}
    try:
        for key in ["hw.machine","hw.logicalcpu","hw.memsize"]:
            info[key]=run("sysctl","-n",key)
        info["translated"]=run("sysctl","-n","sysctl.proc_translated",optional=True)
        check(info["system"]=="Darwin x86_64" and info["hw.machine"]=="x86_64" and info["translated"]!="1" and info["runner"] in (None,"X64"),"Native Intel required")
        for name in "/bin/bash git jq python3 cmake ninja tar xz zstd shasum gh gpg file lipo otool xcrun".split():
            path=shutil.which(name)
            if not path:
                check(name in ("xz","gh","gpg","zstd"),"Provide "+name+" on PATH")
                continue
            info["tools"][name]=[path,run(path,"-version" if name in ("lipo","otool") else "--version",optional=True)[:180]]
        info["developer"]=run("xcode-select","-p")
        info["xcode"]=run("xcodebuild","-version")
        info["sdk"]=sdk()
        info["sdk_version"]=xcrun("--show-sdk-version")
        info["bootstrap"]={t:xcrun("--find",t) for t in ("clang","clang++","ld")}
        info["volumes"]=[run("df","-Pk",path) for path in (Path.home(),tempfile.gettempdir(),OUT)]
        with tempfile.TemporaryDirectory() as tmp:
            t=Path(tmp)
            (t/"a").write_text("ok")
            (t/"link").symlink_to("a")
            (t/"out").mkdir()
            run("tar","-cJf","test.tar.xz","a","link",cwd=t)
            run("tar","-xf","test.tar.xz","-C","out",cwd=t)
            check((t/"out/link").is_symlink() and (t/"out/link").read_text()=="ok","tar.xz failed")
        smoke()
        if env.get("GITHUB_ENV"):
            with open(env["GITHUB_ENV"],"a") as f:
                print("MACOSX_DEPLOYMENT_TARGET="+target,file=f)
    finally:
        print(json.dumps(info,indent=2))
        save("doctor.json",info)


if __name__=="__main__":
    if sys.argv[1]=="doctor": doctor()
    else: smoke(Path(sys.argv[2]))
