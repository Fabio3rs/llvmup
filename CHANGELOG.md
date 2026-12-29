# CHANGELOG

All notable changes to LLVMUP will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Intel macOS

- Add stable official X64 resolution, an opt-in selective source plan and an Intel-only cache with exact restore and validation.
- Add a manual native SDK and C++23 laboratory with cold and warm jobs.
- Preserve existing source trees after strict verification failure and replace Bash 4 array readers in the legacy builder.

### Changed (shell integration weight)
- `llvm-functions.sh` is now a small loader. Sourcing it defines one stub per public function and the
  directory hook; the implementation lives in `llvmup-core.sh` (installed next to it) and is loaded
  the first time a function is used. A new shell no longer parses ~3,400 lines or defines the core's
  helper variables (`RED`, `NC`, `QUIET_MODE`, ...): sourcing costs about 2 ms in Bash and 2 ms in
  Zsh (previously about 5 ms and 28 ms), and about 2 ms instead of about 45 ms with auto-activation
  enabled. `LLVMUP_FUNCTIONS_EAGER=1` loads the core immediately for scripts that rely on its variables.
- The directory auto-activation hook no longer costs ~120 ms before every prompt. It compares `$PWD`
  with the previous value (Zsh registers `chpwd` only), looks for `.llvmup-config` with shell built-ins
  and loads the core only inside a project or to undo an auto-activation. A `.llvmup-config` edited in
  the current directory is picked up on the next directory change or with `llvmup use --auto`.
- `LLVMUP_WATCH_CONFIG=1` (opt-in, Bash and Zsh) makes the hook also re-evaluate when the project's
  `.llvmup-config` is newer than the last evaluation, using a built-in file-time test: no watcher
  process, no `inotify`/`fswatch`, any platform. It costs nothing when the file did not change.
- PowerShell `llvmup list` is shown as a table (marker `*` active / `+` default, name, provider, LLVM,
  GCC, CRT, type) through a format view, `Llvm-Functions.Format.ps1xml`. The command returns exactly the
  same objects and `--json` is unchanged, so scripts are not affected; only the default console
  presentation changes (it was a long vertical list per toolchain).
- Profiles keep sourcing `llvm-functions.sh`; installers and the uninstaller handle `llvmup-core.sh`.

### Changed (user experience)
- `llvmup use` (Bash) keeps the engine's real diagnostic: an incompatible `--compiler`/`--target`, an
  ambiguous selector or a broken alias is reported as such, and `use --install` / `run --install`
  install a toolchain only when no installation matches. Previously the error was replaced by a
  generic "No installed toolchain matches" message and `run --install` could start a download for an
  ambiguous selector.
- Recovery hints: a missing toolchain suggests `llvmup install <selector>` (quoted where needed) and
  `llvmup list`; ambiguous selectors list the candidate installations and the commands that
  disambiguate; unavailable compilers and targets list what the installation provides.
- Help is now a short overview grouped by intent, plus `llvmup <command> --help` and
  `llvmup help <command>` for the main commands in the executable and the shell function. Help never
  reads the network or the installation, and does not intercept arguments after `--`.
- `list`, `status` and `deactivate` use plain text instead of fixed-width boxes. `list` shows active
  and default markers, provider and LLVM version, and a useful empty state; `status` separates the
  active toolchain from how it was selected; `deactivate` names the toolchain it restored from.
- `install` shows what was resolved (provider, release, LLVM/GCC versions, architecture, CRT, threads,
  exceptions, C++ library, asset, name, directory) before downloading, reports "Integrity" and
  "Authenticity" separately, reuses a validated installation with a short message, and tells how to
  activate it. `install --use` distinguishes a successful installation from a failed activation.
- Name collisions list only the identity fields that differ, suggest `--name <new-name>` first and
  present `--force` as an explicit replacement; the existing installation is never touched.
- `update` states that the previous installation, aliases, defaults and pins were left untouched and
  how to use the new release.
- `status --explain` now works in the Bash engine and shows each selection tier (session override,
  project config, active environment, user default) as selected, overridden, not installed or not set.
