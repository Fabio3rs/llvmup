# Official LLVM on Intel macOS

Use a native x86_64 host. The first validation target is macOS 15, Xcode 16.4,
SDK 15.5 and LLVM 19.1.7. The laboratory chooses deployment target 15.0 unless
`MACOSX_DEPLOYMENT_TARGET` is set. The host OS and SDK can have different
versions. The probe makes no claim about earlier operating systems.

## Unix CLI

```bash
llvmup resolve official@19.1.7 --platform macos --arch amd64 --format plan
llvmup install official@19.1.7 --profile full --verify warn
llvmup install official@19.1.7 --fallback-to-source
llvmup install official@19.1.7 --from-source --source-profile custom \
  --source-components clang,llvm-ar,llvm-ranlib,llvm-strip --source-targets X86
```

Use the provider selector for the new plan. The standalone `llvm-build` and
unqualified legacy `llvmup install --from-source` still accept their existing
project and CMake options. The provider route resolves a major as a version.
Use `--format plan` to inspect the immutable inputs without a build. The
`LLVMUP_OFFICIAL_RELEASES_FILE` fixture accepts a release object or an array.
A source plan also needs Git tag metadata. Cross-host plans omit native SDK
details and cannot substitute for a native cache key.

## Composite Action

Run the following in a checkout of this repository. External callers should
replace `./` with the literal revision from a ready `llvmup-handoff.json`.

```yaml
- uses: ./
  id: llvm
  with:
    provider: official
    version: '19.1.7'
    install-mode: auto
    profile: full
    strip: 'false'
    source-profile: custom
    source-components: clang,llvm-ar,llvm-ranlib,llvm-strip
    source-targets: X86
    cache: 'true'
    verify: warn
- name: Check activation
  shell: bash
  env:
    PREFIX: ${{ steps.llvm.outputs.toolchain-path }}
  run: |
    test "$CC" = "$PREFIX/bin/clang"
    test -d "$SDKROOT"
    "$PREFIX/bin/clang++" --version
```

| Mode | Decision |
| --- | --- |
| `prebuilt` (default) | Newest compatible package. Intel Darwin requires full, no components and no ELF strip. |
| `auto` | Newest stable version first. Only a missing X64 archive permits source fallback. |
| `source` | Always use the tagged Git source. Omit `profile` and `components` when passing `source-*` selections. |

Only official Intel macOS accepts the new source modes. The default source
selection guarantees clang, clang++, llvm-ar, llvm-ranlib and llvm-strip.
Extra files in the full archive carry no fallback guarantee. Use
`llvm-strip -x` on a consumer binary. `source` also accepts the existing
profile and component inputs as a single alternative selection. The selective
recipe requires clang and compiler-rt and rejects full and bundled libc++.
Use X86 for `source-targets`. The activation triple is `x86_64-apple-darwin`.
`source-jobs` and `source-link-jobs` accept positive integers or `auto`
(default up to four compile jobs based on RAM and CPUs, one link).
The corresponding Unix flags use the same names prefixed with `--`.

Read `toolchain-path` or `llvm-path` for the activated prefix, `toolchain-id`
for commands, `version` or `release` for the tag and `llvm-version` for the
compiler version. The Action also returns `provider`, `verification`,
`install-kind`, `fallback-reason` (empty or `no-host-asset`), `source-commit`,
`plan-hash`, `cache-hit` and `cache-status` (hit, miss or off). A restored
toolchain keeps its original kind. Cache service unavailability can appear
as a miss. The SDK is discovered again on each host. The Clang driver
selects the Apple linker. Use job-scoped DEVELOPER_DIR to select Xcode.

## Trust and reuse

Source checks bind the resolved tag object and peeled commit to a clean,
shallow, sparse checkout. The bundled public keyring is a snapshot of
[LLVM release keys](https://releases.llvm.org/release-keys.asc) with SHA256
`f38bd19b7f2d22cafa755841e6ce9375b9a2e6d41f7b974e4953d6b084839001`.
Review updates against LLVM release announcements. An explicitly trusted
`LLVMUP_RELEASE_KEYS_FILE` overrides this keyring. The default `warn` reports
missing authentication. A mismatched commit or known bad signature fails.
`strict` requires authenticated origin and disables Intel cache reuse and
saving. `skip` still checks the selected commit. The source signature covers
the tag, and the binary verification covers the archive.

Intel cache keys include the effective plan, policy, SDK, host version and
recipe revision. Only use caches from trusted writers. An inventory detects
damage but cannot authenticate a malicious writer. Cache storage uses a
dedicated directory under `~/.cache/llvmup-ci`. A pre-existing destination,
partial match or damaged inventory fails closed. On persistent hosts use a
fresh managed location or a new namespace. Caches are immutable. Concurrent
writers may race. Confirm a save with an exact restore on a fresh runner.
To recover from a bad entry rotate `cache-namespace` (default `default`,
1–80 ASCII letters, digits, dots, underscores or hyphens). Use
`require-cache-hit: 'true'` for restore only. It requires cache enabled and
a reusable policy. These controls are specific to the Intel route.

## Native laboratory

Run `gh workflow run action-e2e.yml --ref ci/llvmup-macos-x64-doctor -f intel=doctor`
before integration into the default branch. Replace doctor with prebuilt,
source, fallback or all. Once present on the default branch run
`gh workflow run macos-x64.yml -f mode=doctor`. There is no push trigger.
The workflow accepts only macos-15-intel. Review Intel runner availability
before changing that label. The long jobs run only on explicit dispatch.

Doctor uses the system Bash and an offline archive with cache disabled.
Prebuilt uses a real auto decision. Source forces compilation. Fallback
removes the X64 archive and its attestation from a copy of the official
release and keeps the real Git tag. All shares one cold fallback build
between two warm consumers. A warm miss fails before installation. Rerun
only a failed warm job to keep the producer namespace. Rerun the workflow
for another independent sample. Never combine pairs with changed SDK or plan.

Each sample records phases using the runner monotonic clock. Ready time runs
from the start of the request to activation, save is separate, and total
includes the consumer. Nested durations overlap. Queue time is excluded.
Use the job log and the short-lived artifacts for command output, resource
samples and first failures. Missing observations are null. Each pair has N=1.
Inspect restore and inventory costs when a warm measurement exceeds cold.
The exit status of the report reflects required jobs and missing measurements.

On an accessible Intel Mac run `python3 tests/integration/darwin/lab.py doctor`,
install with the commands above, activate with `llvmup use <id>` in a shell
with llvm-functions.sh loaded, then run
`python3 tests/integration/darwin/lab.py smoke "$(llvmup where <id>)"` with
the selected ID substituted. A local run cannot establish cross-VM reuse.
