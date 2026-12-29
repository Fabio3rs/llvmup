"""Collect only complete, compatible pairs. Preserve failures as pending."""

import json
import os
from pathlib import Path
import subprocess

REPO = "Fabio3rs/llvmup"


def assess(mode, rows, sha):
    expected = {
        "doctor": [],
        "prebuilt": ["prebuilt"],
        "source": ["source"],
        "fallback": ["fallback"],
        "all": ["prebuilt", "source", "fallback"],
    }[mode]
    errors = []
    pairs = {}
    for key in expected:
        for warm in [False, True]:
            scenario = (
                "fallback" if mode == "all" and key == "source" and not warm else key
            )
            name = scenario + ("-warm" if warm else "-cold")
            r = rows.get(name, {})
            src = key != "prebuilt"
            counts = r.get("counters", {})
            if not (
                r.get("sha") == sha
                and r.get("scenario") == scenario
                and r.get("warm") == warm
                and r.get("origin") == ("source" if src else "prebuilt")
                and r.get("ready")
                and r.get("seconds", {}).get("total")
                and r.get("cache") == ("hit" if warm else "miss")
                and r.get("plan_hash")
                and all(
                    counts.get(k, 0) == int(not warm and wanted)
                    for k, wanted in [
                        ("installation", True),
                        ("acquisition", not src),
                        ("build", src),
                        ("checkout", src),
                        ("configure", src),
                    ]
                )
            ):
                errors.append("Missing or invalid " + name)
                break
            if not warm:
                cold = r
            elif (
                any(
                    cold[k] != r[k]
                    for k in ["sdk", "xcode", "environment", "plan_hash"]
                )
                or cold["runner"] == r["runner"]
            ):
                errors.append("Incompatible pair " + key)
            else:
                pairs[key] = dict(
                    cold=cold["ready"],
                    warm=r["ready"],
                    ratio=cold["ready"] / r["ready"],
                    n=1,
                )
    return pairs, errors


def metadata(endpoint):
    try:
        return json.loads(
            subprocess.check_output(
                ["gh", "api", f"repos/{REPO}/actions/" + endpoint], timeout=30
            )
        )
    except (ValueError, OSError, subprocess.SubprocessError):
        return {}