- `doctor` reports an invalid runtime inventory once instead of once per malformed line.
- GitHub release lookups explain why they failed (rate limit with reset time and `GITHUB_TOKEN` hint,
  HTTP errors, unreachable network) without ever printing a token; the bundled-metadata fallback says
  that it may be out of date.
- Destructive operations say what was kept: `alias remove` ("Toolchain preserved"), `toolchain unlink`
  ("External files preserved") and `remove`, which explains how to proceed when the toolchain is
  active or the user default.
- Found by running real installs and updates (WSL and Windows): the checksum-only warning no longer
  repeats the `Authenticity:` line, `list` fits long installation names and shows only the legend that
  applies, `info` labels line up, and PowerShell 7 no longer folds multi-line errors into a single
  paragraph (the first line is the error, the guidance follows as plain text). PowerShell `update`
  prints its messages through the host instead of mixing them into the boolean it returns.
- Found with a clean Windows Sandbox (Windows PowerShell 5.1) and real downloads: GitHub rate limiting is
  explained in PowerShell too (with the reset time and the `GITHUB_TOKEN` hint) and is not retried;
  `doctor` prints one line for the readable runtime files (every file stays in `--verbose` and
  `--json`) and states each piece of advice once, with the PowerShell doctor saying what each missing
  optional tool is for. A single-line PowerShell error is reported whole.
- PowerShell `use` confirms with "Using <toolchain> (<provider>, compiler <C>[, target <T>])." like the
  Bash function, without changing its boolean result. Verified with real WinLibs, LLVM-MinGW and
  `update` runs.
- A full disk during extraction is named as the cause (instead of one `tar:` line per file followed by
  a bare exit code); other extractor failures show their first lines once. `status --explain` says when
  the project configuration exists but requests no toolchain. Verified with a real official LLVM
  install on Linux and Windows.
- Directory auto-activation (Bash/Zsh) announces a change with one line naming the toolchain and its
  source ("Using X (from .llvmup-config: ...)") and stays silent when nothing changes; a failed
  auto-activation now includes the reason instead of a bare failure.
- Download failures distinguish an unwritable or full destination, an HTTP error and an unreachable
  server; `llvm-activate` and `llvm-vscode-activate` print plain-text usage.
- Colors are disabled for `NO_COLOR`, `TERM=dumb` and redirected output.
- Completion offers command names after `llvmup help` in Bash, Zsh and PowerShell.
- The PowerShell module mirrors the Bash help, messages and diagnostics.
- Errors and warnings are shown in quiet mode (`log_error`/`log_warn` in Bash, verification warnings
  in PowerShell). `-Quiet`/`--quiet` only suppress progress and success messages.

### Added
- `llvmup --version` reports the installed manager version or `development` for a source build of the manager.
- Manager bootstraps and installers support quiet operation and report first install, update, or reinstall.
- `scripts/toolchain_matrix.ps1`: reproducible real-toolchain matrix (compile, link, PE inspection,
  execution, static library, DLL, resource, debug info, header origin, CMake + Ninja)
- Providers `winlibs` (GCC + LLVM/Clang + MinGW-w64, Windows) and `llvm-mingw` (Windows, Linux and
  macOS hosts, several Windows targets) next to `official`, described by JSON recipes in
  `libexec/recipes` and served by a PowerShell and a Bash engine with identical schemas
- `provider@version` selectors, `--release`, `--crt`, `--threads`, `--target`, `--compiler`,
  `--extractor`; versioned toolchain manifest `.llvmup-toolchain.json`
- `use` (`-`, `--auto`, `--install`), `run`, `+toolchain`, `shell`, `which`, `where`, `provides`,
  `info`, `status --explain/--json`, `alias`, `default <toolchain>`, `pin`, `sync [--locked]`,
  `config lock [--platform --arch]`, `run --locked`, `update`, `pick`, `toolchain link/unlink`,
  `cmake-toolchain`, `list --providers`, `list --remote --provider`, `resolve --config`,
  `install --use`, `env --format cmd|json`
- Project lockfile `.llvmup-lock.json` with per-host entries; locked operations never change the
  provider, release, asset or digest and never weaken the verification policy
- 7-Zip discovery and streaming extraction, tar capability probing, optional Python backend,
  `.tar.zst` support, and `scripts/benchmark_extract.ps1`
- `llvmup.cmd` launcher for cmd.exe, scripts and CI; bootstrap `-PackageDir`/`-BaseUrl`
- Action inputs `provider`, `release`, `crt`, `target`, `compiler`, `extractor` and outputs
  `provider`, `release`, `llvm-version`, `toolchain-id`, `toolchain-path`
- Completion of providers, toolchains, aliases, targets and the new commands in Bash, Zsh and
  PowerShell
- Documentation: providers, recipes, verification, extraction, cross-compilation
- Selectable binary inspection, symbolization, LLVM IR, XRay and Clang analysis
  tools; clang-tidy and clang-format include their helpers, with cache invalidation
  for older selections that omitted them
- Selective prebuilt extraction and source distribution targets with shared
  `minimal`, `compiler`, `custom`, and `full` profiles on Bash and PowerShell
- Optional Linux ELF executable stripping, selection manifests, and cache keys
  that distinguish installed components and strip settings
- Action inputs for profiles, components, strip, and verbose disk diagnostics;
  The compiler profile includes libc++/libc++abi/libunwind and C++ headers on Unix.
  Action E2E exercises C++23 libc++, compiler/coverage tools and verbose cache restoration
- Canonical `llvmup` PowerShell function with install, activation, inspection,
  configuration, default-version, environment, resolution, and VSCode routing
- `llvmup remove <version> [--force]` with active/default protection
- `llvmup default unset`
- `llvmup list --remote` and machine-readable `llvmup list --json`
- PowerShell and Bash remote release listing with stable semantic ordering
- Manually triggered Linux and Windows Action E2E coverage for real downloads,
  environment activation, and cache restoration

### Changed
- The root GitHub Action, official prebuilt entry points, and provider commands use the same
  installation engines. The Action cache includes the exact asset, verification policy, and
  component selection.
- Removed the redundant `Download-Llvm-Enhanced.ps1` forwarder. `Download-Llvm.ps1` remains
  available for callers of the standalone PowerShell installer.

### Fixed
- Unix installs update their managed shell profiles in place and honor `ZDOTDIR`.
- The PowerShell installer diagnoses import failures and prints the full launcher path.
- PowerShell reports that the 7-Zip `pipe` strategy requires Windows when explicitly selected on Unix.
- Linux release packages built from Windows checkouts use LF line endings.
- Windows uninstall removes its profile block when the recorded module path uses
  an equivalent spelling, including a Windows short path.
- Unix install and uninstall also accept a CRLF runtime manifest from a checkout.
- Install reuse and locked commands reject managed toolchains with missing compiler executables.
- Locked sync and execution ignore local aliases that share the recorded toolchain name.
- Aliases reject a replacement toolchain with a different recorded identity.
- PowerShell strict reuse accepts recorded Authenticode verification against a pinned publisher.
- The local Bats runner discovers every unit and integration suite.
- Locked commands and install reuse check the managed toolchain's identity and recorded asset.
- `llvmup.cmd` works with a minimal Windows PATH and looks for PowerShell 7 only on PATH.
- Windows PowerShell 5.1: installing WinLibs/llvm-mingw from ZIP no longer exceeds MAX_PATH on a
  clean Windows (short staging suffixes, extended-length extraction targets)
- Bash engine: a failing compiler validation now shows the compiler's own output
- PowerShell tab completion was never registered (missing `Get-ArgumentCompleter` shim replaced
  the real cmdlet)
- `llvmup.cmd` with a single argument (`help`, `list`, `status`, ...) used the first character
- Windows PowerShell 5.1 compatibility (`-AsHashtable`, UTF-8 sources, `$IsWindows`, TLS 1.2)
- A crashed install no longer leaves a permanent lock; interrupted replacements are restored
- The 7-Zip `.tar.*` stream no longer deadlocks when the tar side fails (PowerShell 5.1)
- Programs for another architecture of an llvm-mingw bundle load that target's runtime DLLs
- `LLVM_SYS_<major><minor>_PREFIX` is exported for llvm-sys (the rounded name is kept)
- `config apply` honors `kind = "prebuilt"` instead of always building from source
- Every new PowerShell session no longer prints the "unapproved verbs" warning
- Executable `llvmup config apply` now loads the nearest project configuration
- Local JSON listing now emits real nulls and active/default metadata
- Bash, Zsh, and PowerShell completion now cover the consolidated lifecycle commands
- GitHub Marketplace branding now uses the supported `terminal` icon
- CI dependencies are pinned to immutable commits and Pester to a tested release