def main():
    env = os.environ
    out = Path("intel-report")
    out.mkdir(exist_ok=True)
    sha = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    mode = env["MODE"]
    rows = {}
    for path in sorted(
        Path("samples").glob("*/summary.json"),
        key=lambda p: int(p.parent.name.split("-")[-1]),
    ):
        rows[path.parent.name.rsplit("-", 1)[0]] = json.loads(path.read_text())
    run_id = env["GITHUB_RUN_ID"]
    links = {
        j["name"]: j["html_url"]
        for j in metadata(f"runs/{run_id}/jobs?filter=all&per_page=100").get("jobs", [])
        if j["conclusion"] != "skipped"
    }
    caches = metadata("caches?key=llvmup-v4-macos-x64&per_page=100").get(
        "actions_caches", []
    )
    for row in rows.values():
        row["compressed_bytes"] = next(
            (
                item["size_in_bytes"]
                for item in caches
                if "-" + run_id + "-" in item["key"]
                and item["key"].endswith("-" + str(row["plan_hash"]))
            ),
            None,
        )
    pairs, errors = assess(mode, rows, sha)
    jobs = {k: v["result"] for k, v in json.loads(env["RESULTS"]).items()}
    if jobs["doctor"] != "success" or any(
        x in ("failure", "cancelled") for x in jobs.values()
    ):
        errors.append("Job failure")
    url = f'https://github.com/{REPO}/actions/runs/{env["GITHUB_RUN_ID"]}'
    required = ["doctor"]
    if mode in ("prebuilt", "all"):
        required += ["binary-cold", "binary-warm"]
    if mode in ("source", "fallback", "all"):
        required += ["source-cold", "source-warm"]
    if mode == "all":
        required += ["fallback-warm"]
    for job in required:
        if jobs.get(job) != "success":
            errors.append("Missing successful job " + job)
    ok = (
        mode == "all"
        and not errors
        and sha == env["GITHUB_SHA"]
        and env["GITHUB_REPOSITORY"] == REPO
    )
    usage = f"""- uses: Fabio3rs/llvmup@{sha}
  id: llvm
  with:
    version: '19.1.7'
    install-mode: auto
    profile: full
    source-profile: custom
    source-components: clang,llvm-ar,llvm-ranlib,llvm-strip
    source-targets: X86
    cache: 'true'
    verify: warn"""
    handoff = dict(
        repository=REPO,
        action_sha=sha if ok else None,
        candidate_sha=sha,
        status="ready" if ok else "pending",
        evidence=dict(
            run=url,
            ref=env["GITHUB_REF"],
            runner="macos-15-intel",
            jobs=jobs,
            links=links,
            errors=errors,
        ),
        inputs=dict(
            version="19.1.7",
            provider="official",
            cache=True,
            verify="warn",
            **{
                "install-mode": "prebuilt",
                "require-cache-hit": False,
                "cache-namespace": "default",
                "source-targets": "X86",
                "source-jobs": "auto",
                "source-link-jobs": "auto",
            },
        ),
        outputs="version release llvm-version provider toolchain-id llvm-path toolchain-path verification cache-hit cache-status install-kind fallback-reason source-commit plan-hash".split(),
        usage=usage if ok else None,
        benchmark=dict(pairs=pairs, samples=rows),
    )
    handoff["inputs"].update(
        {
            "version-default": "latest",
            "install-modes": ["prebuilt", "auto", "source"],
            "profile": "full",
            "strip": False,
            "source-profile": "custom",
            "source-components": "clang,llvm-ar,llvm-ranlib,llvm-strip",
        }
    )
    handoff["inputs"]["example"] = {
        "version": "19.1.7",
        "install-mode": "auto",
        "profile": "full",
        "source-profile": "custom",
        "source-components": "clang,llvm-ar,llvm-ranlib,llvm-strip",
        "source-targets": "X86",
        "cache": True,
        "verify": "warn",
    }
    handoff["evidence"]["job_index"] = url + "?check_suite_focus=true"
    handoff["benchmark"][
        "limitations"
    ] = "One sample per scenario. The two source pairs in all share the same cold build. Fallback simulates missing X64 assets."
    for name, data in [
        ("llvmup-handoff", handoff),
        ("summary", dict(schema=1, samples=rows, pairs=pairs, errors=errors)),
    ]:
        (out / (name + ".json")).write_text(json.dumps(data, indent=2))
    report = [
        f"[Intel laboratory]({url}) at `{sha}`",
        "",
        "Single measurement per route, seconds to activation.",
        "",
        "Route | Cold | Warm | Ratio | N",
        "---|---:|---:|---:|---:",
    ]
    for k, v in pairs.items():
        report.append(f"{k} | {v['cold']:.2f} | {v['warm']:.2f} | {v['ratio']:.2f} | 1")
    report.extend(
        [
            "",
            "Sample | Prefix bytes | Minimum free bytes | Verification | Total seconds",
            "---|---:|---:|---|---:",
        ]
    )
    for name, r in rows.items():
        report.append(
            f"{name} | {r.get('size')} | {r.get('free_min')} | {r.get('verification')} | {r['seconds']['total']}"
        )
    if mode == "all":
        report.append(
            "\nSource and fallback share the same cold producer. Asset absence is simulated."
        )
    report.extend(
        ["", *errors, "", *[f"[{job}]({link})" for job, link in links.items()]]
    )
    md = "\n".join(report) + "\n"
    (out / "report.md").write_text(md)
    with open(env["GITHUB_STEP_SUMMARY"], "a") as f:
        f.write(md)
    with (out / "samples.tsv").open("w") as f:
        print("sample\tready_seconds\tprefix_bytes", file=f)
        for name, r in rows.items():
            print(name, r["ready"], r.get("size"), sep="\t", file=f)
    if errors:
        raise SystemExit(", ".join(errors))


if __name__ == "__main__":
    main()