## [0.5.0] - 2026-08-08

### Added

#### GitHub Actions and CI
- Reusable `action.yml` for Linux and Windows runners with optional LLVM toolchain caching
- Stable remote release resolution through `llvmup resolve`
- GitHub Actions environment export through `llvmup env --format github`
- Action outputs for the resolved version, installation path, cache hit state, and recorded verification method
- Cache keys isolated by operating system, architecture, release asset, and verification policy
- Verification-marker validation after cache restores, including authenticated-origin enforcement in strict mode

#### CLI release resolution
- Shared remote resolution for `latest`, specific versions, and version expressions
- Stable-release filtering that excludes GitHub drafts and prereleases
- Short version normalization, so documented inputs such as `llvmup 22.1.8` resolve to `llvmorg-22.1.8`
- Idempotent prebuilt installs that recognize an existing or cache-restored toolchain
- Failure diagnostics that list stable releases identified by GitHub
- Complete-toolchain validation for both `clang` and `clang++`
- `llvmup` and `llvmup --from-source` now follow the documented latest-version behavior when no version is supplied

#### Version Expression System
- Smart selectors: `latest`, `oldest`, `newest`, `earliest` for automatic version selection
- Type filters: `prebuilt`, `source`, `latest-prebuilt`, `latest-source` for targeted selection
- Version ranges: `>=18.0.0`, `<=19.1.0`, `~19.1`, `18.*` for flexible version matching
- Specific version support with intelligent parsing (`llvmorg-18.1.8`, `source-llvmorg-20.1.0`)
- Expression-based auto-activation in `.llvmup-config` files
- Project-specific intelligent version selection using comprehensive expressions
- Smart fallback logic when exact versions aren't available
- Core functions: `llvm-parse-version-expression`, `llvm-match-versions`, `llvm-version-matches-range`
- 46 specialized tests for expression system functionality

#### Auto-Completion System
- Remote version fetching from GitHub API
- Intelligent 24-hour caching system with 99% speed improvement
- Context-aware completion differentiating prebuilt vs source versions
- Smart filtering based on input context
- Performance optimization with minimal API calls
- Fallback to local versions when remote unavailable
- JSON-based cache with metadata (timestamp, source)
- Automatic cache expiry (24 hours)
- Cache validation and refresh mechanisms

#### Build System
- LIBC_WNO_ERROR flag control with `--disable-libc-wno-error` option
- Configuration file support for LIBC_WNO_ERROR control
- CMake reconfiguration with `--reconfigure` flag
- Build profiles: minimal, full, custom
- Component selection for targeted installations
- Custom installation naming for build variants
- Default version management with `--default` flag
- Better CMake flag management and visibility

#### Configuration System
- Project-specific `.llvmup-config` files (INI format with array support)
- Auto-activation support
- CMake presets: Debug, Release, RelWithDebInfo, MinSizeRel
- Auto version detection during config init
- Variable trimming and whitespace handling
- Subcommands: `llvmup config init`, `load`, `apply`, `activate`

#### Logging and Verbosity
- `LLVM_VERBOSE=1` for general verbose output
- `EXPRESSION_VERBOSE=1` for expression processing details
- `EXPRESSION_DEBUG=1` for full debug output and troubleshooting
- `QUIET_MODE=1` for clean script output
- `QUIET_SUCCESS=1` for minimal success messages
- Specialized log functions: `log_error`, `log_warn`, `log_success`, `log_info`, `log_debug`, `log_config`
- User-toggleable verbose functions: `llvm-verbose-on/off`, `llvm-expression-verbose-on/off`

#### Testing
- 90+ comprehensive automated tests (BATS + Pester)
- Unit tests for core functionality validation
- Integration tests for end-to-end workflow testing
- Performance validation tests
- Cache system testing
- Remote API integration tests
- Context-aware completion tests
- Version expression tests (46 tests)
- Cross-platform test coverage (Linux + Windows PowerShell)

#### Documentation
- Comprehensive `docs/` directory with organized documentation
- `examples/` directory with interactive demos and test scripts
- README files for both `docs/` and `examples/` directories
- `docs/INSTALL.md` - Detailed installation guide
- Feature overview (now maintained in `README.md`)
- `docs/BUILD_EXAMPLE.md` - Build system examples
- `docs/VERSION_FUNCTIONS.md` - Version management functions
- Completion report (removed after consolidation into current documentation)
- `docs/CUSTOM_DIRECTORIES.md` - Custom directory configuration
- `CLAUDE.md` - AI assistant guidance for working with codebase

#### Windows PowerShell Support
- Full feature parity with Linux/Bash implementation
- PowerShell modules: `Llvm-Functions.psm1`, `Llvm-Functions-Core.psm1`, `Llvm-Completion.psm1`
- Scripts: `Install-Llvm.ps1`, `Download-Llvm.ps1`, `Activate-Llvm.ps1`, `Deactivate-Llvm.ps1`
- Configuration management via `Llvm-Config.ps1`
- Default version management via `Llvm-Default.ps1`
- PowerShell tab completion
- Pester test framework integration

#### Core Features
- LLVM version management (install, activate, deactivate)
- Pre-built LLVM version installation from GitHub releases
- Build from source with native optimizations
- Version switching between installed versions
- VSCode integration via `llvm-vscode-activate`
- Status display with `llvm-status`
- Version listing with `llvm-list`
- Default version management with symlinks/junctions
- Custom installation directories support
- Environment variable management (PATH, CC, CXX, LD, PS1)

#### Security
- SHA256 integrity verification through GitHub `asset.digest` or exact companion checksum files
- GPG verification of exact `.sig` companions with official LLVM release keys in an isolated keyring
- GitHub/Sigstore verification of exact `.jsonl` bundles constrained to `llvm/llvm-project`
- Shared `warn`, `strict`, and `skip` policies for Bash, PowerShell, and the reusable Action
- Automatic fallback between already-installed GPG and GitHub CLI verifiers without installing tools
- Explicitly invalid digests, signatures, or attestations remain fatal instead of silently falling back
- Persistent verification markers for safe cache reuse and debugging
- `LLVMUP_SKIP_VERIFY=1` to skip verification
- `LLVMUP_REQUIRE_VERIFY=1` to require verification

### Changed
- Removed all emoji usage from user-facing messages and tests
- Simplified log messages for better scriptability
- Improved error messages and debugging output
- Better cross-platform compatibility
- Modular code structure with reusable functions

### Fixed
- Tilde range (`~19.1`) parsing using `sed` instead of bash parameter expansion
- Source version specific matching with enhanced regex support (`source-llvmorg-`)
- Expression parsing edge cases and error handling
- Timeout handling in llvm-prebuilt
- Duplicate log function overrides

---

## Development Status

This project is currently in **active development**. Version `0.5.0` is the first public release line for the CLI and reusable GitHub Action.

Because the project remains pre-1.0, interfaces may continue to evolve between minor releases.

### Maintenance roadmap

Until the existing command set is stable, development is focused on:

- Fixing reproducible installation, activation, version resolution, and removal bugs
- Preventing regressions with focused Bash and PowerShell tests
- Keeping existing behavior consistent across supported platforms
- Hardening download verification and failure recovery
- Correcting documentation that does not match the implemented behavior

New features are not currently planned. A feature request should only enter the
roadmap when it addresses a demonstrated, recurring problem that cannot be solved
by the existing commands without adding disproportionate maintenance cost.

See [`docs/ROADMAP.md`](docs/ROADMAP.md) for the maintenance policy.

---

## Version Numbering

This project follows [Semantic Versioning](https://semver.org/):
- **MAJOR**: Incompatible API changes
- **MINOR**: New functionality (backward compatible)
- **PATCH**: Bug fixes (backward compatible)

## Contributing

See our [Contributing Guidelines](CONTRIBUTING.md) for information on how to contribute to this project.

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.
