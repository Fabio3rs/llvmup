#!/usr/bin/env bash
# llvmup-engine.sh - recipe-driven provider engine for Bash/Zsh hosts (Linux, macOS, MSYS).
#
# It reads the same declarative recipes (libexec/recipes/*.json) as the PowerShell engine and
# reads/writes the same JSON documents (.llvmup-toolchain.json, aliases.json,
# external-toolchains.json, resolve/env JSON), so both engines can manage one LLVM_HOME.
#
# Requirements: bash, jq, tar, curl or wget, sha256sum or shasum. Optional: xz, zstd, unzip, 7z,
# gpg, gh, python3 (never required).
#
# This script runs as a child process: it never modifies the caller's shell. Session-changing
# commands (use/activate/deactivate) are implemented by the llvmup shell function, which applies
# the exports printed by "env --format shell".

set -o pipefail

ENGINE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ENGINE_ROOT="$(cd -- "$ENGINE_DIR/../.." && pwd)"
RECIPES_DIR="$ENGINE_ROOT/libexec/recipes"
[ -d "$RECIPES_DIR" ] || RECIPES_DIR="$ENGINE_DIR/../recipes"

ENGINE_QUIET="${LLVMUP_QUIET:-0}"

eng_event() {
    [ -z "${LLVMUP_REPORT:-}" ] || python3 "$ENGINE_ROOT/libexec/darwin.py" event "$@"
}

eng_err() { printf 'Error: %s\n' "$*" >&2; }
eng_warn() { printf 'Warning: %s\n' "$*" >&2; }
eng_info() { [ "$ENGINE_QUIET" = 1 ] || printf '%s\n' "$*" >&2; }
eng_die() { eng_err "$*"; exit 1; }

# eng_quote_sel <selector>: single-quotes selectors containing shell metacharacters (e.g. '>=23.1').
eng_quote_sel() {
    case "$1" in
        *[!A-Za-z0-9@._+:/=-]*) printf "'%s'" "${1//\'/\'\\\'\'}" ;;
        *) printf '%s' "$1" ;;
    esac
}

# eng_no_match_die <selector>: the installation is missing (not broken or ambiguous).
eng_no_match_die() {
    local q
    q="$(eng_quote_sel "$1")"
    eng_err "No installed toolchain matches '$1'."
    printf '\nTo install it:\n  llvmup install %s\n\nTo see installed toolchains:\n  llvmup list\n' "$q" >&2
    exit 1
}

# eng_resolve_or_die <selector> [crt]: like eng_resolve_installed, but prints the "missing" guidance
# for exit 3; any other failure already explained itself (broken alias, ambiguity, ...).
eng_resolve_or_die() {
    local m rc=0
    m="$(eng_resolve_installed "$@")" || rc=$?
    case "$rc" in
        0) printf '%s
' "$m" ;;
        3) eng_no_match_die "$1" ;;
        *) exit 1 ;;
    esac
}

# eng_plan_summary <plan> <requested-selector> <name> <dest>: what exactly is about to be installed.
# Fields that are unknown or irrelevant (null, system, unknown) are not shown.
eng_plan_summary() {
    eng_info "Resolving $2..."
    [ "$ENGINE_QUIET" = 1 ] && return 0
    jq -r --arg name "$3" --arg dest "$4" '
        def f($k; $v): if $v == null or $v == "" or $v == "system" or $v == "unknown" then empty else "  " + ($k + ":" + (" " * (14 - ($k | length)))) + ($v | tostring) end;
        f("Provider"; .provider), f("Release"; .release_tag), f("LLVM"; .llvm_version), f("GCC"; .gcc_version),
        f("Architecture"; .host.arch), f("CRT"; .variant.crt), f("Threads"; .variant.threads),
        f("Exceptions"; .variant.exceptions), f("C++ library"; .variant.cxx_stdlib),
        f("Profile"; (if .variant.profile == "full" then null else .variant.profile end)),
        f("Asset"; .asset.name), f("Name"; $name), f("Directory"; $dest)' <<<"$1" >&2
}

# eng_verify_summary <verification-json>: integrity and authenticity are reported separately.
eng_verify_summary() {
    [ "$ENGINE_QUIET" = 1 ] && return 0
    jq -r '
        (.checksum_algorithm // "" | ascii_upcase | sub("SHA"; "SHA-")) as $algo
        | (if .checksum == "valid" then "Integrity: Verified (" + $algo + ")" else "Integrity: Not verified" end),
          (if .gpg == "valid" then "Authenticity: Verified (GPG)"
           elif .attestation == "valid" then "Authenticity: Verified (GitHub/Sigstore attestation)"
           elif .policy == "skip" then "Verification: Skipped by user request"
           elif .gpg == "unavailable" or .attestation == "unavailable" then "Authenticity: Verification tool or data unavailable"
           else "Authenticity: Not provided by upstream" end)' <<<"$1" >&2
}

# eng_collision_die <existing-manifest> <plan> <selector> <name>: the name is taken by another identity.
eng_collision_die() {
    local q
    q="$(eng_quote_sel "$3")"
    eng_err "Installation name '$4' is already in use."
    jq -rn --argjson e "$1" --argjson r "$2" '
        def row($k; $a; $b): if ($a // "") != ($b // "") then {k: $k, a: ($a // "-"), b: ($b // "-")} else empty end;
        [row("Provider"; $e.provider; $r.provider),
         row("Release"; $e.provider_release; $r.release_tag),
         row("LLVM"; $e.llvm_version; $r.llvm_version),
         row("GCC"; $e.gcc_version; $r.gcc_version),
         row("OS"; $e.host.os; $r.host.os),
         row("Architecture"; $e.host.arch; $r.host.arch),
         row("CRT"; $e.variant.crt; $r.variant.crt),
         row("Threads"; $e.variant.threads; $r.variant.threads),
         row("Exceptions"; $e.variant.exceptions; $r.variant.exceptions),
         row("C++ library"; $e.variant.cxx_stdlib; $r.variant.cxx_stdlib),
         row("Profile"; $e.variant.profile; $r.variant.profile),
         row("Asset"; $e.asset.name; $r.asset.name)] as $d
        | (if ($d | length) > 0 then $d else [row("Identity"; $e.id; $r.canonical_id)] end) as $rows
        | "\nExisting installation:", ($rows[] | "  \(.k): \(.a)"), "\nRequested installation:", ($rows[] | "  \(.k): \(.b)")' >&2
    printf '\nChoose a different name:\n  llvmup install %s --name <new-name>\n' "$q" >&2
    printf '\nTo replace the existing installation explicitly, add --force. This deletes it first.\n' >&2
    printf 'The existing installation was not modified.\n' >&2
    exit 1
}

# eng_effective_fail <message>: an explicit selector already explained itself (missing, ambiguous,
# broken alias); only the no-selector case needs its own message.
eng_effective_fail() {
    if [ -n "${ENG_POSITIONAL[0]:-}" ]; then exit 1; fi
    eng_die "$1 Run 'llvmup list' to see installed toolchains, or select one with 'llvmup use <toolchain>'."
}

eng_require() {
    command -v "$1" >/dev/null 2>&1 || eng_die "'$1' is required for this operation${2:+ ($2)}"
}

# Reuse the version-expression matcher from llvm-functions.sh without registering shell hooks.
eng_load_functions() {
    local f
    for f in "$ENGINE_ROOT/llvm-functions.sh" "$ENGINE_DIR/../../llvm-functions.sh"; do
        if [ -f "$f" ]; then
            # shellcheck source=/dev/null
            LLVMUP_DISABLE_AUTOACTIVATE=1 source "$f" >/dev/null 2>&1 && return 0
        fi
    done
    return 1
}
eng_load_functions || true

# ---------------------------------------------------------------------------------------------
# Paths and host detection
# ---------------------------------------------------------------------------------------------

eng_home() {
    if [ -n "${LLVM_HOME:-}" ]; then printf '%s\n' "$LLVM_HOME"
    elif [ -n "${LLVM_CUSTOM_HOME:-}" ]; then printf '%s\n' "$LLVM_CUSTOM_HOME"
    else printf '%s\n' "$HOME/.llvm"; fi
}

eng_toolchains() {
    if command -v llvm-get-toolchains-dir >/dev/null 2>&1; then
        llvm-get-toolchains-dir
    elif [ -n "${LLVM_TOOLCHAINS_DIR:-}" ]; then
        printf '%s\n' "$LLVM_TOOLCHAINS_DIR"
    else
        printf '%s\n' "$(eng_home)/toolchains"
    fi
}

eng_cache_dir() {
    if [ -n "${LLVMUP_CACHE_DIR:-}" ]; then printf '%s\n' "$LLVMUP_CACHE_DIR"
    else printf '%s\n' "$(eng_home)/cache/downloads"; fi
}

eng_norm_os() {
    case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in
        "") case "$(uname -s)" in
                Linux) echo linux ;;
                Darwin) echo macos ;;
                MINGW*|MSYS*|CYGWIN*) echo windows ;;
                *) eng_die "Unsupported host OS: $(uname -s)" ;;
            esac ;;
        linux) echo linux ;;
        macos|darwin|osx) echo macos ;;
        windows|win) echo windows ;;
        *) eng_die "Unsupported platform: $1" ;;
    esac
}

eng_norm_arch() {
    local a="${1:-}"
    [ -n "$a" ] || a="$(uname -m)"
    case "$(printf '%s' "$a" | tr '[:upper:]' '[:lower:]')" in
        x64|x86_64|amd64) echo x64 ;;
        arm64|aarch64) echo arm64 ;;
        armv7a|armv7|armv7l|arm) echo armv7a ;;
        x86|i386|i686) echo x86 ;;
        *) eng_die "Unsupported architecture: $a" ;;
    esac
}

eng_exe_suffix() { [ "$(eng_norm_os)" = windows ] && echo .exe || echo ""; }

eng_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print tolower($1)}'
    elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print tolower($1)}'
    else eng_die "sha256sum or shasum is required"; fi
}

eng_sha512() {
    if command -v sha512sum >/dev/null 2>&1; then sha512sum "$1" | awk '{print tolower($1)}'
    elif command -v shasum >/dev/null 2>&1; then shasum -a 512 "$1" | awk '{print tolower($1)}'
    else return 1; fi
}

eng_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# ---------------------------------------------------------------------------------------------
# Selectors and recipes
# ---------------------------------------------------------------------------------------------

ENG_SELECTOR_PATTERN='^([A-Za-z0-9][A-Za-z0-9-]*)@(.+)$'
ENG_SHA256_PATTERN='^(sha256:)?([0-9a-fA-F]{64})$'

# Prints "<provider>\t<expression>" ("" provider when none was given).
eng_split_selector() {
    local sel="$1" explicit="${2:-}" prov="" expr="$1"
    if [[ "$sel" =~ $ENG_SELECTOR_PATTERN ]]; then
        prov="$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')"
        expr="${BASH_REMATCH[2]}"
    fi
    explicit="$(printf '%s' "$explicit" | tr '[:upper:]' '[:lower:]')"
    if [ -n "$explicit" ] && [ -n "$prov" ] && [ "$explicit" != "$prov" ]; then
        eng_die "Conflicting providers: --provider '$explicit' vs selector '$sel'."
    fi
    [ -n "$prov" ] || prov="$explicit"
    case "$expr" in
        *,*) eng_die "Compound version expressions such as '$expr' are not supported; use a single selector (e.g. '23', '~23.1', '>=23.1.4' or '23.*')." ;;
    esac
    printf '%s\t%s\n' "${prov:-official}" "$expr"
}

eng_recipe_path() {
    local p="$RECIPES_DIR/$1.json"
    if [ ! -f "$p" ]; then
        local avail
        avail="$(cd "$RECIPES_DIR" && ls ./*.json 2>/dev/null | sed 's|^\./||; s|\.json$||' | paste -sd, -)"
        eng_die "Unknown provider '$1'. Available providers: $avail"
    fi
    printf '%s\n' "$p"
}

# ---------------------------------------------------------------------------------------------
# GitHub releases (fixtures, pagination, retries)
# ---------------------------------------------------------------------------------------------

# eng_path_warnings <provider> <root> [compiler]: print the recipe's documented path limitations for root.
eng_path_warnings() {
    local rp
    rp="$(eng_recipe_path "$1" 2>/dev/null)" || return 0
    jq -r --arg root "$2" --arg cc "${3:-}" '
        (.path_constraints // [])[]
        | select($cc == "" or ((.compilers // []) | length) == 0 or ((.compilers // []) | index($cc)))
        | select(.forbid_whitespace == true and ($root | test("\\s")))
        | "Path \"\($root)\" contains whitespace (affects: \((.compilers // []) | join(", "))). \(.reason) \(.remedy)"' "$rp" |
        while IFS= read -r w; do eng_warn "$w"; done
}

eng_http_get() {
    # eng_http_get <url> <out-file> [headers-file]
    local url="$1" out="$2" hdr="${3:-/dev/null}"
    local auth=()
    local token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
    if [ -n "$token" ] && [[ "$url" == https://api.github.com/* ]]; then
        auth=(-H "Authorization: Bearer $token")
    fi
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 30 \
            -H 'Accept: application/vnd.github+json' -H 'User-Agent: llvmup' \
            "${auth[@]}" -D "$hdr" -o "$out" "$url"
    elif command -v wget >/dev/null 2>&1; then
        local wauth=()
        [ ${#auth[@]} -eq 0 ] || wauth=(--header "${auth[1]}")
        wget -q --tries=3 --timeout=30 --header='Accept: application/vnd.github+json' \
            --user-agent=llvmup "${wauth[@]}" -S -O "$out" "$url" 2>"$hdr"
    else
        eng_die "curl or wget is required"
    fi
}

# eng_github_failure_reason <headers-file>: why a GitHub API request failed, without leaking credentials.
eng_github_failure_reason() {
    local hdr="$1" code remaining reset
    code="$(tr -d '\r' < "$hdr" 2>/dev/null | grep -i '^HTTP/' | tail -1 | awk '{print $2}')"
    remaining="$(tr -d '\r' < "$hdr" 2>/dev/null | grep -i '^x-ratelimit-remaining:' | tail -1 | awk '{print $2}')"
    reset="$(tr -d '\r' < "$hdr" 2>/dev/null | grep -i '^x-ratelimit-reset:' | tail -1 | awk '{print $2}')"
    case "$code" in
        403|429)
            if [ "$remaining" = 0 ] || [ "$code" = 429 ]; then
                local when=""
                if [ -n "$reset" ]; then when=" It resets at $(date -u -d "@$reset" '+%H:%M UTC' 2>/dev/null || date -u -r "$reset" '+%H:%M UTC' 2>/dev/null)."; fi
                printf 'the GitHub API rate limit was exceeded.%s Set GITHUB_TOKEN (or GH_TOKEN) to raise the limit, or try again later.' "$when"
            else
                printf 'GitHub refused the request (HTTP %s).' "$code"
            fi ;;
        404) printf 'the release metadata was not found (HTTP 404).' ;;
        5??) printf 'GitHub is temporarily unavailable (HTTP %s). Try again later.' "$code" ;;
        "") printf 'GitHub could not be reached. Check your network connection or proxy settings.' ;;
        *) printf 'GitHub returned HTTP %s.' "$code" ;;
    esac
}

eng_releases() {
    # eng_releases <provider> -> JSON array on stdout
    local provider="$1"
    local key
    key="LLVMUP_$(printf '%s' "$provider" | tr '[:lower:]-' '[:upper:]_')_RELEASES_FILE"
    local fixture="${!key:-}"
    if [ -z "$fixture" ] && [ "$provider" = official ] && [ -n "${LLVMUP_RELEASES_FILE:-}" ]; then
        fixture="$LLVMUP_RELEASES_FILE"
    fi
    if [ -z "$fixture" ] && [ "$provider" = official ] && [ "${LLVM_TEST_MODE:-0}" = 1 ]; then
        fixture="$ENGINE_ROOT/githubreleases.json"
    fi
    if [ -n "$fixture" ]; then
        [ -f "$fixture" ] || eng_die "$key does not exist: $fixture"
        jq -c 'if type == "array" then . else [.] end' "$fixture"
        return
    fi

    local api
    api="$(jq -r '.api_url' "$(eng_recipe_path "$provider")")"
    local tmp
    tmp="$(mktemp -d)" || return 1
    local url="$api?per_page=100" page=1 max_pages="${LLVMUP_MAX_RELEASE_PAGES:-5}"
    local files=() rc=0
    if [ -n "${direct_tag:-}" ]; then
        url="$api/tags/$direct_tag"
    fi
    while [ -n "$url" ] && [ "$page" -le "$max_pages" ]; do
        if [[ "$url" != https://api.github.com/* ]]; then
            rm -rf -- "$tmp"
            eng_die "Refusing a release API page outside api.github.com."
        fi
        if ! eng_http_get "$url" "$tmp/p$page.json" "$tmp/h$page.txt"; then
            local why
            why="$(eng_github_failure_reason "$tmp/h$page.txt")"
            rm -rf -- "$tmp"
            if [ "${intel:-0}" = 0 ] && [ "$provider" = official ] && [ -f "$ENGINE_ROOT/githubreleases.json" ]; then
                eng_warn "Could not query GitHub releases: $why Using the bundled official release metadata, which may be out of date."
                jq -c . "$ENGINE_ROOT/githubreleases.json"
                return
            fi
            eng_die "Could not query $provider releases: $why"
        fi
        if [ -n "${direct_tag:-}" ]; then
            jq -ce --arg tag "$direct_tag" 'if .tag_name == $tag then [.] else error("Unexpected tag response") end' "$tmp/p$page.json" || rc=$?
            rm -rf -- "$tmp"
            return "$rc"
        fi
        files+=("$tmp/p$page.json")
        url="$(tr -d '\r' < "$tmp/h$page.txt" | grep -i '^link:' | grep -o '<[^>]*>; rel="next"' | sed 's/^<//; s/>; rel="next"$//' | head -1)"
        page=$((page + 1))
    done
    if [ "${intel:-0}" = 1 ] && [ -n "$url" ]; then
        rm -rf -- "$tmp"
        eng_die "Incomplete release pagination. Increase LLVMUP_MAX_RELEASE_PAGES."
    fi
    jq -ces 'if all(.[]; type == "array") then add else error("Unexpected release API response") end' "${files[@]}" || rc=$?
    rm -rf -- "$tmp"
    return "$rc"
}

# ---------------------------------------------------------------------------------------------
# Extractor capabilities
# ---------------------------------------------------------------------------------------------

eng_find_7z() {
    local c
    for c in "${LLVMUP_7Z_PATH:-}" 7zz 7z 7za; do
        [ -n "$c" ] || continue
        if command -v "$c" >/dev/null 2>&1; then
            # Require a modern 7-Zip (LZMA2/BCJ2, -so/-si).
            local v
            v="$("$c" i 2>/dev/null | head -4 | grep -o '7-Zip[^0-9]*[0-9][0-9]*\.[0-9]*' | grep -o '[0-9][0-9]*\.[0-9]*$' | head -1)"
            if [ -n "$v" ] && [ "${v%%.*}" -ge 15 ]; then command -v "$c"; return 0; fi
        fi
    done
    return 1
}

eng_tar_flavor() {
    local v
    v="$(tar --version 2>/dev/null | head -1)"
    case "$v" in
        *GNU*) echo gnu ;;
        *bsdtar*) echo bsd ;;
        *) echo unknown ;;
    esac
}

eng_tar_supports() {
    # eng_tar_supports xz|zstd|gz
    local fmt="$1" flavor v
    command -v tar >/dev/null 2>&1 || return 1
    flavor="$(eng_tar_flavor)"
    v="$(tar --version 2>/dev/null | head -1)"
    case "$fmt" in
        gz) return 0 ;;
        xz) if [ "$flavor" = bsd ]; then [[ "$v" == *liblzma* ]]; else command -v xz >/dev/null 2>&1; fi ;;
        zstd) if [ "$flavor" = bsd ]; then [[ "$v" == *libzstd* ]]; else command -v zstd >/dev/null 2>&1; fi ;;
        *) return 1 ;;
    esac
}

eng_formats() {
    if [ -n "${LLVMUP_ASSET_FORMATS:-}" ]; then
        printf '%s' "$LLVMUP_ASSET_FORMATS" | tr ',; ' '\n\n\n' | sed '/^$/d' | jq -Rsc 'split("\n") | map(select(length > 0))'
        return
    fi
    local f=()
    local extractor="${ENG_OPT_EXTRACTOR:-auto}" have_7z=0 have_tar=0 flavor
    if [ "$extractor" = python ]; then
        eng_require python3 'archive extraction'
        python3 "$ENGINE_ROOT/libexec/llvmup-extract.py" probe | jq -ce '
            if .data_filter then ["tar","zip"] + (if .xz then ["tar.xz"] else [] end)
                + (if .gz then ["tar.gz"] else [] end) + (if .zstd then ["tar.zst"] else [] end)
            else error("Python tarfile lacks the data extraction filter") end'
        return
    fi
    case "$extractor" in
        auto|7z) if eng_find_7z >/dev/null; then have_7z=1; fi ;;
    esac
    case "$extractor" in
        auto|tar) if command -v tar >/dev/null 2>&1; then have_tar=1; fi ;;
    esac
    flavor="$(eng_tar_flavor)"
    if [ "$have_7z" -eq 1 ] || { [ "$have_tar" -eq 1 ] && [ "$flavor" = bsd ]; } ||
       { [[ "$extractor" = auto || "$extractor" = zip ]] && command -v unzip >/dev/null 2>&1; }; then f+=(zip); fi
    if [ "$have_7z" -eq 1 ]; then f+=(7z); fi
    if [ "$have_7z" -eq 1 ] || { [ "$have_tar" -eq 1 ] && eng_tar_supports xz; }; then f+=(tar.xz); fi
    if [ "$have_tar" -eq 1 ] && eng_tar_supports zstd; then f+=(tar.zst); fi
    if [ "$have_tar" -eq 1 ]; then f+=(tar.gz tar); fi
    if [ "$have_7z" -eq 1 ] && [ "$have_tar" -eq 0 ]; then f+=(tar.gz tar); fi
    printf '%s\n' "${f[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))'
}

# ---------------------------------------------------------------------------------------------
# Resolution (shared jq program; behaviour mirrors Resolve-LlvmRecipeInstallPlan)
# ---------------------------------------------------------------------------------------------

# jq program: emits one candidate object per compatible (release, asset) pair.
read -r -d '' ENG_CANDIDATES_JQ <<'JQ'
def num($s): ($s // "0" | tostring | split(".") | map(tonumber? // 0));
def ignored: test("\\.(sig|jsonl|sha256|sha512|sha256sum|txt)$");
def verif($assets; $name):
  {
    sig: ([$assets[] | select(.name == ($name + ".sig"))][0]),
    jsonl: ([$assets[] | select(.name == ($name + ".jsonl"))][0]),
    sha256: ([$assets[] | select(.name as $n | [$name + ".sha256", $name + ".sha256sum", $name + ".sha256.txt", $name + ".sha256sum.txt"] | index($n))][0]),
    sha512: ([$assets[] | select(.name as $n | [$name + ".sha512", $name + ".sha512sum", $name + ".sha512.txt"] | index($n))][0])
  };
def asset_obj($a; $fmt): {name: $a.name, url: ($a.browser_download_url // ""), size: ($a.size // 0), digest: ($a.digest // ""), id: (($a.id // "") | tostring), format: $fmt};

$recipe as $r
| ($os + ":" + $arch) as $key
| [ $releases[]
    | select((.draft // false) | not) | select((.prerelease // false) | not)
    | . as $rel
    | ($rel.tag_name // "") as $tag
    | select($tag != "")
    | select(if $release != "" then $tag == $release else ($tag | test($r.tag_rules.release_tag_pattern)) end)
    | ($rel.assets // []) as $assets
    | if $r.provider == "official" then
        ($r.asset_rules.targets[$key]) as $spec
        | select($spec != null)
        | ([ $assets[] | select(.name | ignored | not) | select(.name | test("(\\.src\\.|_doxygen|_man_pages|test-suite)") | not)
             | . as $a | $spec.archive_patterns[] | . as $rule
             | select($a.name | test($rule.pattern)) | select($formats | index($rule.format))
             | {a: $a, prio: $rule.priority, fmt: $rule.format} ] | sort_by(-.prio) | .[0]) as $best
        | select($best != null)
        | {
            tag: $tag,
            llvm_version: ($tag | capture("^llvmorg-(?<v>[0-9]+\\.[0-9]+\\.[0-9]+)$").v // ""),
            gcc_version: null, mingw_version: null, revision: null, datenum: 0,
            asset: asset_obj($best.a; $best.fmt),
            verification_assets: verif($assets; $best.a.name),
            supported_targets: $spec.supported_targets,
            default_target: $spec.supported_targets[0],
            variant: {crt: "system", threads: "system", exceptions: "system",
                      cxx_stdlib: (if $os == "windows" then "msvc" elif $os == "macos" then "libc++" else "libstdc++" end),
                      default_compiler: "clang"}
          }
      elif $r.provider == "winlibs" then
        select($os == "windows")
        | ({x64: "x86_64", x86: "i686"}[$arch]) as $an
        | select($an != null)
        | (if $crt == "" then "ucrt" else $crt end) as $wc
        | (if $threads == "" then "posix" else $threads end) as $wt
        | ([ $assets[] | select(.name | ignored | not) | . as $a
             | ($a.name | match($r.asset_rules.filename_pattern)? ) as $m
             | select($m != null)
             | ($m.captures | map(.string)) as $c
             | select($c[4] != null)
             | select($c[0] == $an and $c[5] == $wc and $c[1] == $wt)
             | select($c[8] as $e | $formats | index($e))
             | {a: $a, c: $c, score: (if ($formats | index("7z")) then (if $c[8] == "7z" then 20 else 10 end) else (if $c[8] == "zip" then 20 else 5 end) end)} ]
           | sort_by(-.score) | .[0]) as $best
        | select($best != null)
        | ({x64: "x86_64-w64-mingw32", x86: "i686-w64-mingw32"}[$arch]) as $tt
        | {
            tag: $tag, llvm_version: $best.c[4], gcc_version: $best.c[3], mingw_version: $best.c[6],
            revision: ($best.c[7] | tonumber), datenum: 0,
            asset: asset_obj($best.a; $best.c[8]),
            verification_assets: verif($assets; $best.a.name),
            supported_targets: [$tt], default_target: $tt,
            variant: {crt: $best.c[5], threads: $best.c[1], exceptions: $best.c[2], cxx_stdlib: "libstdc++", default_compiler: "clang"}
          }
      else
        ($r.asset_rules.host_patterns[$key]) as $pat
        | select($pat != null)
        | (if $crt == "" then "ucrt" else $crt end) as $mc
        | ([ $assets[] | select(.name | ignored | not) | . as $a
             | ($a.name | match($pat)?) as $m | select($m != null)
             | select(($m.captures[0].string | ascii_downcase) == $mc) | $a ][0]) as $a
        | select($a != null)
        | (if ($a.name | test("\\.tar\\.xz$")) then "tar.xz" elif ($a.name | test("\\.zip$")) then "zip" else "archive" end) as $fmt
        | select($formats | index($fmt))
        | {
            tag: $tag,
            llvm_version: ((($rel.name // "") + "\n" + ($rel.body // "")) | [match($r.tag_rules.llvm_version_metadata_regex)?][0].captures[0].string // ""),
            gcc_version: null, mingw_version: null, revision: null,
            datenum: (if ($tag | test("^[0-9]{8}$")) then ($tag | tonumber) else 0 end),
            asset: asset_obj($a; $fmt),
            verification_assets: verif($assets; $a.name),
            supported_targets: $r.asset_rules.multi_target_triples,
            default_target: ($r.asset_rules.default_target_map[$arch] // "x86_64-w64-mingw32"),
            variant: {crt: $mc, threads: "posix", exceptions: "seh", cxx_stdlib: "libc++", default_compiler: "clang"}
          }
      end
  ]
| sort_by([num(.llvm_version), .datenum, num(.gcc_version), (.revision // 0)]) | reverse
JQ

eng_version_satisfies() {
    # eng_version_satisfies <candidate> <expression>
    local cand="$1" expr="$2"
    case "$expr" in
        latest|newest|prebuilt|"") return 0 ;;
    esac
    if [[ "$expr" =~ ^[0-9]+$ ]]; then [[ "$cand" == "$expr".* ]]; return; fi
    if [[ "$expr" =~ ^[0-9]+\.[0-9]+$ ]]; then [[ "$cand" == "$expr".* ]]; return; fi
    if [[ "$expr" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then [ "$cand" = "$expr" ]; return; fi
    local tag_pattern='^llvmorg-([0-9.]+)$'
    if [[ "$expr" =~ $tag_pattern ]]; then [ "$cand" = "${BASH_REMATCH[1]}" ]; return; fi
    if command -v llvm-match-version-list >/dev/null 2>&1; then
        local out
        out="$(EXPRESSION_DEBUG=0 EXPRESSION_VERBOSE=0 llvm-match-version-list "$expr" "llvmorg-$cand" 2>/dev/null)" || return 1
        [ -n "$out" ]
        return
    fi
    eng_die "Version expression '$expr' needs llvm-functions.sh"
}

# eng_resolve_plan <provider> <expr> <release> <crt> <threads> <os> <arch> <target> -> plan JSON
eng_resolve_plan() {
    local provider="$1" expr="$2" release="$3" crt="$4" threads="$5" os="$6" arch="$7" target="$8"
    eng_require jq "release resolution"
    local recipe releases formats cands
    recipe="$(eng_recipe_path "$provider")"
    local hosts
    hosts="$(jq -r '(.asset_rules.supported_hosts // (.asset_rules.targets | keys | map(split(":")[0]))) | unique | join(", ")' "$recipe")"
    case ", $hosts, " in
        *", $os, "*) ;;
        *) eng_die "Provider '$provider' does not publish toolchains for host '$os' (supported hosts: $hosts)." ;;
    esac
    local intel=0 direct_tag="" taglist newest="" candidate has_host policy
    if [ "$provider:$os:$arch" = official:macos:x64 ]; then
        intel=1
        [ -z "$target" ] || [ "$target" = x86_64-apple-darwin ] || eng_die "Unsupported Intel target $target"
        [ -z "$crt$threads" ] || eng_die "MinGW options are incompatible with Darwin"
        [ "${ENG_OPT_COMPILER:-clang}" = clang ] || eng_die "Expected clang"
        [ "$ENG_OPT_STRIP" = 0 ] || eng_die "Darwin cannot strip ELF"
        if [ "$install_mode" != source ]; then
            [ "${ENG_OPT_PROFILE:-full}" = full ] && [ "${#ENG_OPT_COMPONENTS[@]}" = 0 ] || eng_die "Darwin prebuilt requires full without components"
        fi
        if [ -n "$release" ]; then
            [[ "$release" =~ ^llvmorg-[0-9]+\.[0-9]+\.[0-9]+$ ]] || eng_die "Expected a stable LLVM release tag"
            eng_version_satisfies "${release#llvmorg-}" "$expr" || eng_die "Version conflicts with --release"
            direct_tag="$release"
        elif [[ "${expr#llvmorg-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            direct_tag="llvmorg-${expr#llvmorg-}"
        fi
    elif [ "$install_mode" != prebuilt ]; then
        eng_die "Provider source mode requires official macOS x64"
    fi
    releases="$(eng_releases "$provider")" || exit 1
    if [ "$intel" = 1 ]; then
        taglist="$(jq -er --arg exact "$direct_tag" '
          if type != "array" or any(.[]; (.tag_name|type)!="string" or (.assets|type)!="array" or
            any(.assets[]; (.name|type)!="string") or (.draft // false | type)!="boolean" or (.prerelease // false | type)!="boolean")
          then error("Incomplete official release catalog") else . end
          | [ .[] | select(.draft != true and .prerelease != true)
            | .tag_name | select(test("^llvmorg-[0-9]+[.][0-9]+[.][0-9]+$") and ($exact=="" or .==$exact))]
          | sort_by(ltrimstr("llvmorg-")|split(".")|map(tonumber)) | reverse | .[]' <<<"$releases")" || eng_die "No stable release for $expr or invalid catalog"
        while IFS= read -r candidate; do
            if eng_version_satisfies "${candidate#llvmorg-}" "$expr"; then newest=$candidate; break; fi
        done <<< "$taglist"
        [ -n "$newest" ] || eng_die "No matching stable release or invalid expression: $expr"
        if [ "$install_mode" != prebuilt ] || [ -n "$direct_tag" ]; then release="$newest"; fi
        has_host="$(jq -r --arg tag "$newest" --slurpfile r "$recipe" '
          [.[] | select(.tag_name==$tag)] | if length!=1 then error("Ambiguous release") else .[0].assets end
          | any(.[]; .name as $n | any($r[0].asset_rules.targets["macos:x64"].archive_patterns[]; .pattern as $p | $n|test($p)))' <<<"$releases")" || exit 1
        policy="$(eng_policy "$ENG_OPT_VERIFY")" || exit 1
        if [ "$install_mode" != prebuilt ]; then
            python3 "$ENGINE_ROOT/libexec/darwin.py" selection "$source_profile" "$source_components" "$source_targets" "$source_jobs" "$source_links" >/dev/null || exit 1
            if [ "$install_mode" = source ] || [ "$has_host" = false ]; then
                python3 "$ENGINE_ROOT/libexec/darwin.py" plan "$newest" "$policy" "$install_mode" "$source_profile" "$source_components" "$source_targets" "$source_jobs" "$source_links"
                return
            fi
        fi
    fi
    if [ "$os" != "$(eng_norm_os)" ] && [ -z "${LLVMUP_ASSET_FORMATS:-}" ]; then
        formats='["tar.xz","tar.gz","tar","zip","7z"]'   # portable baseline for other hosts
    else
        formats="$(eng_formats)" || return 1
    fi
    cands="$(jq -c -n --slurpfile rs <(printf '%s' "$releases") --slurpfile rc "$recipe" \
        --arg os "$os" --arg arch "$arch" --arg crt "$crt" --arg threads "$threads" --arg release "$release" \
        --argjson formats "$formats" \
        '$rs[0] as $releases | $rc[0] as $recipe | '"$ENG_CANDIDATES_JQ")" || eng_die "Failed to evaluate releases for '$provider'"

    local n i c tag llvm chosen=""
    n="$(jq 'length' <<<"$cands")"
    for ((i = 0; i < n; i++)); do
        c="$(jq -c ".[$i]" <<<"$cands")"
        tag="$(jq -r '.tag' <<<"$c")"
        llvm="$(jq -r '.llvm_version' <<<"$c")"
        if [ -n "$target" ] && ! jq -e --arg t "$target" '.supported_targets | index($t)' <<<"$c" >/dev/null; then continue; fi
        if [ -z "$release" ] && [ "$tag" != "$expr" ]; then
            [ -n "$llvm" ] || continue
            eng_version_satisfies "$llvm" "$expr" || continue
        fi
        chosen="$c"
        break
    done
    if [ -z "$chosen" ]; then
        if [ "$intel" = 1 ]; then
            [ "$has_host" = false ] || eng_die "Host archive available but no compatible extractor"
            eng_die "No compatible asset for $newest on macOS x64. Opt in with --fallback-to-source."
        fi
        if [ -z "${LLVMUP_ASSET_FORMATS:-}" ] && [ "$os" = "$(eng_norm_os)" ]; then
            # Distinguish "nothing matches" from "a matching asset exists but nothing here can unpack it".
            local any
            if any="$(LLVMUP_ASSET_FORMATS="tar.xz,tar.zst,tar.gz,tar,zip,7z" eng_resolve_plan "$@" 2>/dev/null)"; then
                eng_die "Release '$(jq -r '.release_tag' <<<"$any")' of provider '$provider' has a matching asset ($(jq -r '.asset.name' <<<"$any")), but no local extractor can unpack it (formats usable here: $(jq -r 'join(", ")' <<<"$formats")). Install xz-utils/zstd for tar, 7-Zip (7zz/7z), or unzip."
            fi
        fi
        if [ -n "$release" ]; then
            eng_die "No compatible asset found in provider '$provider' release '$release' for $os $arch (crt=${crt:-default})."
        fi
        eng_die "No stable release of provider '$provider' matches '$expr' for $os $arch (crt=${crt:-default})."
    fi

    local resolved
    resolved="$(jq -c --arg p "$provider" --arg os "$os" --arg arch "$arch" --arg target "$target" '
        . as $c
        | {
            provider: $p,
            release_tag: $c.tag,
            revision: $c.revision,
            llvm_version: $c.llvm_version,
            gcc_version: $c.gcc_version,
            mingw_version: $c.mingw_version,
            canonical_id: (if $p == "official" then $c.tag
                           elif $p == "winlibs" then "winlibs-" + $c.tag + "-" + $arch
                           else "llvm-mingw-" + $c.tag + "-" + $c.variant.crt + "-" + $os + "-" + $arch end),
            host: {os: $os, arch: $arch},
            supported_targets: $c.supported_targets,
            default_target: (if $target != "" then $target else $c.default_target end),
            variant: ($c.variant + {profile: "full"}),
            asset: $c.asset,
            verification_assets: $c.verification_assets
          }' <<<"$chosen")" || exit 1
    if [ "$intel" = 1 ]; then
        python3 "$ENGINE_ROOT/libexec/darwin.py" prebuilt "$policy" <<<"$resolved"
    else
        printf '%s\n' "$resolved"
    fi
}

# ---------------------------------------------------------------------------------------------
# Download, cache, verification
# ---------------------------------------------------------------------------------------------

eng_download() {
    # eng_download <url> <dest> [expected sha256]
    local url="$1" dest="$2" expected="${3:-}"
    case "$url" in
        file://*)
            [ "${LLVMUP_ALLOW_FILE_URLS:-0}" = 1 ] || eng_die "Refusing unsupported download scheme: $url"
            ;;
        http://*|https://*) ;;
        *) eng_die "Refusing unsupported download scheme: $url" ;;
    esac
    mkdir -p -- "$(dirname "$dest")" || eng_die "Cannot create the download directory $(dirname "$dest"). Check its permissions and the free disk space."
    local part
    part="$(mktemp "$dest.part.XXXXXXXX")" || eng_die "Cannot write to $(dirname "$dest"). Check its permissions and the free disk space."
    local ok=1 rc=0 tool=""
    if command -v curl >/dev/null 2>&1; then
        tool=curl
        local progress=(-sS)
        [ "$ENGINE_QUIET" = 1 ] || [ ! -t 2 ] || progress=(-#)
        curl -fL --proto-redir '=http,https' --retry 3 --retry-delay 2 --connect-timeout 30 "${progress[@]}" -H 'User-Agent: llvmup' -o "$part" "$url" && ok=0 || rc=$?
    elif command -v wget >/dev/null 2>&1; then
        tool=wget
        wget -q --tries=3 --timeout=60 -O "$part" "$url" && ok=0 || rc=$?
    else
        eng_die "curl or wget is required"
    fi
    if [ "$ok" -ne 0 ] || [ ! -s "$part" ]; then
        rm -f "$part"
        local kind=other
        case "$tool:$rc" in
            curl:23|wget:3) kind=disk ;;
            curl:22|wget:8) kind=http ;;
            curl:6|curl:7|curl:28|curl:35|curl:56|wget:4|wget:5|wget:7) kind=net ;;
        esac
        case "$kind" in
            disk) eng_die "Download failed: could not write $(basename "$dest") to $(dirname "$dest"). The disk may be full or the directory is not writable." ;;
            http) eng_die "Download failed: the server rejected the request for $url (HTTP error). The asset may have been removed." ;;
            net) eng_die "Download failed: could not reach the server for $url. Check your network connection or proxy settings, then try again." ;;
            *) eng_die "Download failed: $url" ;;
        esac
    fi
    if [ -n "$expected" ]; then
        local actual
        actual="$(eng_sha256 "$part")"
        if [ "$actual" != "$expected" ]; then
            rm -f -- "$part"
            eng_die "SHA256 digest mismatch for $(basename "$dest"). Expected: $expected, Actual: $actual"
        fi
    fi
    mv -f -- "$part" "$dest" || { rm -f -- "$part"; return 1; }
}

eng_fetch_asset() {
    # eng_fetch_asset <plan> <workdir> -> archive path and cache status as JSON
    local plan="$1" work="$2"
    local provider name url digest id key cache_dir dest want=""
    provider="$(jq -r '.provider' <<<"$plan")"
    name="$(jq -r '.asset.name' <<<"$plan")"
    url="$(jq -r '.asset.url' <<<"$plan")"
    digest="$(jq -r '.asset.digest // ""' <<<"$plan")"
    id="$(jq -r '.asset.id // ""' <<<"$plan")"
    case "$name" in ""|.|..|*/*|*\\*|*$'\n'*|*$'\r'*) eng_die "Invalid asset filename: $name" ;; esac
    if [ -n "$digest" ]; then
        [[ "$digest" =~ $ENG_SHA256_PATTERN ]] || eng_die "Unsupported asset digest for '$name'. An SHA256 digest is required."
        want="$(printf '%s' "${BASH_REMATCH[2]}" | tr '[:upper:]' '[:lower:]')"
    fi
    if [ -n "$digest" ]; then key="$digest"; elif [ -n "$id" ]; then key="id-$id"; else key="$name"; fi
    key="$(printf '%s' "$key" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-80)"
    if [ "${LLVMUP_NO_CACHE:-0}" != 1 ] && [ "${ENG_NO_CACHE:-0}" != 1 ]; then
        cache_dir="$(eng_cache_dir)/$provider/$key"
        dest="$cache_dir/$name"
        if [ -f "$dest" ]; then
            if [ -z "$want" ] || [ "$(eng_sha256 "$dest")" = "$want" ]; then
                eng_info "Using cached archive $name"
                jq -cn --arg path "$dest" '{path:$path, cache_hit:1}'
                return
            fi
            eng_warn "Cached $name does not match its digest; downloading again"
        fi
    else
        dest="$work/$name"
    fi
    eng_info "Downloading $name (transient network errors are retried automatically)"
    eng_download "$url" "$dest" "$want" || return 1
    jq -cn --arg path "$dest" '{path:$path, cache_hit:0}'
}

eng_policy() {
    local p="${1:-${LLVMUP_VERIFY_POLICY:-}}"
    if [ -z "$p" ]; then
        if [ "${LLVMUP_SKIP_VERIFY:-0}" = 1 ] && [ "${LLVMUP_REQUIRE_VERIFY:-0}" = 1 ]; then
            eng_die "LLVMUP_SKIP_VERIFY and LLVMUP_REQUIRE_VERIFY cannot both be enabled."
        fi
        if [ "${LLVMUP_SKIP_VERIFY:-0}" = 1 ]; then p=skip
        elif [ "${LLVMUP_REQUIRE_VERIFY:-0}" = 1 ]; then p=strict
        else p=warn; fi
    fi
    p="$(printf '%s' "$p" | tr '[:upper:]' '[:lower:]')"
    case "$p" in warn|strict|skip) printf '%s\n' "$p" ;; *) eng_die "Invalid verification policy '$p'. Expected warn, strict, or skip." ;; esac
}

eng_checksum_from_file() {
    # eng_checksum_from_file <file> <asset-name> <hexlen>
    local f="$1" name="$2" len="$3"
    awk -v n="$name" -v l="$len" '
        { gsub("\r", ""); h = $1; fn = $2; sub(/^\*/, "", fn); sub(/.*\//, "", fn)
          if (length(h) == l && h ~ /^[0-9a-fA-F]+$/ && (fn == n || NR == 1 && NF == 1)) { print tolower(h); exit } }' "$f"
}

eng_verify() {
    # eng_verify <plan> <archive> <workdir> <policy> -> verification JSON
    local plan="$1" file="$2" work="$3" policy="$4"
    local name provider digest repo keys_url
    name="$(jq -r '.asset.name' <<<"$plan")"
    provider="$(jq -r '.provider' <<<"$plan")"
    digest="$(jq -r '.asset.digest // ""' <<<"$plan")"
    repo="$(jq -r '.verification.attestation_repo // ""' "$(eng_recipe_path "$provider")")"
    keys_url="$(jq -r '.verification.gpg_keys_url // ""' "$(eng_recipe_path "$provider")")"
    local origin_avail
    origin_avail="$(jq -r '.verification.origin_authentication_available // false' "$(eng_recipe_path "$provider")")"

    local checksum=not-provided algo="" expected="" actual="" gpg=not-provided att=not-provided fpr="" ident="" methods=()
    if [ "$policy" = skip ]; then
        jq -n --arg p "$provider" '{policy:"skip", provider:$p, checksum:"skipped", gpg:"skipped", attestation:"skipped", methods:["skipped"], authenticated_identity:null, scope:"archive"}'
        return
    fi

    if [[ "$digest" =~ $ENG_SHA256_PATTERN ]]; then
        expected="$(printf '%s' "${BASH_REMATCH[2]}" | tr '[:upper:]' '[:lower:]')"
        actual="$(eng_sha256 "$file")"; algo=sha256
        [ "$expected" = "$actual" ] || eng_die "SHA256 digest mismatch for $name. Expected: $expected, Actual: $actual"
        checksum=valid
    fi
    local u
    u="$(jq -r '.verification_assets.sha256.browser_download_url // ""' <<<"$plan")"
    if [ "$checksum" != valid ] && [ -n "$u" ]; then
        if (eng_download "$u" "$work/sum256") 2>/dev/null; then
            expected="$(eng_checksum_from_file "$work/sum256" "$name" 64)"
            [ -n "$expected" ] || eng_die "Checksum file for $name does not contain a SHA256 digest."
            actual="$(eng_sha256 "$file")"; algo=sha256
            [ "$expected" = "$actual" ] || eng_die "SHA256 checksum mismatch for $name. Expected: $expected, Actual: $actual"
            checksum=valid
        else
            checksum=unavailable
        fi
    fi
    u="$(jq -r '.verification_assets.sha512.browser_download_url // ""' <<<"$plan")"
    if [ -n "$u" ]; then
        if (eng_download "$u" "$work/sum512") 2>/dev/null; then
            local e512 a512
            e512="$(eng_checksum_from_file "$work/sum512" "$name" 128)"
            [ -n "$e512" ] || eng_die "Checksum file for $name does not contain a SHA512 digest."
            a512="$(eng_sha512 "$file")" || a512=""
            if [ -n "$a512" ]; then
                [ "$e512" = "$a512" ] || eng_die "SHA512 checksum mismatch for $name."
                checksum=valid
                [ -n "$algo" ] || { algo=sha512; expected="$e512"; actual="$a512"; }
            fi
        elif [ "$checksum" = not-provided ]; then
            checksum=unavailable
        fi
    fi

    u="$(jq -r '.verification_assets.sig.browser_download_url // ""' <<<"$plan")"
    if [ -n "$u" ]; then
        gpg=unavailable
        local keys="${LLVMUP_RELEASE_KEYS_FILE:-}"
        if command -v gpg >/dev/null 2>&1 && { [ -n "$keys" ] || [ -n "$keys_url" ]; }; then
            if (eng_download "$u" "$work/asset.sig") 2>/dev/null; then
                if [ -n "$keys" ]; then
                    [ -f "$keys" ] || eng_die "Release keys file does not exist: $keys"
                    cp "$keys" "$work/keys.asc"
                else
                    (eng_download "$keys_url" "$work/keys.asc") 2>/dev/null || true
                fi
                if [ -s "$work/keys.asc" ]; then
                    mkdir -p "$work/gnupg"; chmod 700 "$work/gnupg"
                    if gpg --batch --homedir "$work/gnupg" --import "$work/keys.asc" >/dev/null 2>&1; then
                        local st
                        if st="$(gpg --batch --homedir "$work/gnupg" --status-fd 1 --verify "$work/asset.sig" "$file" 2>/dev/null)" &&
                           grep -q '^\[GNUPG:\] VALIDSIG ' <<<"$st"; then
                            gpg=valid; fpr="$(grep '^\[GNUPG:\] VALIDSIG ' <<<"$st" | awk '{print $3}' | head -1)"
                            methods+=(gpg); ident="gpg:$fpr"
                        elif grep -q '^\[GNUPG:\] NO_PUBKEY ' <<<"$st"; then
                            gpg=unavailable
                        else
                            eng_die "GPG signature validation failed for $name (provider: $provider)."
                        fi
                    fi
                fi
            fi
        fi
    fi

    u="$(jq -r '.verification_assets.jsonl.browser_download_url // ""' <<<"$plan")"
    if [ -n "$u" ]; then
        att=unavailable
        if [ -n "$repo" ] && command -v gh >/dev/null 2>&1 && gh attestation verify --help >/dev/null 2>&1; then
            if (eng_download "$u" "$work/att.jsonl") 2>/dev/null; then
                local out
                if out="$(GH_TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}" gh attestation verify "$file" --repo "$repo" --bundle "$work/att.jsonl" 2>&1)"; then
                    att=valid; methods+=(sigstore); [ -n "$ident" ] || ident="github:$repo"
                elif grep -qiE 'auth|login|token' <<<"$out"; then
                    att=unavailable   # gh is present but cannot authenticate; not a verification failure
                else
                    eng_die "GitHub/Sigstore attestation validation failed for $name against $repo"
                fi
            fi
        fi
    fi

    if [ "$gpg" != valid ] && [ "$att" != valid ]; then
        if [ "$policy" = strict ]; then
            if [ "$origin_avail" != true ]; then
                eng_die "Strict verification failed: provider '$provider' does not publish cryptographic origin signatures or attestations upstream (only checksums)."
            fi
            eng_die "Strict verification requires a valid GPG signature or GitHub/Sigstore attestation for '$provider'."
        fi
        if [ ${#methods[@]} -eq 0 ]; then
            if [ "$checksum" = valid ]; then methods=(checksum-only); else methods=(unverified); fi
        fi
        if [ "$checksum" = valid ] && [ "$ENGINE_QUIET" != 1 ]; then
            : # The "Authenticity:" line of the installation summary says this once.
        elif [ "$checksum" = valid ]; then
            if [ "$gpg" = unavailable ] || [ "$att" = unavailable ]; then
                eng_warn "Integrity of $name verified ($algo), but its origin is not authenticated: a signature or attestation exists, but the verification tool or key data was unavailable (gpg=$gpg, attestation=$att)."
            else
                eng_warn "Integrity of $name verified ($algo), but its origin is not authenticated: upstream provides only checksums for this asset."
            fi
        else
            eng_warn "$name could not be verified: no digest, checksum, signature, or attestation was available."
        fi
    fi

    jq -n --arg policy "$policy" --arg p "$provider" --arg cs "$checksum" --arg algo "$algo" \
        --arg exp "${expected:+$algo:$expected}" --arg act "${actual:+$algo:$actual}" \
        --arg gpg "$gpg" --arg fpr "$fpr" --arg att "$att" --arg ident "$ident" \
        --args '{policy:$policy, provider:$p, checksum:$cs, checksum_algorithm:$algo, expected_digest:$exp,
                 actual_digest:$act, gpg:$gpg, gpg_fingerprint:$fpr, attestation:$att, authenticode:"not-applicable",
                 methods:$ARGS.positional, authenticated_identity:(if $ident == "" then null else $ident end), scope:"archive"}' \
        "${methods[@]}"
}

# ---------------------------------------------------------------------------------------------
# Extraction, staging, discovery, manifest
# ---------------------------------------------------------------------------------------------

eng_check_tree() {
    # Reject links that escape the staging root.
    local root="$1" l t
    local real_root
    real_root="$(cd "$root" && pwd -P)"
    while IFS= read -r -d '' l; do
        t="$(readlink "$l")"
        case "$t" in
            /*) eng_die "Unsafe absolute link in archive: ${l#"$root"/} -> $t" ;;
        esac
        local dir resolved
        dir="$(cd "$(dirname "$l")" && pwd -P)"
        resolved="$dir/$t"
        # Normalize ".." segments lexically.
        resolved="$(printf '%s' "$resolved" | awk -F/ '{n=0; for(i=1;i<=NF;i++){ if($i==""||$i==".") continue; if($i==".."){ if(n>0) n--; continue } s[++n]=$i } o=""; for(i=1;i<=n;i++) o=o"/"s[i]; print (o==""?"/":o)}')"
        case "$resolved/" in
            "$real_root"/*) ;;
            *) eng_die "Unsafe link escaping staging root: ${l#"$root"/} -> $t" ;;
        esac
    done < <(find "$root" -type l -print0)
}

eng_extract() {
    # eng_extract <archive> <dest> <extractor>
    local arc="$1" dest="$2" ext="${3:-${LLVMUP_EXTRACTOR:-auto}}"
    local raw="$dest.raw-$$"
    rm -rf "$raw"; mkdir -p "$raw"
    local fmt
    case "$arc" in
        *.tar.xz|*.txz) fmt=tar.xz ;;
        *.tar.zst|*.tzst) fmt=tar.zst ;;
        *.tar.gz|*.tgz) fmt=tar.gz ;;
        *.tar) fmt=tar ;;
        *.zip) fmt=zip ;;
        *.7z) fmt=7z ;;
        *) rm -rf "$raw"; eng_die "Unsupported archive format: $arc" ;;
    esac
    local sz=""
    sz="$(eng_find_7z 2>/dev/null)" || sz=""
    if [ "$ext" = auto ]; then
        case "$fmt" in
            tar.xz) if eng_tar_supports xz; then ext=tar; elif [ -n "$sz" ]; then ext=7z; else ext=none; fi ;;
            tar.zst) if eng_tar_supports zstd; then ext=tar; else ext=none; fi ;;
            tar.gz|tar) ext=tar ;;
            zip) if command -v unzip >/dev/null 2>&1; then ext=zip; elif [ -n "$sz" ]; then ext=7z; elif [ "$(eng_tar_flavor)" = bsd ]; then ext=tar; else ext=none; fi ;;
            7z) if [ -n "$sz" ]; then ext=7z; else ext=none; fi ;;
        esac
        [ "$ext" != none ] || { rm -rf "$raw"; eng_die "No extractor available for .$fmt archives on this host."; }
    fi
    local rc=0 errlog
    # Extractors can print one line per file when something goes wrong; keep that out of the way and
    # report the cause once.
    errlog="$(mktemp "${TMPDIR:-/tmp}/llvmup-extract.XXXXXX" 2>/dev/null)" || errlog=/dev/null
    case "$ext" in
        tar)
            case "$fmt" in
                tar.xz) eng_tar_supports xz || { rm -rf "$raw"; eng_die "Requested extractor 'tar' cannot decompress xz."; } ;;
                tar.zst) eng_tar_supports zstd || { rm -rf "$raw"; eng_die "Requested extractor 'tar' cannot decompress zstd."; } ;;
                zip|7z) [ "$(eng_tar_flavor)" = bsd ] || { rm -rf "$raw"; eng_die "Extractor 'tar' cannot handle .$fmt"; } ;;
            esac
            if [ "$fmt" = tar.zst ] && [ "$(eng_tar_flavor)" = gnu ]; then
                # LLVM .tar.zst assets use a 1 GiB window (windowLog 30): zstd refuses it without --long.
                tar -I 'zstd -d --long=31' -xf "$arc" -C "$raw" --no-same-owner 2>>"$errlog" || rc=$?
            else
                tar -xf "$arc" -C "$raw" --no-same-owner 2>>"$errlog" || rc=$?
            fi ;;
        zip)
            [ "$fmt" = zip ] || { rm -rf "$raw"; eng_die "Extractor 'zip' only supports .zip archives"; }
            command -v unzip >/dev/null 2>&1 || { rm -rf "$raw"; eng_die "Requested extractor 'zip' (unzip) is not available."; }
            unzip -q "$arc" -d "$raw" 2>>"$errlog" || rc=$? ;;
        7z)
            [ -n "$sz" ] || { rm -rf "$raw"; eng_die "Requested extractor '7z' is not available."; }
            if [ "$fmt" = tar.xz ] || [ "$fmt" = tar.gz ]; then
                "$sz" x -so -bd "$arc" 2>>"$errlog" | "$sz" x -si -ttar -bd -bso0 -y "-o$raw" 2>>"$errlog" || rc=$?
            else
                "$sz" x -bd -bso0 -y "-o$raw" "$arc" 2>>"$errlog" || rc=$?
            fi ;;
        python)
            eng_require python3 'archive extraction'
            python3 "$ENGINE_ROOT/libexec/llvmup-extract.py" extract "$arc" "$raw" 2>>"$errlog" || rc=$? ;;
        *) rm -rf "$raw"; eng_die "Invalid extractor '$ext'. Expected auto, 7z, tar, zip, or python." ;;
    esac
    if [ "$rc" -ne 0 ]; then
        rm -rf "$raw"
        if grep -qi 'no space left on device' "$errlog" 2>/dev/null; then
            [ "$errlog" = /dev/null ] || rm -f "$errlog"
            eng_die "Extraction failed: there is no space left on the device holding $(dirname "$dest"). Free some disk space and try again (a full LLVM toolchain needs several GB)."
        fi
        local detail=""
        [ "$errlog" = /dev/null ] || detail="$(head -n 3 "$errlog" 2>/dev/null)"
        [ "$errlog" = /dev/null ] || rm -f "$errlog"
        eng_die "Extraction failed ($ext, exit $rc): $arc${detail:+
$detail}"
    fi
    [ "$errlog" = /dev/null ] || rm -f "$errlog"
    if [ -z "$(ls -A "$raw")" ]; then rm -rf "$raw"; eng_die "Extraction produced no files: $arc"; fi
    eng_check_tree "$raw" || { rm -rf "$raw"; exit 1; }

    # Unwrap a single top-level directory (directory rename, no copy).
    rm -rf "$dest"
    local entries=("$raw"/* "$raw"/.[!.]*)
    local real=()
    local e
    for e in "${entries[@]}"; do [ -e "$e" ] || [ -L "$e" ] && real+=("$e"); done
    if [ ${#real[@]} -eq 1 ] && [ -d "${real[0]}" ] && [ ! -L "${real[0]}" ]; then
        mv "${real[0]}" "$dest"; rm -rf "$raw"
    else
        local top
        for top in mingw64 mingw32; do
            if [ -d "$raw/$top/bin" ]; then mv "$raw/$top" "$dest"; rm -rf "$raw"; ENG_EXTRACTOR="$ext"; return 0; fi
        done
        mv "$raw" "$dest"
    fi
    ENG_EXTRACTOR="$ext"
}

eng_find_rel() {
    # eng_find_rel <root> <rel-without-ext>... -> first existing relative path (with extension)
    local root="$1"; shift
    local r v
    for r in "$@"; do
        for v in "$r" "$r.exe" "$r.cmd"; do
            if [ -f "$root/$v" ]; then printf '%s\n' "$v"; return 0; fi
        done
    done
    return 1
}

eng_discover() {
    # eng_discover <root> <provider> -> {"tools":{...},"capabilities":{...}}
    local root="$1" provider="$2"
    local args=() k v
    local -a keys=(
        "clang:bin/clang" "clang++:bin/clang++" "clang-cl:bin/clang-cl"
        "lld-link:bin/lld-link" "ld.lld:bin/ld.lld" "lld:bin/lld" "ld:bin/ld"
        "llvm-ar:bin/llvm-ar" "ar:bin/ar" "llvm-ranlib:bin/llvm-ranlib" "ranlib:bin/ranlib"
        "gcc-ar:bin/gcc-ar" "gcc-ranlib:bin/gcc-ranlib" "gcc-nm:bin/gcc-nm"
        "nm:bin/nm" "llvm-nm:bin/llvm-nm" "strip:bin/strip" "llvm-strip:bin/llvm-strip"
        "objcopy:bin/objcopy" "llvm-objcopy:bin/llvm-objcopy" "dlltool:bin/dlltool" "llvm-dlltool:bin/llvm-dlltool"
        "llvm-windres:bin/llvm-windres" "windres:bin/windres" "llvm-rc:bin/llvm-rc"
        "llvm-config:bin/llvm-config" "clangd:bin/clangd" "clang-format:bin/clang-format" "clang-tidy:bin/clang-tidy"
        "lldb:bin/lldb" "gdb:bin/gdb" "pkgconf:bin/pkgconf" "pkg-config:bin/pkg-config"
        "cmake:bin/cmake" "ninja:bin/ninja" "mingw32-make:bin/mingw32-make" "gfortran:bin/gfortran"
    )
    for k in "${keys[@]}"; do
        if v="$(eng_find_rel "$root" "${k#*:}")"; then args+=(--arg "t_${k%%:*}" "$v"); fi
    done
    local gcc gxx
    gcc="$(eng_find_rel "$root" bin/gcc)" || gcc=""
    gxx="$(eng_find_rel "$root" bin/g++)" || gxx=""
    local libclang
    libclang="$(eng_find_rel "$root" bin/libclang.dll lib/libclang.dll lib/libclang.so lib/libclang.dylib)" || libclang=""

    # Target-prefixed wrappers (llvm-mingw / winlibs): <triple>-clang, <triple>-gcc, ...
    local wrappers='{}' triple suf w
    if [ -d "$root/bin" ]; then
        while IFS= read -r triple; do
            local tw='{}'
            for suf in clang clang++ ar ranlib windres ld gcc g++ nm strip dlltool objcopy; do
                if w="$(eng_find_rel "$root" "bin/$triple-$suf")"; then tw="$(jq -c --arg k "$suf" --arg v "$w" '. + {($k): $v}' <<<"$tw")"; fi
            done
            wrappers="$(jq -c --arg t "$triple" --argjson tw "$tw" '. + {($t): $tw}' <<<"$wrappers")"
        done < <(cd "$root/bin" && ls -1 2>/dev/null | sed -n 's/^\([a-z0-9_]*-w64-mingw32\)-clang\(\.exe\)\{0,1\}$/\1/p' | sort -u)
    fi

    jq -n "${args[@]}" --arg gcc "$gcc" --arg gxx "$gxx" --arg prov "$provider" --arg libclang "$libclang" \
        --argjson wrappers "$wrappers" '
        ($ARGS.named | to_entries | map(select(.key | startswith("t_"))) | map({key: (.key | ltrimstr("t_")), value}) | from_entries) as $t
        | ($prov == "llvm-mingw") as $gccIsWrapper
        | ($t
           + (if $gcc != "" then (if $gccIsWrapper then {gcc_wrapper: $gcc} else {gcc: $gcc} end) else {} end)
           + (if $gxx != "" then (if $gccIsWrapper then {gxx_wrapper: $gxx} else {"g++": $gxx} end) else {} end)
           + (if $libclang != "" then {libclang: $libclang} else {} end)
           + (if ($wrappers | length) > 0 then {target_wrappers: $wrappers} else {} end)) as $tools
        | {
            tools: $tools,
            capabilities: {
              compilers: ([if $t.clang then "clang" else empty end] + [if ($gcc != "" and ($gccIsWrapper | not)) then "gcc" else empty end]),
              linkers: [("lld-link", "ld.lld", "lld", "ld") as $l | select($t[$l]) | $l],
              resource_compilers: [("llvm-windres", "windres", "llvm-rc") as $r | select($t[$r]) | $r],
              debuggers: [("lldb", "gdb") as $d | select($t[$d]) | $d],
              has_llvm_config: ($t["llvm-config"] != null),
              has_libclang: ($libclang != ""),
              has_clangd: ($t.clangd != null),
              multi_target: (($wrappers | length) > 1),
              discovered_targets: ($wrappers | keys)
            }
          }'
}

eng_write_manifest() {
    local root="$1" plan="$2" name="$3" ver="$4" disc="$5"
    jq -n --argjson p "$plan" --argjson d "$disc" --argjson v "$ver" --arg name "$name" \
        --arg now "$(eng_now)" --arg ext "${ENG_EXTRACTOR:-}" --argjson hit "${ENG_CACHE_HIT:-0}" '
        ($p.supported_targets + $d.capabilities.discovered_targets | unique) as $targets
        | {
            schema: 1, install_kind:"prebuilt", plan_hash:$p.plan_hash, id: $p.canonical_id, install_name: $name, origin: "managed", provider: $p.provider,
            provider_release: $p.release_tag, provider_revision: $p.revision, llvm_version: $p.llvm_version,
            gcc_version: $p.gcc_version, mingw_version: $p.mingw_version, host: $p.host,
            supported_targets: ([$p.supported_targets[]] + ($d.capabilities.discovered_targets - $p.supported_targets)),
            default_target: $p.default_target, variant: $p.variant, tools: $d.tools, capabilities: $d.capabilities,
            asset: ($p.asset | del(.format) + {format: $p.asset.format}), verification: $v, installed_at: $now,
            installation: {extractor: $ext, cache_hit: ($hit == 1), engine: "bash"}
          }' > "$root/.llvmup-toolchain.json" || return 1
    jq -n --argjson p "$plan" --argjson v "$ver" '{schema:1, version:$p.release_tag, provider:$p.provider, asset_name:$p.asset.name,
        asset_digest:$p.asset.digest, policy:$v.policy, checksum:$v.checksum, gpg:$v.gpg, attestation:$v.attestation,
        methods:($v.methods | join("+")), gpg_fingerprint:$v.gpg_fingerprint, authenticated_identity:$v.authenticated_identity}' \
        > "$root/.llvmup-verification.json"
}

# ---------------------------------------------------------------------------------------------
# Installed toolchain registry
# ---------------------------------------------------------------------------------------------

eng_read_manifest() {
    # eng_read_manifest <root> <install-name> [origin-override] -> manifest JSON with root_path
    local root="$1" name="$2" origin="${3:-}"
    [ -d "$root" ] || return 1
    if [ -f "$root/.llvmup-toolchain.json" ] && jq -e '.schema == 1' "$root/.llvmup-toolchain.json" >/dev/null 2>&1; then
        jq -c --arg n "$name" --arg r "$root" --arg o "$origin" '. + {install_name: $n, root_path: $r} + (if $o != "" then {origin: $o} else {} end)' "$root/.llvmup-toolchain.json"
        return 0
    fi
    # Legacy install: describe what is on disk; never invent provenance or verification.
    local disc ver="" version_pattern='([0-9]+\.[0-9]+\.[0-9]+)'
    disc="$(eng_discover "$root" official)"
    [[ "$name" =~ $version_pattern ]] && ver="${BASH_REMATCH[1]}"
    local o="${origin:-legacy}"
    [[ "$name" == source-* ]] && [ -z "$origin" ] && o=source
    jq -c -n --arg n "$name" --arg r "$root" --arg o "$o" --arg v "$ver" --argjson d "$disc" \
        --arg prov "$( [ "$o" = external ] && echo external || echo official )" '
        {schema:1, id:$n, install_name:$n, root_path:$r, origin:$o, provider:$prov, provider_release:$n, provider_revision:null,
         llvm_version:$v, gcc_version:null, mingw_version:null, host:{os:"unknown", arch:"unknown"},
         supported_targets:$d.capabilities.discovered_targets, default_target:($d.capabilities.discovered_targets[0] // ""),
         variant:{crt:"unknown", threads:"unknown", exceptions:"unknown", cxx_stdlib:"unknown", default_compiler:(if ($d.capabilities.compilers | index("clang")) then "clang" else ($d.capabilities.compilers[0] // "") end)},
         tools:$d.tools, capabilities:$d.capabilities, asset:{}, verification:{policy:"unknown", methods:"unverified", authenticated_identity:null, scope:"none"}}'
}

eng_all_toolchains() {
    # JSON array of manifests (managed + external)
    local tc d name items=()
    tc="$(eng_toolchains)"
    if [ -d "$tc" ]; then
        for d in "$tc"/*/; do
            [ -d "$d" ] || continue
            d="${d%/}"; name="$(basename "$d")"
            case "$name" in *.installing-*|*.backup-*|*.raw-*|*.staging-*) continue ;; esac
            items+=("$(eng_read_manifest "$d" "$name")")
        done
    fi
    local ext
    ext="$(eng_home)/external-toolchains.json"
    if [ -f "$ext" ]; then
        while IFS=$'\t' read -r name d; do
            [ -n "$name" ] || continue
            if [ -d "$d" ]; then
                items+=("$(eng_read_manifest "$d" "$name" external | jq -c '. + {external_registered: true}')")
            else
                items+=("$(jq -cn --arg n "$name" --arg r "$d" '{schema:1, id:$n, install_name:$n, root_path:$r, origin:"external-missing", provider:"external", llvm_version:"", tools:{}, capabilities:{compilers:[]}, missing_on_disk:true}')")
            fi
        done < <(jq -r '.toolchains // {} | to_entries[] | [.key, .value.path] | @tsv' "$ext")
    fi
    if [ ${#items[@]} -eq 0 ]; then echo '[]'; else printf '%s\n' "${items[@]}" | jq -cs '.'; fi
}

eng_resolve_installed() {
    # eng_resolve_installed <selector> [crt] -> manifest JSON (exit 3 when nothing matches; other failures print their own error and exit 1)
    local sel="$1" crt="${2:-}" all
    all="$(eng_all_toolchains)"
    local aliases
    aliases="$(eng_home)/aliases.json"
    if [ "${ENG_NO_ALIAS:-0}" != 1 ] && [ -f "$aliases" ] && jq -e --arg s "$sel" '.aliases[$s]' "$aliases" >/dev/null 2>&1; then
        local target target_id
        target="$(jq -r --arg s "$sel" '.aliases[$s].target_name' "$aliases")"
        target_id="$(jq -r --arg s "$sel" '.aliases[$s].target_id // ""' "$aliases")"
        local m
        m="$(jq -c --arg n "$target" --arg id "$target_id" --arg crt "$crt" '
            [.[] | select(.install_name == $n and (.missing_on_disk | not)
                and ($id == "" or .id == $id) and ($crt == "" or .variant.crt == $crt))]
            | if length == 1 then .[0] else empty end' <<<"$all")"
        [ -n "$m" ] || eng_die "Alias '$sel' no longer matches an installed toolchain at '$target'. Remove or update the alias."
        jq -c --arg a "$sel" '. + {resolved_via: ("alias:" + $a)}' <<<"$m"
        return 0
    fi
    local prov="" expr="$sel"
    if [[ "$sel" =~ $ENG_SELECTOR_PATTERN ]]; then
        prov="$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')"
        expr="${BASH_REMATCH[2]}"
    fi
    local exact
    exact="$(jq -c --arg s "$sel" --arg p "$prov" --arg c "$crt" '[.[] | select((.install_name == $s or .id == $s) and ($p == "" or .provider == $p) and ($c == "" or .variant.crt == $c))] | if length == 1 then .[0] else empty end' <<<"$all")"
    if [ -n "$exact" ]; then printf '%s\n' "$exact"; return 0; fi
    local cands
    cands="$(jq -c --arg p "$prov" --arg c "$crt" '[.[] | select((.missing_on_disk // false) | not) | select($p == "" or .provider == $p) | select($c == "" or .variant.crt == $c)]' <<<"$all")"
    local n i m matched=()
    n="$(jq 'length' <<<"$cands")"
    for ((i = 0; i < n; i++)); do
        m="$(jq -c ".[$i]" <<<"$cands")"
        local iname rel ver
        iname="$(jq -r '.install_name' <<<"$m")"; rel="$(jq -r '.provider_release // ""' <<<"$m")"; ver="$(jq -r '.llvm_version // ""' <<<"$m")"
        if [ "$iname" = "$expr" ] || [ "$rel" = "$expr" ]; then matched+=("$m"); continue; fi
        if [ -n "$ver" ] && eng_version_satisfies "$ver" "$expr" 2>/dev/null; then matched+=("$m"); fi
    done
    [ ${#matched[@]} -gt 0 ] || return 3
    local arr
    arr="$(printf '%s\n' "${matched[@]}" | jq -cs '.')"
    if [ -z "$prov" ] && [ "$(jq '[.[].provider] | unique | length' <<<"$arr")" -gt 1 ]; then
        {
            eng_err "'$sel' matches multiple providers."
            printf '\nMatching installations:\n' >&2
            jq -r '.[] | "  \(.install_name)  (\(.provider), LLVM \(.llvm_version // "?"))"' <<<"$arr" >&2
            printf '\nSpecify a provider or an installation name:\n' >&2
            local first_name p
            first_name="$(jq -r '.[0].install_name' <<<"$arr")"
            while IFS= read -r p; do
                [ -n "$p" ] && printf '  llvmup use %s\n' "$(eng_quote_sel "$p@$expr")" >&2
            done < <(jq -r '[.[].provider] | unique | .[:2][]' <<<"$arr")
            printf '  llvmup use %s\n' "$(eng_quote_sel "$first_name")" >&2
        }
        exit 1
    fi
    jq -c 'def num($s): ($s // "0" | tostring | split(".") | map(tonumber? // 0)); sort_by(num(.llvm_version)) | last' <<<"$arr"
}

eng_default_name() {
    local link
    link="$(eng_home)/default"
    [ -L "$link" ] || return 1
    basename "$(readlink "$link")"
}

eng_project_config() {
    # Prints the nearest .llvmup-config path
    local d="$PWD"
    while [ -n "$d" ]; do
        [ -f "$d/.llvmup-config" ] && { printf '%s\n' "$d/.llvmup-config"; return 0; }
        [ "$d" = / ] && break
        d="$(dirname "$d")"
    done
    return 1
}

eng_config_get() {
    # eng_config_get <file> <section> <key>
    awk -v sec="$2" -v key="$3" '
        /^[[:space:]]*[#;]/ { next }
        /^[[:space:]]*\[/ { s = $0; gsub(/^[[:space:]]*\[|\][[:space:]]*$/, "", s); cur = tolower(s); next }
        cur == sec {
            line = $0; i = index(line, "="); if (i == 0) next
            k = substr(line, 1, i - 1); v = substr(line, i + 1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", k); gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
            gsub(/^"|"$/, "", v); gsub(/^'"'"'|'"'"'$/, "", v)
            if (tolower(k) == key) { print v; exit }
        }' "$1"
}

# eng_effective <explicit-selector> -> TSV: origin\treason\tcompiler\ttarget\tmanifest-json
# ("-" marks an empty compiler/target). Parse it with eng_split_effective.
eng_split_effective() {
    IFS=$'\t' read -r EFF_ORIGIN EFF_REASON EFF_COMPILER EFF_TARGET EFF_MANIFEST <<<"$1"
    [ "$EFF_COMPILER" != - ] || EFF_COMPILER=""
    [ "$EFF_TARGET" != - ] || EFF_TARGET=""
}

eng_effective() {
    local sel="${1:-}" m=""
    if [ -n "$sel" ]; then
        m="$(eng_resolve_or_die "$sel")" || exit 1
        printf 'explicit\tExplicitly selected %s\t-\t-\t%s\n' "$sel" "$m"; return 0
    fi
    if [ -n "${LLVMUP_SESSION_OVERRIDE:-}" ] && m="$(eng_resolve_installed "$LLVMUP_SESSION_OVERRIDE" 2>/dev/null)"; then
        printf 'session-override\tSession override (%s)\t%s\t%s\t%s\n' "$LLVMUP_SESSION_OVERRIDE" "${LLVMUP_ACTIVE_COMPILER:--}" "${LLVMUP_ACTIVE_TARGET:--}" "$m"; return 0
    fi
    local cfg
    if [ "${LLVMUP_IGNORE_CONFIG:-0}" != 1 ] && cfg="$(eng_project_config)"; then
        local v p
        v="$(eng_config_get "$cfg" version default)"
        p="$(eng_config_get "$cfg" toolchain provider)"
        if [ -n "$v" ]; then
            local s="$v"; [ -z "$p" ] || s="$p@$v"
            if m="$(eng_resolve_installed "$s" "$(eng_config_get "$cfg" toolchain crt)" 2>/dev/null)"; then
                local cc tg
                cc="$(eng_config_get "$cfg" toolchain compiler)"; tg="$(eng_config_get "$cfg" toolchain target)"
                printf 'project-config\tProject config %s (%s)\t%s\t%s\t%s\n' "$cfg" "$s" "${cc:--}" "${tg:--}" "$m"; return 0
            fi
        fi
    fi
    if [ -n "${_ACTIVE_LLVM:-}" ] && m="$(eng_resolve_installed "$_ACTIVE_LLVM" 2>/dev/null)"; then
        printf 'active-session\tActive environment (%s)\t%s\t%s\t%s\n' "$_ACTIVE_LLVM" "${LLVMUP_ACTIVE_COMPILER:--}" "${LLVMUP_ACTIVE_TARGET:--}" "$m"; return 0
    fi
    local def
    if def="$(eng_default_name)" && m="$(eng_resolve_installed "$def" 2>/dev/null)"; then
        printf 'default\tGlobal default (%s)\t-\t-\t%s\n' "$def" "$m"; return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------------------------
# Environment delta (mirrors Get-LlvmEnvironmentDelta)
# ---------------------------------------------------------------------------------------------

# eng_delta <manifest> <target> <compiler> -> {"prepend_path":[...],"set":{...},"unset":[...]}
eng_delta() {
    local m="$1" target="${2:-}" compiler="${3:-}"
    local root
    root="$(jq -r '.root_path' <<<"$m")"
    [ -d "$root" ] || eng_die "Toolchain root directory does not exist: $root"
    # Target runtime directories (recipe layout.target_runtime_dirs) that exist for this toolchain.
    local rtd="[]" rp eff_target pat dir sdk_root=""
    if [ "$(eng_norm_os)" = macos ] && [ "$(jq -r '.provider' <<<"$m")" = official ]; then
        sdk_root="$(llvm-macos-sdk-root)"
    fi
    eff_target="${target:-$(jq -r '.default_target // ""' <<<"$m")}"
    if [ -n "$eff_target" ] && rp="$(eng_recipe_path "$(jq -r '.provider // "official"' <<<"$m")" 2>/dev/null)"; then
        while IFS= read -r pat; do
            [ -n "$pat" ] || continue
            dir="$root/${pat//\{target\}/$eff_target}"
            [ -d "$dir" ] && rtd="$(jq -c --arg d "$dir" '. + [$d]' <<<"$rtd")"
        done < <(jq -r '(.layout.target_runtime_dirs // [])[]' "$rp")
    fi
    jq -c --arg target "$target" --arg compiler "$compiler" --argjson rtd "$rtd" --arg sdk "$sdk_root" '
        . as $m
        | $m.root_path as $root
        | ($m.provider // "official") as $prov
        | (if $compiler != "" then ($compiler | ascii_downcase) elif ($m.variant.default_compiler // "") != "" then $m.variant.default_compiler else "clang" end) as $cc
        | (($m.capabilities.compilers // [])) as $avail
        | if ($avail | length) > 0 and ($avail | index($cc) | not) then
            error("Toolchain \($m.install_name) does not provide \($cc | ascii_upcase).\n\nAvailable compilers:\n  \($avail | join("\n  "))\n\nTo find installed toolchains with \($cc | ascii_upcase):\n  llvmup provides \($cc)")
          else . end
        | (if $target != "" then $target else ($m.default_target // "") end) as $tgt
        | if $target != "" and (($m.supported_targets // []) | length) > 0 and (($m.supported_targets | index($target)) | not) then
            error("Toolchain \($m.install_name) does not support target \($target).\n\nSupported targets:\n  \($m.supported_targets | join("\n  "))")
          else . end
        | ($m.tools // {}) as $t
        | (if $prov == "llvm-mingw" and $tgt != "" then ($t.target_wrappers[$tgt] // {}) else {} end) as $w
        | def abs($rel): if $rel == null or $rel == "" then null else $root + "/" + $rel end;
          def first_of($map; $keys): [ $keys[] as $k | $map[$k] | select(. != null) ][0];
          (if $cc == "gcc" then
             {CC: (first_of($w; ["gcc"]) // $t.gcc), CXX: (first_of($w; ["g++"]) // $t["g++"]),
              AR: first_of($t; ["gcc-ar", "ar"]), RANLIB: first_of($t; ["gcc-ranlib", "ranlib"]), NM: first_of($t; ["gcc-nm", "nm"]),
              STRIP: $t.strip, DLLTOOL: $t.dlltool, RC: $t.windres, LD: $t.ld}
           else
             {CC: (first_of($w; ["clang"]) // $t.clang), CXX: (first_of($w; ["clang++"]) // $t["clang++"]),
              AR: (first_of($w; ["ar"]) // first_of($t; ["llvm-ar", "ar"])), RANLIB: (first_of($w; ["ranlib"]) // first_of($t; ["llvm-ranlib", "ranlib"])),
              NM: (first_of($w; ["nm"]) // first_of($t; ["llvm-nm", "nm"])), STRIP: (first_of($w; ["strip"]) // first_of($t; ["llvm-strip", "strip"])),
              DLLTOOL: (first_of($w; ["dlltool"]) // first_of($t; ["llvm-dlltool", "dlltool"])),
              RC: (first_of($w; ["windres"]) // first_of($t; ["llvm-windres", "windres", "llvm-rc"])),
              LD: (first_of($w; ["ld"]) // (if $prov == "official" and ($root | test("^[A-Za-z]:")) then $t["lld-link"] else null end) // first_of($t; ["ld.lld", "lld"]))}
           end) as $tools
        | ((if $m.host.os=="macos" then ($tools|del(.LD)) else $tools end) + {WINDRES: (if (($tools.RC // "") | test("windres")) then $tools.RC else null end),
                     PKG_CONFIG: first_of($t; ["pkgconf", "pkg-config"]), LIBCLANG_PATH: $t.libclang,
                     LLVM_CONFIG_PATH: $t["llvm-config"]}) as $rels
        | ($rels | to_entries | map({key, value: abs(.value)})) as $resolved
        | {
            prepend_path: ($rtd + [$root + "/bin"]),
            set: (($resolved | map(select(.value != null)) | from_entries)
                  + (if (($m.llvm_version // "") | test("^[0-9]+\\.[0-9]+")) then
                       ((($m.llvm_version | split(".")[0] | tonumber) * 10 + ($m.llvm_version | split(".")[1] | tonumber)) as $mm
                        | {("LLVM_SYS_" + ($mm / 10 | floor * 10 | tostring) + "_PREFIX"): $root,
                           ("LLVM_SYS_" + ($mm | tostring) + "_PREFIX"): $root})
                     else {} end)
                  + {_ACTIVE_LLVM: $m.install_name, _ACTIVE_LLVM_PATH: $root, LLVMUP_ACTIVE_VERSION: $m.install_name,
                     LLVMUP_ACTIVE_PATH: $root, LLVMUP_ACTIVE_ID: ($m.id // $m.install_name), LLVMUP_ACTIVE_PROVIDER: $prov,
                     LLVMUP_ACTIVE_COMPILER: $cc}
                  + (if $tgt != "" then {LLVMUP_ACTIVE_TARGET: $tgt} else {} end)
                  + (if $sdk != "" then {SDKROOT: $sdk} else {} end)),
            unset: (($resolved | map(select(.value == null) | .key)) + (if $tgt == "" then ["LLVMUP_ACTIVE_TARGET"] else [] end))
          }' <<<"$m" 2> >(sed 's/^jq: error (at <stdin>:[0-9]*): /Error: /' >&2)
}

eng_print_delta() {
    # eng_print_delta <delta> <format>
    local d="$1" fmt="${2:-shell}"
    case "$fmt" in
        json) jq '{schema: 1} + .' <<<"$d" ;;
        shell|sh|bash|zsh)
            local k v p
            while IFS= read -r k; do printf 'unset %s\n' "$k"; done < <(jq -r '.unset[]' <<<"$d")
            while IFS= read -r -d '' k && IFS= read -r -d '' v; do
                printf 'export %s=%q\n' "$k" "$v"
            done < <(jq -j '.set | to_entries[] | .key, "\u0000", .value, "\u0000"' <<<"$d")
            p="$(jq -r '.prepend_path | join(":")' <<<"$d")"
            [ -z "$p" ] || printf 'export PATH=%q:"$PATH"\n' "$p"
            ;;
        github)
            [ -n "${GITHUB_PATH:-}" ] && [ -n "${GITHUB_ENV:-}" ] || eng_die "GITHUB_PATH and GITHUB_ENV are required for github format"
            jq -e 'all((.prepend_path[],.set[]); test("[\r\n]")|not)' <<<"$d" >/dev/null || eng_die "Invalid multiline environment value"
            # Each GITHUB_PATH line is prepended to PATH: write in reverse to keep the delta's order.
            jq -r '.prepend_path | reverse | .[]' <<<"$d" >> "$GITHUB_PATH"
            jq -r '.set | to_entries[] | select(.key | startswith("_") | not) | "\(.key)=\(.value)"' <<<"$d" >> "$GITHUB_ENV"
            ;;
        *) eng_die "Unsupported env format: $fmt (expected shell, github, or json)" ;;
    esac
}

eng_apply_delta_to_process() {
    # Apply a delta to the current (child) process environment without eval.
    local d="$1" k v
    while IFS= read -r k; do unset "$k"; done < <(jq -r '.unset[]' <<<"$d")
    while IFS= read -r -d '' k && IFS= read -r -d '' v; do
        export "$k=$v"
    done < <(jq -j '.set | to_entries[] | .key, "\u0000", .value, "\u0000"' <<<"$d")
    local p
    p="$(jq -r '.prepend_path | join(":")' <<<"$d")"
    [ -z "$p" ] || export PATH="$p:$PATH"
}

eng_resolve_exe() {
    # eng_resolve_exe <command> <delta> <manifest>
    local cmd="$1" d="$2" m="$3"
    case "$cmd" in
        */*) printf '%s\n' "$cmd"; return 0 ;;
    esac
    local mapped=""
    case "$cmd" in
        cc) mapped="$(jq -r '.set.CC // ""' <<<"$d")" ;;
        c++|cxx) mapped="$(jq -r '.set.CXX // ""' <<<"$d")" ;;
        ld) mapped="$(jq -r '.set.LD // ""' <<<"$d")" ;;
    esac
    if [ -n "$mapped" ] && [ -f "$mapped" ]; then printf '%s\n' "$mapped"; return 0; fi
    local rel
    # With a target selected, a known tool resolves to the distribution's target wrapper
    # (llvm-mingw: clang -> x86_64-w64-mingw32-clang, which sets the target and sysroot).
    rel="$(jq -r --arg k "$cmd" --arg t "$(jq -r '.set.LLVMUP_ACTIVE_TARGET // ""' <<<"$d")" \
        'if $t != "" then (.tools.target_wrappers[$t][$k] // empty | strings) else empty end' <<<"$m")"
    if [ -z "$rel" ]; then rel="$(jq -r --arg k "$cmd" '.tools[$k] // empty | strings' <<<"$m")"; fi
    if [ -n "$rel" ]; then
        local root
        root="$(jq -r '.root_path' <<<"$m")"
        [ -f "$root/$rel" ] && { printf '%s\n' "$root/$rel"; return 0; }
    fi
    local p
    p="$(jq -r '.prepend_path | join(":")' <<<"$d")"
    PATH="$p:$PATH" command -v "$cmd" 2>/dev/null && return 0
    eng_die "Executable '$cmd' was not found in toolchain '$(jq -r '.install_name' <<<"$m")' or PATH."
}

# ---------------------------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------------------------

ENG_OPT_PROVIDER="" ENG_OPT_RELEASE="" ENG_OPT_CRT="" ENG_OPT_THREADS="" ENG_OPT_TARGET="" ENG_OPT_COMPILER=""
ENG_OPT_PLATFORM="" ENG_OPT_ARCH="" ENG_OPT_NAME="" ENG_OPT_FORMAT="" ENG_OPT_VERIFY="" ENG_OPT_EXTRACTOR=""
ENG_OPT_FORCE=0 ENG_OPT_INSTALL=0 ENG_OPT_LOCKED=0 ENG_OPT_CONFIG=0 ENG_OPT_JSON=0 ENG_OPT_OUTPUT="" ENG_OPT_TOOLCHAIN="" ENG_OPT_PROFILE=""
ENG_OPT_COMPONENTS=()
ENG_OPT_STRIP=0
ENG_OPT_DEFAULT=0
VERBOSE=0
ENG_POSITIONAL=()

install_mode=prebuilt source_profile= source_components= source_targets=X86 source_jobs=auto source_links=auto
eng_parse_common() {
    ENG_POSITIONAL=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --from-source|--fallback-to-source)
                [ "$install_mode" = prebuilt ] || eng_die "Conflicting installation modes"
                if [ "$1" = --from-source ]; then install_mode=source; else install_mode=auto; fi
                shift ;;
            --source-profile) source_profile=${2:?}; shift 2 ;;
            --source-components) source_components=${2:?}; shift 2 ;;
            --source-targets) source_targets=${2:?}; shift 2 ;;
            --source-jobs) source_jobs=${2:?}; shift 2 ;;
            --source-link-jobs) source_links=${2:?}; shift 2 ;;
            --provider) ENG_OPT_PROVIDER="${2:?--provider requires a value}"; shift 2 ;;
            --release) ENG_OPT_RELEASE="${2:?--release requires a value}"; shift 2 ;;
            --crt) ENG_OPT_CRT="$(printf '%s' "${2:?--crt requires a value}" | tr '[:upper:]' '[:lower:]')"; shift 2 ;;
            --threads) ENG_OPT_THREADS="${2:?--threads requires a value}"; shift 2 ;;
            --target) ENG_OPT_TARGET="${2:?--target requires a value}"; shift 2 ;;
            --compiler) ENG_OPT_COMPILER="$(printf '%s' "${2:?--compiler requires a value}" | tr '[:upper:]' '[:lower:]')"; shift 2 ;;
            --platform) ENG_OPT_PLATFORM="${2:?--platform requires a value}"; shift 2 ;;
            --arch|--architecture) ENG_OPT_ARCH="${2:?--arch requires a value}"; shift 2 ;;
            --name|-n) ENG_OPT_NAME="${2:?--name requires a value}"; shift 2 ;;
            --format) ENG_OPT_FORMAT="${2:?--format requires a value}"; shift 2 ;;
            --verify) ENG_OPT_VERIFY="${2:?--verify requires a value}"; shift 2 ;;
            --extractor) ENG_OPT_EXTRACTOR="${2:?--extractor requires a value}"; shift 2 ;;
            --profile|-p) ENG_OPT_PROFILE="${2:?--profile requires a value}"; shift 2 ;;
            --component) ENG_OPT_COMPONENTS+=("${2:?--component requires a value}"); shift 2 ;;
            --strip) ENG_OPT_STRIP=1; shift ;;
            --default|-d) ENG_OPT_DEFAULT=1; shift ;;
            --verbose|-v) VERBOSE=1; shift ;;
            --output|-o) ENG_OPT_OUTPUT="${2:?--output requires a value}"; shift 2 ;;
            --toolchain) ENG_OPT_TOOLCHAIN="${2:?--toolchain requires a value}"; shift 2 ;;
            --force) ENG_OPT_FORCE=1; shift ;;
            --install) ENG_OPT_INSTALL=1; shift ;;
            --locked) ENG_OPT_LOCKED=1; shift ;;
            --config) ENG_OPT_CONFIG=1; shift ;;
            --json) ENG_OPT_JSON=1; shift ;;
            --explain) ENG_OPT_EXPLAIN=1; shift ;;
            --no-cache) ENG_NO_CACHE=1; shift ;;
            --quiet|-q) ENGINE_QUIET=1; shift ;;
            --) shift; ENG_POSITIONAL+=(--); ENG_POSITIONAL+=("$@"); break ;;
            -*) eng_die "Unknown option: $1" ;;
            *) ENG_POSITIONAL+=("$1"); shift ;;
        esac
    done
    if [ "$install_mode" = source ] && { [ -n "$ENG_OPT_PROFILE" ] || [ "${#ENG_OPT_COMPONENTS[@]}" -gt 0 ]; }; then
        [ -z "$source_profile$source_components" ] || eng_die "Conflicting source selections"
        source_profile=$ENG_OPT_PROFILE
        source_components="${ENG_OPT_COMPONENTS[*]}"
    elif [ "$install_mode" = prebuilt ] && [ "$source_profile$source_components$source_targets$source_jobs$source_links" != X86autoauto ]; then
        eng_die "Source settings require --from-source or --fallback-to-source"
    fi
}

cmd_resolve() {
    eng_parse_common "$@"
    [ "${#ENG_POSITIONAL[@]}" -le 1 ] || eng_die "Only one version selector is allowed"
    local sel="${ENG_POSITIONAL[0]:-latest}" prov expr split
    if [ "${ENG_OPT_CONFIG:-0}" -eq 1 ]; then
        local cfg
        cfg="$(eng_project_config)" || eng_die "No .llvmup-config file found"
        eng_load_config_request "$cfg"
        [ "$CFG_KIND" = prebuilt ] || eng_die "Project requests a source build ($CFG_EXPR); there is no remote asset to resolve."
        prov="$CFG_PROVIDER"; expr="$CFG_EXPR"
        ENG_OPT_RELEASE="${ENG_OPT_RELEASE:-$CFG_RELEASE}"; ENG_OPT_CRT="${ENG_OPT_CRT:-$CFG_CRT}"
        ENG_OPT_THREADS="${ENG_OPT_THREADS:-$CFG_THREADS}"; ENG_OPT_TARGET="${ENG_OPT_TARGET:-$CFG_TARGET}"
    else
        split="$(eng_split_selector "$sel" "$ENG_OPT_PROVIDER")" || exit 1
        IFS=$'\t' read -r prov expr <<<"$split"
    fi
    prov="${prov:-official}"; expr="${expr:-latest}"
    local plan
    plan="$(eng_resolve_plan "$prov" "$expr" "$ENG_OPT_RELEASE" "$ENG_OPT_CRT" "$ENG_OPT_THREADS" \
        "$(eng_norm_os "$ENG_OPT_PLATFORM")" "$(eng_norm_arch "$ENG_OPT_ARCH")" "$ENG_OPT_TARGET")" || exit 1
    case "${ENG_OPT_FORMAT:-tag}" in
        tag) jq -r '.release_tag' <<<"$plan" ;;
        json)
            jq '{install_kind:(.install_kind // "prebuilt"), plan_hash, source_commit, fallback_reason, provider, release: .release_tag, version: .release_tag, llvm_version, gcc_version, mingw_version, canonical_id,
                 asset_name: .asset.name, asset_url: .asset.url, asset_digest: .asset.digest, asset_id: .asset.id,
                 signature_url: (.verification_assets.sig.browser_download_url // ""),
                 checksum_url: (.verification_assets.sha256.browser_download_url // .verification_assets.sha512.browser_download_url // ""),
                 attestation_url: (.verification_assets.jsonl.browser_download_url // ""),
                 platform: .host.os, architecture: .host.arch, crt: .variant.crt, target: .default_target}' <<<"$plan" ;;
        plan) printf '%s\n' "$plan" ;;
        *) eng_die "--format must be tag, json, or plan" ;;
    esac
}

# eng_acquire_lock <lockdir> <name>: atomic mkdir lock that records its owner; a lock left by a
# process that no longer exists (killed, power loss) is reclaimed instead of blocking forever.
eng_acquire_lock() {
    local lock="$1" name="$2" owner reclaim="$1.reclaim"
    if mkdir "$lock" 2>/dev/null; then printf '%s\n' "${BASHPID:-$$}" > "$lock/pid"; return; fi
    owner="$(cat "$lock/pid" 2>/dev/null || true)"
    if [[ "$owner" =~ ^[1-9][0-9]*$ ]] && ! kill -0 "$owner" 2>/dev/null && mkdir "$reclaim" 2>/dev/null; then
        if [ "$(cat "$lock/pid" 2>/dev/null)" = "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then
            eng_warn "Removing a stale lock of '$name' left by process $owner."
            rm -f -- "$lock/pid"
            rmdir -- "$lock"
        fi
        rmdir -- "$reclaim"
        if mkdir "$lock" 2>/dev/null; then printf '%s\n' "${BASHPID:-$$}" > "$lock/pid"; return; fi
    fi
    eng_die "Another llvmup operation is currently installing or modifying '$name' ($lock)."
}

# eng_repair_interrupted <toolchains> <name> (lock held): restore the backup of an interrupted
# replacement when the installation is missing; remove staging leftovers. Mirrors PowerShell.
eng_repair_interrupted() {
    local tc="$1" name="$2" d suffix transaction
    for transaction in "$tc/.$name.llvmup-txn."*; do
        [ -d "$transaction" ] && [ ! -L "$transaction" ] || continue
        suffix="${transaction##*.llvmup-txn.}"
        [[ "$suffix" =~ ^[[:alnum:]]{8}$ ]] || continue
        if [ -d "$transaction/previous" ] && [ ! -e "$tc/$name" ]; then
            mv -- "$transaction/previous" "$tc/$name" || return 1
            eng_warn "Restored '$name' from the backup of an interrupted replacement."
        fi
        [ -e "$transaction/previous" ] || rm -rf -- "$transaction"
    done
    for d in "$tc/$name".backup-*; do
        [ -d "$d" ] || continue
        suffix="${d##*.backup-}"
        [[ "$suffix" =~ ^[0-9]+$ ]] || continue
        if [ ! -e "$tc/$name" ]; then
            mv -- "$d" "$tc/$name" || return 1
            eng_warn "Restored '$name' from the backup of an interrupted replacement."
        fi
    done
    for d in "$tc/$name".installing-*; do
        [ -d "$d" ] || continue
        suffix="${d##*.installing-}"
        if [[ "$suffix" =~ ^[0-9]+$ ]] && [ ! -f "$d/.llvmup-toolchain.json" ] &&
           [ ! -x "$d/bin/clang" ] && [ ! -x "$d/bin/gcc" ]; then
            rm -rf -- "$d"
        fi
    done
    return 0
}

cmd_install() (
    eng_parse_common "$@"
    [ "${#ENG_POSITIONAL[@]}" -le 1 ] || eng_die "Only one version selector is allowed"
    local sel="${ENG_POSITIONAL[0]:-latest}" prov expr split
    split="$(eng_split_selector "$sel" "$ENG_OPT_PROVIDER")" || exit 1
    IFS=$'\t' read -r prov expr <<<"$split"
    prov="${prov:-official}"; expr="${expr:-latest}"
    local os arch policy plan
    os="$(eng_norm_os "$ENG_OPT_PLATFORM")"; arch="$(eng_norm_arch "$ENG_OPT_ARCH")"
    [ "$os" = "$(eng_norm_os)" ] || eng_die "Cannot install a toolchain for host '$os' on $(eng_norm_os); use 'resolve --platform' to inspect it."
    if [ "$prov" = official ]; then
        local SCRIPT_DIR="$ENGINE_ROOT" PROFILE="$ENG_OPT_PROFILE" STRIP="$ENG_OPT_STRIP"
        local COMPONENTS=("${ENG_OPT_COMPONENTS[@]}")
        source "$ENGINE_ROOT/libexec/llvmup-selection.sh"
        llvm_selection_init || exit 1
        if [ "$LLVM_SELECTION_ENABLED" -eq 1 ] && [ "$install_mode" != source ]; then
            [ "$os" = linux ] || eng_die 'Selective installation supports Linux in the Bash engine.'
            [ "${ENG_OPT_EXTRACTOR:-auto}" = auto ] || eng_die 'Selective installation uses the selection engine; omit --extractor.'
        fi
    elif { [ -n "$ENG_OPT_PROFILE" ] && [ "$ENG_OPT_PROFILE" != full ]; } ||
         [ "${#ENG_OPT_COMPONENTS[@]}" -gt 0 ] || [ "$ENG_OPT_STRIP" -eq 1 ]; then
        eng_die "Provider '$prov' supports only full, unstripped installations."
    fi
    policy="$(eng_policy "$ENG_OPT_VERIFY")" || exit 1
    plan="$(eng_resolve_plan "$prov" "$expr" "$ENG_OPT_RELEASE" "$ENG_OPT_CRT" "$ENG_OPT_THREADS" "$os" "$arch" "$ENG_OPT_TARGET")" || exit 1
    if [ -n "${LLVMUP_EXPECTED_PLAN_HASH:-}" ]; then
        [ "$(jq -r .plan_hash <<<"$plan")" = "$LLVMUP_EXPECTED_PLAN_HASH" ] || eng_die "Resolved installation plan changed"
    fi
    if [ -n "${locked_entry:-}" ]; then
        jq -e --argjson entry "$locked_entry" '
            .canonical_id == $entry.canonical_id and
            .asset.name == $entry.asset.name and
            (($entry.asset.id // "" | tostring) as $id | $id == "" or (.asset.id | tostring) == $id)
        ' <<<"$plan" >/dev/null || eng_die "Locked asset '$(jq -r '.asset.name' <<<"$locked_entry")' differs from the resolved installation identity. Update the lockfile with 'llvmup config lock'."
    fi
    local locked_digest= up
    if [ -n "${locked_entry:-}" ]; then
        locked_digest="$(jq -r '.asset.digest // ""' <<<"$locked_entry")"
    fi
    if [ -n "${LLVMUP_EXPECTED_ASSET_JSON:-}" ]; then
        jq -e --argjson expected "$LLVMUP_EXPECTED_ASSET_JSON" '
            .canonical_id == $expected.canonical_id and .release_tag == $expected.release and
            .asset.name == $expected.asset_name and .asset.id == $expected.asset_id and
            .asset.digest == $expected.asset_digest
        ' <<<"$plan" >/dev/null || eng_die 'Resolved asset changed since the installation was planned.'
    fi
    if [ -n "$locked_digest" ]; then
        up="$(jq -r '.asset.digest // ""' <<<"$plan")"
        [ -z "$up" ] || [ "$up" = "$locked_digest" ] || eng_die "Locked digest $locked_digest differs from the upstream digest $up."
        plan="$(jq -c --arg d "$locked_digest" '.asset.digest = $d' <<<"$plan")"
    fi
    if [ -n "$ENG_OPT_COMPILER" ]; then plan="$(jq -c --arg c "$ENG_OPT_COMPILER" '.variant.default_compiler = $c' <<<"$plan")"; fi

    local name tc dest
    name="${ENG_OPT_NAME:-$(jq -r '.canonical_id' <<<"$plan")}"
    case "$name" in ""|.*|*/*|*\\*|*$'\n'*|*$'\r'*) eng_die "Invalid installation name: $name" ;; esac
    tc="$(eng_toolchains)"; dest="$tc/$name"
    mkdir -p -- "$tc" || exit 1
    if [ "$prov" = official ]; then llvm_space_snapshot 'before installation' "$tc"; fi
    [ "$ENGINE_QUIET" = 1 ] || eng_path_warnings "$prov" "$dest"

    install_lock="$tc/.$name.llvmup.lock"
    eng_acquire_lock "$install_lock" "$name" || exit 1
    install_work=
    install_transaction=
    trap 'if [ -n "$install_work" ]; then rm -rf -- "$install_work"; fi
          if [ -n "$install_transaction" ] && [ ! -e "$install_transaction/previous" ]; then rm -rf -- "$install_transaction"; fi
          rm -f -- "$install_lock/pid"; rmdir -- "$install_lock"' EXIT
    eng_repair_interrupted "$tc" "$name" || exit 1

    if [ "$(jq -r .install_kind <<<"$plan")" = source ]; then
        [ "$(eng_norm_arch)" = x64 ] || eng_die "Expected native Intel"
        [ "$name" = "$(jq -r .canonical_id <<<"$plan")" ] || eng_die "Source requires canonical name"
        [ "$ENG_OPT_FORCE" = 0 ] || eng_die "Use a fresh source prefix"
        "$ENGINE_ROOT/llvm-build" --darwin-plan "$dest" "$source_jobs" "$source_links" <<<"$plan" || exit $?
        if [ "$ENG_OPT_DEFAULT" = 1 ]; then llvm-default-set "$name" || exit 1; fi
        printf '%s\n' "$dest"
        exit 0
    fi
    if [ -d "$dest" ] && [ "$ENG_OPT_FORCE" -ne 1 ]; then
        if [ -f "$dest/.llvmup-toolchain.json" ] && jq -e '(.capabilities.compilers // []) | length > 0' "$dest/.llvmup-toolchain.json" >/dev/null 2>&1; then
            if ! jq -e --argjson r "$plan" '.id == $r.canonical_id' "$dest/.llvmup-toolchain.json" >/dev/null 2>&1; then
                eng_collision_die "$(cat "$dest/.llvmup-toolchain.json")" "$plan" "$sel" "$name"
            fi
            eng_check_managed_asset "$(jq -c '.release = .release_tag' <<<"$plan")" "$(cat "$dest/.llvmup-toolchain.json")" "$policy" "$dest"
            if [ "$prov" = official ]; then llvm_selection_check "$dest" || exit 1; fi
            if [ "$ENG_OPT_DEFAULT" -eq 1 ]; then llvm-default-set "$name" || exit 1; fi
            eng_info "$name is already installed and validated ($dest). Reusing it."
            printf '%s\n' "$dest"
            return 0
        fi
        eng_die "Incomplete toolchain already exists at $dest. Remove it or pass --force."
    fi

    local work staging backup
    work="$(mktemp -d)" || exit 1
    install_work="$work"
    install_transaction="$(mktemp -d "$tc/.$name.llvmup-txn.XXXXXXXX")" || exit 1
    staging="$install_transaction/staging"
    backup="$install_transaction/previous"
    eng_plan_summary "$plan" "$sel" "$name" "$dest"
    local fetch archive ver
    eng_event acquisition start
    fetch="$(eng_fetch_asset "$plan" "$work")" || exit 1
    archive="$(jq -er '.path | strings | select(length > 0)' <<<"$fetch")" || exit 1
    ENG_CACHE_HIT="$(jq -r '.cache_hit' <<<"$fetch")"
    if [ -n "${LLVMUP_REPORT:-}" ]; then
        wc -c < "$archive" > "$LLVMUP_REPORT/archive-bytes.txt"
    fi
    eng_event acquisition end
    eng_event verification start
    ver="$(eng_verify "$plan" "$archive" "$work" "$policy")" || exit 1
    eng_event verification end
    eng_event extraction start
    if [ "$prov" = official ] && [ "$LLVM_SELECTION_ENABLED" -eq 1 ]; then
        python3 "$ENGINE_ROOT/libexec/llvmup-selection.py" extract --archive "$archive" --root "$staging" "${LLVM_SELECTION_ARGS[@]}" || exit 1
        ENG_EXTRACTOR=selection
    else
        eng_extract "$archive" "$staging" "${ENG_OPT_EXTRACTOR:-auto}" || exit 1
    fi
    eng_event extraction end
    if [ "$prov" = official ]; then llvm_selection_finalize "$staging" || exit 1; fi
    [ -d "$staging/bin" ] || eng_die "Staging directory is missing bin/ for $prov"

    # Validate: a compiler must exist and answer --version.
    local disc cc
    disc="$(eng_discover "$staging" "$prov")"
    jq -e '.capabilities.compilers | length > 0' <<<"$disc" >/dev/null || eng_die "Validation failed: no supported compiler found in $staging/bin"
    if [ "$prov" = official ]; then
        jq -e '.tools.clang and .tools["clang++"]' <<<"$disc" >/dev/null || eng_die 'Validation failed: official LLVM requires clang and clang++.'
    fi
    local vout
    while IFS= read -r cc; do
        vout="$("$staging/$cc" --version 2>&1)" || eng_die "Validation failed: '$cc --version' failed: $vout"
    done < <(jq -r '[.tools.clang, .tools["clang++"], .tools.gcc] | .[] | strings' <<<"$disc")

    eng_write_manifest "$staging" "$plan" "$name" "$ver" "$disc" || exit 1
    local native=0
    if [ "$prov:$os:$arch" = official:macos:x64 ] && [[ "$(jq -r .asset.url <<<"$plan")" = https://* ]]; then
        native=1
        python3 "$ENGINE_ROOT/libexec/darwin.py" smoke "$staging" <<<"$plan" || exit 1
    fi

    if [ -e "$dest" ]; then mv "$dest" "$backup" || eng_die "Cannot move existing installation aside"; fi
    if ! mv "$staging" "$dest"; then
        [ ! -e "$backup" ] || mv "$backup" "$dest"
        eng_die "Failed to publish $dest"
    fi
    if [ "$native" = 1 ] && ! python3 "$ENGINE_ROOT/libexec/darwin.py" smoke "$dest" <<<"$plan"; then
        mv "$dest" "$staging" || exit 1
        [ ! -e "$backup" ] || mv "$backup" "$dest"
        eng_die "Published toolchain failed native validation"
    fi
    rm -rf "$backup"
    if [ "$ENG_OPT_DEFAULT" -eq 1 ]; then llvm-default-set "$name" || exit 1; fi
    if [ "$prov" = official ]; then llvm_space_snapshot 'after installation' "$dest"; fi
    eng_verify_summary "$ver"
    eng_info "Installed $name successfully."
    if [ -z "${LLVMUP_SUPPRESS_USE_HINT:-}" ]; then eng_info "To activate in this terminal:
  llvmup use $name"; fi
    printf '%s\n' "$dest"
)

cmd_env() {
    eng_parse_common "$@"
    local sel="${ENG_POSITIONAL[0]:-}" line origin reason m
    if [ "$sel" = --config ] || [ -z "$sel" ]; then
        line="$(eng_effective "")" || eng_die "No installed toolchain is selected, configured, or set as default."
    else
        line="$(eng_effective "$sel")" || exit 1
    fi
    eng_split_effective "$line"; origin="$EFF_ORIGIN"; reason="$EFF_REASON"; m="$EFF_MANIFEST"
    local d
    d="$(eng_delta "$m" "${ENG_OPT_TARGET:-${EFF_TARGET:-}}" "${ENG_OPT_COMPILER:-${EFF_COMPILER:-}}")" || exit 1
    eng_print_delta "$d" "${ENG_OPT_FORMAT:-shell}"
}

cmd_run() {
    # cmd_run [selector] [opts] -- command args...
    local sel="" before=() cmd=() seen=0
    while [ $# -gt 0 ]; do
        if [ "$seen" -eq 1 ]; then cmd+=("$1"); shift; continue; fi
        if [ "$1" = -- ]; then seen=1; shift; continue; fi
        before+=("$1"); shift
    done
    eng_parse_common "${before[@]}"
    if [ "$seen" -eq 0 ]; then
        eng_die "Missing command after -- (e.g., llvmup run official@23 -- clang++ --version)"
    fi
    [ ${#cmd[@]} -gt 0 ] || eng_die "Missing command after -- (e.g., llvmup run official@23 -- clang++ --version)"
    sel="${ENG_POSITIONAL[0]:-}"
    local line origin reason m
    if [ "${ENG_OPT_LOCKED:-0}" -eq 1 ]; then
        [ -z "$sel" ] || eng_die "--locked uses the toolchain recorded in .llvmup-lock.json; do not pass a selector."
        m="$(eng_locked_manifest)" || exit 1
    elif [ -n "$sel" ]; then
        local rrc=0
        m="$(eng_resolve_installed "$sel" "$ENG_OPT_CRT")" || rrc=$?
        if [ "$rrc" -ne 0 ]; then
            [ "$rrc" -eq 3 ] || exit 1
            [ "$ENG_OPT_INSTALL" -eq 1 ] || eng_no_match_die "$sel"
            (cmd_install "$sel" ${ENG_OPT_CRT:+--crt "$ENG_OPT_CRT"} --quiet) >/dev/null || exit 1
            m="$(eng_resolve_installed "$sel" "$ENG_OPT_CRT")" || eng_die "Installed toolchain for '$sel' could not be resolved."
        fi
    else
        line="$(eng_effective "")" || eng_die "No toolchain is selected, configured, or set as default."
        eng_split_effective "$line"; origin="$EFF_ORIGIN"; reason="$EFF_REASON"; m="$EFF_MANIFEST"
    fi
    local d exe
    d="$(eng_delta "$m" "${ENG_OPT_TARGET:-${EFF_TARGET:-}}" "${ENG_OPT_COMPILER:-${EFF_COMPILER:-}}")" || exit 1
    exe="$(eng_resolve_exe "${cmd[0]}" "$d" "$m")" || exit 1
    eng_apply_delta_to_process "$d"
    # exec preserves arguments verbatim, the working directory, stdio, signals and the exit code.
    exec "$exe" "${cmd[@]:1}"
}

cmd_which() {
    eng_parse_common "$@"
    local tool="${ENG_POSITIONAL[0]:-}"
    [ -n "$tool" ] || eng_die "Usage: llvmup which <tool> [--toolchain <selector>]"
    local line origin reason m d exe root
    line="$(eng_effective "$ENG_OPT_TOOLCHAIN")" || eng_die "No toolchain selected or installed."
    eng_split_effective "$line"; origin="$EFF_ORIGIN"; reason="$EFF_REASON"; m="$EFF_MANIFEST"
    d="$(eng_delta "$m" "${ENG_OPT_TARGET:-${EFF_TARGET:-}}" "${ENG_OPT_COMPILER:-${EFF_COMPILER:-}}")" || exit 1
    exe="$(eng_resolve_exe "$tool" "$d" "$m" 2>/dev/null)" || exe=""
    root="$(jq -r '.root_path' <<<"$m")"
    case "$exe" in
        "$root"/*) printf '%s\n' "$exe" ;;
        *) eng_die "Tool '$tool' is not available in toolchain '$(jq -r '.install_name' <<<"$m")' ($(jq -r '.provider' <<<"$m"))." ;;
    esac
}

cmd_where() {
    eng_parse_common "$@"
    local line origin reason m
    line="$(eng_effective "${ENG_POSITIONAL[0]:-}")" || eng_effective_fail "No toolchain is selected, configured, or set as default."
    eng_split_effective "$line"; origin="$EFF_ORIGIN"; reason="$EFF_REASON"; m="$EFF_MANIFEST"
    jq -r '.root_path' <<<"$m"
}

cmd_info() {
    eng_parse_common "$@"
    local line origin reason m
    line="$(eng_effective "${ENG_POSITIONAL[0]:-}")" || eng_effective_fail "No toolchain is selected, configured, or set as default."
    eng_split_effective "$line"; origin="$EFF_ORIGIN"; reason="$EFF_REASON"; m="$EFF_MANIFEST"
    if [ "$ENG_OPT_JSON" -eq 1 ]; then jq . <<<"$m"; return; fi
    jq -r '"Name:            \(.install_name)",
           "Provider:        \(.provider)",
           "Release:         \(.provider_release // "")",
           "LLVM version:    \(.llvm_version // "")",
           "GCC version:     \(.gcc_version // "-")",
           "Host:            \(.host.os // "?")/\(.host.arch // "?")",
           "Targets:         \((.supported_targets // []) | join(", "))",
           "CRT:             \(.variant.crt // "-")",
           "C++ stdlib:      \(.variant.cxx_stdlib // "-")",
           "Compilers:       \((.capabilities.compilers // []) | join(", "))",
           "Path:            \(.root_path)",
           "Origin:          \(.origin)",
           "Verification:    \(.verification.methods // "unverified" | if type == "array" then join("+") else . end)"' <<<"$m"
}

# eng_explain_selection <origin>: the selection tiers in the order eng_effective applies them.
# Tiers that are unset or not installed are shown as such instead of being silently skipped.
eng_explain_selection() {
    local origin="$1" cfg="" v="" p="" s="" def="" tier_origin value state m
    printf '\nSelection precedence:\n\n'
    if [ -n "${LLVMUP_SESSION_OVERRIDE:-}" ]; then value="$LLVMUP_SESSION_OVERRIDE"; else value=""; fi
    local labels=("Session override" "Project config" "Active environment" "User default")
    local origins=(session-override project-config active-session default)
    local values=("$value" "" "${_ACTIVE_LLVM:-}" "")
    if cfg="$(eng_project_config)"; then
        v="$(eng_config_get "$cfg" toolchain version)"; p="$(eng_config_get "$cfg" toolchain provider)"
        [ -z "$v" ] || { s="$v"; [ -z "$p" ] || s="$p@$v"; }
        values[1]="$s"
    fi
    def="$(eng_default_name 2>/dev/null)" || def=""
    values[3]="$def"
    local i
    for i in 0 1 2 3; do
        tier_origin="${origins[$i]}"; value="${values[$i]}"
        if [ -z "$value" ]; then state="not set"
        elif [ "$tier_origin" = "$origin" ]; then state="selected"
        elif m="$(eng_resolve_installed "$value" 2>/dev/null)"; then state="overridden"
        else state="not installed, skipped"
        fi
        # The active environment only matters when it decides the outcome.
        if [ "$tier_origin" = active-session ] && [ "$state" = "not set" ]; then continue; fi
        printf '  %-19s %-24s %s\n' "${labels[$i]}" "${value:--}" "$state"
    done
    if [ -n "$cfg" ]; then
        if [ -n "${values[1]}" ]; then
            printf '\nProject configuration: %s\n' "$cfg"
        else
            printf '\nProject configuration: %s (it does not request a toolchain)\n' "$cfg"
        fi
    fi
    if [ -n "${LLVMUP_SESSION_OVERRIDE:-}" ]; then
        printf "\nRun 'llvmup use --auto' to restore automatic selection.\n"
    fi
}

cmd_status() {
    eng_parse_common "$@"
    local line origin="" reason="" m="null"
    if line="$(eng_effective "" 2>/dev/null)"; then eng_split_effective "$line"; origin="$EFF_ORIGIN"; reason="$EFF_REASON"; m="$EFF_MANIFEST"; fi
    local active="${_ACTIVE_LLVM:-}"
    if [ "$ENG_OPT_JSON" -eq 1 ]; then
        jq -n --arg active "$active" --arg o "$origin" --arg r "$reason" --argjson m "$m" '
            {schema: 1, active_version: (if $active == "" then null else $active end),
             active_provider: (env.LLVMUP_ACTIVE_PROVIDER // null), active_compiler: (env.LLVMUP_ACTIVE_COMPILER // null),
             active_target: (env.LLVMUP_ACTIVE_TARGET // null),
             selected_for_execution: (if $m == null then null else
               {name: $m.install_name, provider: $m.provider, provider_release: $m.provider_release, llvm_version: $m.llvm_version,
                gcc_version: $m.gcc_version, host: $m.host, target: $m.default_target, crt: $m.variant.crt,
                cxx_stdlib: $m.variant.cxx_stdlib, compiler: $m.variant.default_compiler, path: $m.root_path,
                origin: $o, reason: $r, verification: $m.verification} end)}'
        return
    fi
    if [ -n "$active" ]; then echo "Active in this shell: $active (${LLVMUP_ACTIVE_PROVIDER:-official}, compiler ${LLVMUP_ACTIVE_COMPILER:-clang})"
    else echo "Active in this shell: none"; fi
    if [ "$m" != null ]; then
        echo "Selected for execution: $(jq -r '.install_name' <<<"$m") [$origin] - $reason"
    else
        echo "Selected for execution: none"
    fi
    if [ "${ENG_OPT_EXPLAIN:-0}" -eq 1 ]; then eng_explain_selection "$origin"; fi
}

cmd_provides() {
    eng_parse_common "$@"
    local tool="${ENG_POSITIONAL[0]:-}"
    [ -n "$tool" ] || eng_die "Usage: llvmup provides <tool>"
    local res
    res="$(eng_all_toolchains | jq -c --arg t "$tool" '[.[] | select((.missing_on_disk // false) | not)
        | select(((.tools // {}) | has($t)) or (.capabilities.compilers // [] | index($t)))
        | {name: .install_name, provider, llvm_version, path: .root_path}]')"
    if [ "$ENG_OPT_JSON" -eq 1 ]; then jq . <<<"$res"; else jq -r '.[] | "\(.name)\t\(.provider)\tLLVM \(.llvm_version)\t\(.path)"' <<<"$res"; fi
    if [ "$(jq length <<<"$res")" -eq 0 ] && [ "$ENG_OPT_JSON" -ne 1 ]; then
        eng_info "No installed toolchain provides '$tool'."
    fi
}

cmd_list_providers() {
    local f
    for f in "$RECIPES_DIR"/*.json; do
        jq -r '"\(.provider)\t\(.display_name)\thosts: \([.asset_rules.supported_hosts // (.asset_rules.targets | keys | map(split(":")[0]) | unique)] | flatten | unique | join(","))"' "$f"
    done
}

cmd_list_installed() {
    eng_parse_common "$@"
    local all
    all="$(eng_all_toolchains)"
    if [ "$ENG_OPT_JSON" -eq 1 ]; then jq '{schema: 1, toolchains: .}' <<<"$all"; return; fi
    jq -r '.[] | "\(.install_name)\t\(.provider)\tLLVM \(.llvm_version // "?")\t\(.origin)"' <<<"$all"
}

cmd_alias() {
    local sub="${1:-list}"; shift || true
    local file
    file="$(eng_home)/aliases.json"
    mkdir -p "$(eng_home)"
    [ -f "$file" ] || printf '{"schema":1,"aliases":{}}\n' > "$file"
    case "$sub" in
        set)
            [ $# -eq 2 ] || eng_die "Usage: llvmup alias set <alias> <installed-selector>"
            [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || eng_die "Invalid alias name '$1'."
            [ "$1" != "$2" ] || eng_die "Alias '$1' cannot reference itself."
            jq -e --arg s "$2" '.aliases[$s]' "$file" >/dev/null && eng_die "Alias chains are not allowed: '$2' is already an alias."
            local m
            m="$(ENG_NO_ALIAS=1 eng_resolve_installed "$2")" || eng_die "Cannot create alias '$1': target '$2' does not match any installed toolchain."
            local tmp="$file.tmp-$$"
            jq --arg a "$1" --argjson m "$m" --arg now "$(eng_now)" \
                '.aliases[$a] = {target_name: $m.install_name, target_id: $m.id, provider: $m.provider, llvm_version: $m.llvm_version, created_at: $now}' \
                "$file" > "$tmp" && mv "$tmp" "$file"
            jq -c --arg a "$1" '.aliases[$a]' "$file"
            eng_info "Alias '$1' now points to $(jq -r '.install_name' <<<"$m")."
            ;;
        list) if [ "${1:-}" = --json ]; then jq '.aliases' "$file"; else jq -r '.aliases | to_entries[] | "\(.key)\t-> \(.value.target_name) (\(.value.provider), LLVM \(.value.llvm_version))"' "$file"; fi ;;
        show) [ $# -eq 1 ] || eng_die "Usage: llvmup alias show <alias>"; jq -e --arg a "$1" '.aliases[$a]' "$file" || eng_die "Alias '$1' does not exist." ;;
        remove)
            [ $# -eq 1 ] || eng_die "Usage: llvmup alias remove <alias>"
            jq -e --arg a "$1" '.aliases[$a]' "$file" >/dev/null || eng_die "Alias '$1' does not exist."
            local tmp="$file.tmp-$$"
            jq --arg a "$1" 'del(.aliases[$a])' "$file" > "$tmp" && mv "$tmp" "$file"
            eng_info "Alias '$1' removed. Toolchain preserved."
            ;;
        *) eng_die "Available alias subcommands: set, list, show, remove" ;;
    esac
}

cmd_toolchain() {
    local sub="${1:-list}"; shift || true
    local file
    file="$(eng_home)/external-toolchains.json"
    mkdir -p "$(eng_home)"
    case "$sub" in
        link)
            [ $# -eq 2 ] || eng_die "Usage: llvmup toolchain link <name> <path>"
            [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || eng_die "Invalid toolchain name '$1'."
            [ ! -e "$(eng_toolchains)/$1" ] || eng_die "A managed toolchain named '$1' already exists."
            [ -d "$2" ] || eng_die "External toolchain directory does not exist: $2"
            local path
            path="$(cd "$2" && pwd)"
            eng_discover "$path" external | jq -e '.capabilities.compilers | length > 0' >/dev/null \
                || eng_die "External toolchain directory '$path' does not contain a recognizable compiler under bin/."
            [ -f "$file" ] || printf '{"schema":1,"toolchains":{}}\n' > "$file"
            local tmp="$file.tmp-$$"
            jq --arg n "$1" --arg p "$path" --arg now "$(eng_now)" '.toolchains[$n] = {name: $n, path: $p, origin: "external", registered_at: $now}' "$file" > "$tmp" && mv "$tmp" "$file"
            eng_info "Registered external toolchain '$1' -> $path (files are never modified by llvmup)"
            ;;
        unlink)
            [ $# -eq 1 ] || eng_die "Usage: llvmup toolchain unlink <name>"
            [ -f "$file" ] && jq -e --arg n "$1" '.toolchains[$n]' "$file" >/dev/null || eng_die "External toolchain '$1' is not registered."
            local tmp="$file.tmp-$$"
            jq --arg n "$1" 'del(.toolchains[$n])' "$file" > "$tmp" && mv "$tmp" "$file"
            eng_info "Toolchain '$1' unlinked. External files preserved."
            ;;
        list) cmd_list_installed ;;
        *) eng_die "Available toolchain subcommands: link, unlink, list" ;;
    esac
}

cmd_cmake_toolchain() {
    eng_parse_common "$@"
    local line origin reason m d
    line="$(eng_effective "${ENG_POSITIONAL[0]:-}")" || eng_effective_fail "No toolchain is selected, configured, or set as default."
    eng_split_effective "$line"; origin="$EFF_ORIGIN"; reason="$EFF_REASON"; m="$EFF_MANIFEST"
    d="$(eng_delta "$m" "${ENG_OPT_TARGET:-${EFF_TARGET:-}}" "${ENG_OPT_COMPILER:-${EFF_COMPILER:-}}")" || exit 1
    local host_os host_arch
    host_os="$(eng_norm_os)"; host_arch="$(eng_norm_arch)"
    local text
    text="$(jq -r --argjson d "$d" --arg hos "$host_os" --arg harch "$host_arch" '
        . as $m
        | ($d.set.LLVMUP_ACTIVE_TARGET // "") as $t
        | (if ($t | test("linux")) then "Linux" elif ($t | test("darwin|apple")) then "Darwin" elif ($t | test("windows|mingw")) then "Windows"
           elif $hos == "linux" then "Linux" elif $hos == "macos" then "Darwin" else "Windows" end) as $sys
        | (if ($t | test("^(aarch64|arm64)")) then "ARM64" elif ($t | test("^(armv7|arm)")) then "ARM" elif ($t | test("^(i686|i386|x86)-")) then "X86" else "AMD64" end) as $proc
        | ({linux: "Linux", macos: "Darwin", windows: "Windows"}[$hos]) as $hsys
        | ({x64: "AMD64", arm64: "ARM64", x86: "X86", armv7a: "ARM"}[$harch]) as $hproc
        | ($t != "" and ($sys != $hsys or $proc != $hproc)) as $cross
        | ($m.root_path + "/" + $t) as $sysroot
        | [ "# Generated by LLVMUP cmake-toolchain",
            "# Provider: \($m.provider) | Release: \($m.provider_release) | LLVM: \($m.llvm_version)",
            "# Target: \($t) | Compiler: \($d.set.LLVMUP_ACTIVE_COMPILER) | CRT: \($m.variant.crt // "unknown") | C++ StdLib: \($m.variant.cxx_stdlib // "unknown") | Cross: \($cross)",
            "# NOTE: Use a dedicated CMake build directory per toolchain/ABI/CRT/stdlib combination.",
            "#       This file never overrides the compiler of an already configured build directory.",
            "" ]
          + (if $cross then ["set(CMAKE_SYSTEM_NAME \($sys))", "set(CMAKE_SYSTEM_PROCESSOR \($proc))"] else [] end)
          + (if $d.set.CC then ["set(CMAKE_C_COMPILER \"\($d.set.CC)\")"] else [] end)
          + (if $d.set.CXX then ["set(CMAKE_CXX_COMPILER \"\($d.set.CXX)\")"] else [] end)
          + (if $d.set.AR then ["set(CMAKE_AR \"\($d.set.AR)\" CACHE FILEPATH \"Archiver\")"] else [] end)
          + (if $d.set.RANLIB then ["set(CMAKE_RANLIB \"\($d.set.RANLIB)\" CACHE FILEPATH \"Ranlib\")"] else [] end)
          + (if $d.set.RC then ["set(CMAKE_RC_COMPILER \"\($d.set.RC)\" CACHE FILEPATH \"Resource compiler\")"] else [] end)
          + (if $cross then ["set(CMAKE_FIND_ROOT_PATH \"\($sysroot)\" \"\($m.root_path)\")", "set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)",
                             "set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)", "set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)",
                             "set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)"] else [] end)
        | join("\n")' <<<"$m")"
    if [ -n "$ENG_OPT_OUTPUT" ]; then
        mkdir -p "$(dirname "$ENG_OPT_OUTPUT")"
        printf '%s\n' "$text" > "$ENG_OPT_OUTPUT"
        printf '%s\n' "$ENG_OPT_OUTPUT"
    else
        printf '%s\n' "$text"
    fi
}

cmd_shell() {
    eng_parse_common "$@"
    local line origin reason m d sh
    line="$(eng_effective "${ENG_POSITIONAL[0]:-}")" || eng_effective_fail "No toolchain is selected, configured, or set as default."
    eng_split_effective "$line"; origin="$EFF_ORIGIN"; reason="$EFF_REASON"; m="$EFF_MANIFEST"
    d="$(eng_delta "$m" "${ENG_OPT_TARGET:-${EFF_TARGET:-}}" "${ENG_OPT_COMPILER:-${EFF_COMPILER:-}}")" || exit 1
    sh="${SHELL:-/bin/bash}"
    eng_apply_delta_to_process "$d"
    export LLVMUP_SESSION_OVERRIDE
    LLVMUP_SESSION_OVERRIDE="$(jq -r '.install_name' <<<"$m")"
    eng_info "Entering a subshell with $(jq -r '.install_name' <<<"$m") active; exit to return."
    exec "$sh" -i
}

cmd_pin() {
    eng_parse_common "$@"
    local sel="${ENG_POSITIONAL[0]:-}" cfg m ver prov rel tgt comp crt
    cfg="$(eng_project_config)" || cfg="$PWD/.llvmup-config"
    if [ "$sel" = --current ] || [ -z "$sel" ]; then
        local line origin reason
        line="$(eng_effective "")" || eng_die "No active or selected toolchain to pin."
        eng_split_effective "$line"; origin="$EFF_ORIGIN"; reason="$EFF_REASON"; m="$EFF_MANIFEST"
    else
        m="$(eng_resolve_installed "$sel" "$ENG_OPT_CRT")" || eng_die "No installed toolchain matches '$sel' (pin resolves installed toolchains offline; install it first)."
    fi
    prov="$(jq -r '.provider' <<<"$m")"
    if [ "$prov" = official ]; then ver="$(jq -r '.provider_release' <<<"$m")"; rel=""; else ver="$(jq -r '.llvm_version' <<<"$m")"; rel="$(jq -r '.provider_release' <<<"$m")"; fi
    tgt="${ENG_OPT_TARGET:-$(jq -r '.default_target // ""' <<<"$m")}"
    comp="${ENG_OPT_COMPILER:-$(jq -r '.variant.default_compiler // ""' <<<"$m")}"
    crt="${ENG_OPT_CRT:-$(jq -r '.variant.crt // "" | select(. != "system" and . != "unknown")' <<<"$m")}"
    eng_ini_set "$cfg" version default "$ver"
    eng_ini_set "$cfg" toolchain provider "$prov"
    eng_ini_set "$cfg" toolchain kind "$( [ "$(jq -r '.origin' <<<"$m")" = source ] && echo source || echo prebuilt )"
    [ -z "$crt" ] || eng_ini_set "$cfg" toolchain crt "$crt"
    [ -z "$tgt" ] || eng_ini_set "$cfg" toolchain target "$tgt"
    [ -z "$comp" ] || eng_ini_set "$cfg" toolchain compiler "$comp"
    [ -z "$rel" ] || eng_ini_set "$cfg" toolchain release "$rel"
    printf '%s\n' "$cfg"
}

eng_ini_set() {
    # eng_ini_set <file> <section> <key> <value>: preserves comments and unrelated sections.
    local file="$1" sec="$2" key="$3" val="$4" tmp
    [ -f "$file" ] || printf '# .llvmup-config - LLVMUP project configuration\n' > "$file"
    tmp="$file.tmp-$$"
    awk -v sec="$sec" -v key="$key" -v val="$val" '
        function emit() { print key " = \"" val "\""; done = 1 }
        /^[[:space:]]*\[/ {
            s = $0; gsub(/^[[:space:]]*\[|\][[:space:]]*$/, "", s)
            if (insec && !done) emit()
            insec = (tolower(s) == sec); seen = seen || insec
            print; next
        }
        insec && !done && $0 !~ /^[[:space:]]*[#;]/ {
            line = $0; i = index(line, "=")
            if (i > 0) { k = substr(line, 1, i - 1); gsub(/^[[:space:]]+|[[:space:]]+$/, "", k); if (tolower(k) == key) { emit(); next } }
        }
        { print }
        END { if (insec && !done) emit(); else if (!seen) { print ""; print "[" sec "]"; emit() } }' "$file" > "$tmp" && mv "$tmp" "$file"
}

# ---------------------------------------------------------------------------------------------
# Project configuration requests, lockfile (.llvmup-lock.json), sync, locked run and update.
# The lockfile schema is shared with the PowerShell engine (Llvm-ConfigEngine.psm1).
# ---------------------------------------------------------------------------------------------

# eng_config_request <config> -> TSV: kind provider expr release crt threads target compiler profile name
eng_config_request() {
    local cfg="$1" v p split prov expr kind
    v="$(eng_config_get "$cfg" version default)"
    [ -n "$v" ] || eng_die "$cfg does not declare [version] default."
    p="$(eng_config_get "$cfg" toolchain provider)"
    split="$(eng_split_selector "$v" "$p")" || exit 1
    IFS=$'\t' read -r prov expr <<<"$split"
    kind="$(eng_config_get "$cfg" toolchain kind)"
    case "$kind" in
        "")
            # Legacy configs without [toolchain] kind: build options or a source- selector mean a
            # source build (as Read-LlvmProjectConfigData decides in PowerShell); otherwise prebuilt.
            if [[ "$expr" == source-* ]] || grep -Eq '^[[:space:]]*(cmake_flags|cmake_preset|disable_libc_wno_error)[[:space:]]*=' "$cfg"; then
                kind=source
            else
                kind=prebuilt
            fi
            ;;
        prebuilt|source) ;;
        *) eng_die "Invalid [toolchain] kind '$kind' in $cfg (use prebuilt or source)." ;;
    esac
    local f
    printf '%s' "$kind"
    for f in "${prov:-official}" "${expr:-latest}" \
             "$(eng_config_get "$cfg" toolchain release)" "$(eng_config_get "$cfg" toolchain crt)" \
             "$(eng_config_get "$cfg" toolchain threads)" "$(eng_config_get "$cfg" toolchain target)" \
             "$(eng_config_get "$cfg" toolchain compiler)" "$(eng_config_get "$cfg" profile type)" \
             "$(eng_config_get "$cfg" toolchain name)"; do
        printf '\t%s' "${f:--}"
    done
    printf '\n'
}

# Sets CFG_KIND CFG_PROVIDER CFG_EXPR CFG_RELEASE CFG_CRT CFG_THREADS CFG_TARGET CFG_COMPILER CFG_PROFILE CFG_NAME
eng_load_config_request() {
    local line v
    line="$(eng_config_request "$1")" || exit 1
    IFS=$'\t' read -r CFG_KIND CFG_PROVIDER CFG_EXPR CFG_RELEASE CFG_CRT CFG_THREADS CFG_TARGET CFG_COMPILER CFG_PROFILE CFG_NAME <<<"$line"
    for v in CFG_RELEASE CFG_CRT CFG_THREADS CFG_TARGET CFG_COMPILER CFG_PROFILE CFG_NAME; do
        [ "${!v}" != - ] || printf -v "$v" '%s' ""
    done
    CFG_CRT="$(printf '%s' "$CFG_CRT" | tr '[:upper:]' '[:lower:]')"
    CFG_COMPILER="$(printf '%s' "$CFG_COMPILER" | tr '[:upper:]' '[:lower:]')"
}

eng_host_key() { printf '%s-%s\n' "$(eng_norm_os "${1:-}")" "$(eng_norm_arch "${2:-}")"; }

# eng_lock_entry <lockfile> [os] [arch] -> the entry JSON for that host (fails with the available hosts).
eng_lock_entry() {
    local lockf="$1" key
    [ -f "$lockf" ] || eng_die "Lockfile does not exist: $lockf. Run 'llvmup config lock' first."
    jq -e '.schema == 1' "$lockf" >/dev/null 2>&1 || eng_die "Unsupported lockfile schema in $lockf"
    key="$(eng_host_key "${2:-}" "${3:-}")"
    jq -ce --arg k "$key" '.entries[$k] // empty' "$lockf" 2>/dev/null && return 0
    eng_die "Lockfile '$lockf' has no entry for host '$key' (available: $(jq -r '(.entries // {}) | keys | if length == 0 then "none" else join(", ") end' "$lockf")). Update the lockfile with 'llvmup config lock'."
}

eng_policy_rank() { case "$1" in skip) echo 0 ;; warn) echo 1 ;; strict) echo 2 ;; *) echo 1 ;; esac; }

eng_config_components() (
    cd -- "$1" || exit 1
    llvm-config-load >/dev/null || exit 1
    printf '%s\n' "${LLVM_CONFIG_COMPONENTS[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))'
)

cmd_lock() {
    # llvmup config lock [--platform OS] [--arch A] [--verify P]: resolve the project request and record it.
    eng_parse_common "$@"
    local cfg root os arch plan lockf policy tmp components
    cfg="$(eng_project_config)" || eng_die "No .llvmup-config file found"
    root="$(dirname "$cfg")"
    eng_load_config_request "$cfg"
    [ "$CFG_KIND" = prebuilt ] || eng_die "Source builds ($CFG_EXPR) cannot be locked; only prebuilt provider assets have a reproducible identity."
    components="$(eng_config_components "$root")" || return 1
    os="$(eng_norm_os "$ENG_OPT_PLATFORM")"; arch="$(eng_norm_arch "$ENG_OPT_ARCH")"
    plan="$(eng_resolve_plan "$CFG_PROVIDER" "$CFG_EXPR" "$CFG_RELEASE" "$CFG_CRT" "$CFG_THREADS" "$os" "$arch" "$CFG_TARGET")" || exit 1
    policy="$(eng_policy "$ENG_OPT_VERIFY")" || return 1
    lockf="$root/.llvmup-lock.json"
    if [ -f "$lockf" ]; then
        jq -e '.schema == 1' "$lockf" >/dev/null 2>&1 || eng_die "Unsupported lockfile schema in $lockf"
    fi
    tmp="$lockf.tmp-$$"
    { if [ -f "$lockf" ]; then cat "$lockf"; else printf '{"schema":1,"entries":{}}'; fi; } |
        jq --argjson plan "$plan" --arg key "$(eng_host_key "$os" "$arch")" --arg profile "${CFG_PROFILE:-full}" --argjson components "$components" \
           --arg policy "$policy" --arg now "$(eng_now)" '
            .entries = (.entries // {})
            | .entries[$key] = {
                provider: $plan.provider, release: $plan.release_tag, llvm_version: $plan.llvm_version,
                gcc_version: $plan.gcc_version, canonical_id: $plan.canonical_id,
                host: {os: $plan.host.os, arch: $plan.host.arch}, variant: $plan.variant,
                target: ($plan.default_target // ""),
                asset: {name: $plan.asset.name, url: $plan.asset.url, digest: ($plan.asset.digest // ""), id: (($plan.asset.id // "") | tostring)},
                profile: $profile, components: $components, verify_policy: $policy, locked_at: $now }' > "$tmp" && mv "$tmp" "$lockf" ||
        { rm -f "$tmp"; eng_die "Failed to write $lockf"; }
    printf '%s\n' "$lockf"
}

# eng_check_managed_asset <expected> <manifest> <policy> <root>
eng_check_managed_asset() {
    local want have compilers rel
    want="$(jq -r '.asset.digest // ""' <<<"$1")"
    have="$(jq -r '.asset.digest // ""' <<<"$2")"
    if [ -n "$want" ] && [ "$want" != "$have" ]; then
        eng_die "Installed toolchain digest '${have:-missing}' differs from the requested asset digest '$want'."
    fi
    jq -e --argjson expected "$1" '
        .origin == "managed" and .id == $expected.canonical_id and
        .provider == $expected.provider and .provider_release == $expected.release and
        .host.os == $expected.host.os and .host.arch == $expected.host.arch and
        (($expected.asset.name // "") as $name | $name == "" or .asset.name == $name) and
        (($expected.asset.id // "" | tostring) as $id | $id == "" or (.asset.id | tostring) == $id)
    ' <<<"$2" >/dev/null || eng_die "Installed toolchain identity or asset differs from the requested managed installation."
    if [ "$3" = strict ] && ! jq -e '.verification.gpg == "valid" or .verification.attestation == "valid"' <<<"$2" >/dev/null; then
        eng_die "Strict verification cannot trust the existing toolchain: no authenticated origin is recorded."
    fi
    compilers="$(jq -er '
        .tools as $tools | .capabilities.compilers
        | select(type == "array" and length > 0)
        | map(. as $key | $tools[$key] // ("<missing " + $key + ">"))
        | . + [$tools["clang++"], $tools["g++"]] | .[] | select(. != null)
    ' <<<"$2")" || eng_die 'Installed toolchain has no recorded compiler.'
    while IFS= read -r rel; do
        [[ "$rel" =~ ^bin/[a-zA-Z0-9_.+-]+$ && -f "$4/$rel" && -x "$4/$rel" ]] ||
            eng_die "Installed toolchain compiler '${rel:-missing from manifest}' is unavailable under '$4'. Remove it or reinstall with --force."
    done <<<"$compilers"
}

eng_check_locked_install() {
    local entry="$1" manifest="$2" policy="$3" root
    policy="$(eng_policy "${policy:-warn}")" || return 1
    root="$(jq -r '.root_path' <<<"$manifest")"
    eng_check_managed_asset "$entry" "$manifest" "$policy" "$root"
    if [ "$(jq -r '.provider' <<<"$entry")" = official ]; then
        local SCRIPT_DIR="$ENGINE_ROOT" PROFILE STRIP=0 COMPONENTS=() component
        PROFILE="$(jq -r '.profile // "full"' <<<"$entry")"
        while IFS= read -r component; do COMPONENTS+=("$component"); done < <(jq -r '.components[]?' <<<"$entry")
        source "$ENGINE_ROOT/libexec/llvmup-selection.sh"
        llvm_selection_init && llvm_selection_check "$root"
    fi
}

cmd_sync() {
    # llvmup sync [--locked]: make sure the toolchain the project declares is installed (non-interactive).
    local locked=0 a rest=()
    for a in "$@"; do if [ "$a" = --locked ]; then locked=1; else rest+=("$a"); fi; done
    eng_parse_common "${rest[@]}"
    local cfg root
    cfg="$(eng_project_config)" || eng_die "No .llvmup-config file found for sync."
    root="$(dirname "$cfg")"
    eng_load_config_request "$cfg"

    if [ "$locked" -eq 1 ]; then
        local entry locked_entry prov cid crt m policy want component
        entry="$(eng_lock_entry "$root/.llvmup-lock.json")" || return 1
        prov="$(jq -r '.provider' <<<"$entry")"; cid="$(jq -r '.canonical_id' <<<"$entry")"
        crt="$(jq -r '.variant.crt // "" | select(. != "system" and . != "unknown")' <<<"$entry")"
        [ "$CFG_PROVIDER" = "$prov" ] || eng_die "Lockfile provider '$prov' conflicts with .llvmup-config provider '$CFG_PROVIDER'."
        [ -z "$CFG_CRT" ] || [ -z "$crt" ] || [ "$CFG_CRT" = "$crt" ] || eng_die "Lockfile CRT '$crt' conflicts with .llvmup-config CRT '$CFG_CRT'."
        want="$(eng_policy "$(jq -r '.verify_policy // "warn"' <<<"$entry")")" || return 1
        policy="$(eng_policy "${ENG_OPT_VERIFY:-$want}")" || return 1
        [ "$(eng_policy_rank "$policy")" -ge "$(eng_policy_rank "$want")" ] || eng_die "Verification policy '$policy' is weaker than the locked policy '$want'."
        if m="$(ENG_NO_ALIAS=1 eng_resolve_installed "$cid" 2>/dev/null)"; then
            eng_check_locked_install "$entry" "$m" "$policy" || return 1
            eng_info "Locked toolchain '$cid' is already installed."
            jq -r '.root_path' <<<"$m"
            return 0
        fi
        locked_entry="$entry"
        local args=("$prov@latest" --release "$(jq -r '.release' <<<"$entry")" --name "$cid" --verify "$policy")
        [ -z "$crt" ] || args+=(--crt "$crt")
        local tgt threads
        tgt="$(jq -r '.target // ""' <<<"$entry")"
        threads="$(jq -r '.variant.threads // "" | select(. != "system" and . != "unknown")' <<<"$entry")"
        [ -z "$tgt" ] || [ "$prov" = official ] || args+=(--target "$tgt")
        [ -z "$threads" ] || args+=(--threads "$threads")
        args+=(--profile "$(jq -r '.profile // "full"' <<<"$entry")")
        while IFS= read -r component; do args+=(--component "$component"); done < <(jq -r '.components[]?' <<<"$entry")
        cmd_install "${args[@]}"
        return
    fi

    if [ "$CFG_KIND" = source ]; then
        eng_info "Project requests a source build ($CFG_EXPR); delegating to the official source builder."
        exec "$ENGINE_ROOT/llvmup" install --from-source "${CFG_EXPR#source-}"
    fi
    local args=("$CFG_PROVIDER@$CFG_EXPR")
    [ -z "$CFG_RELEASE" ] || args+=(--release "$CFG_RELEASE")
    [ -z "$CFG_CRT" ] || args+=(--crt "$CFG_CRT")
    [ -z "$CFG_THREADS" ] || args+=(--threads "$CFG_THREADS")
    [ -z "$CFG_TARGET" ] || args+=(--target "$CFG_TARGET")
    [ -z "$CFG_PROFILE" ] || args+=(--profile "$CFG_PROFILE")
    local components component
    components="$(eng_config_components "$root")" || return 1
    while IFS= read -r component; do args+=(--component "$component"); done < <(jq -r '.[]' <<<"$components")
    [ -z "$CFG_NAME" ] || args+=(--name "$CFG_NAME")
    [ -z "$ENG_OPT_VERIFY" ] || args+=(--verify "$ENG_OPT_VERIFY")
    cmd_install "${args[@]}"
}

# eng_locked_manifest: the installed toolchain recorded in the project lockfile for this host.
eng_locked_manifest() {
    local cfg entry cid m
    cfg="$(eng_project_config)" || eng_die "--locked needs a project .llvmup-config and .llvmup-lock.json."
    entry="$(eng_lock_entry "$(dirname "$cfg")/.llvmup-lock.json")" || return 1
    cid="$(jq -r '.canonical_id' <<<"$entry")"
    m="$(ENG_NO_ALIAS=1 eng_resolve_installed "$cid" 2>/dev/null)" || eng_die "Locked toolchain '$cid' is not installed; run 'llvmup sync --locked'."
    eng_check_locked_install "$entry" "$m" "$(jq -r '.verify_policy // "warn"' <<<"$entry")" || return 1
    jq -c --argjson entry "$entry" '
        .default_target = ($entry.target // .default_target) |
        .variant.default_compiler = ($entry.variant.default_compiler // .variant.default_compiler)
    ' <<<"$m"
}

cmd_list_remote() {
    # llvmup list --remote --provider P [--crt C] [--platform OS] [--arch A] [--json]
    eng_parse_common "$@"
    local prov="${ENG_POSITIONAL[0]:-${ENG_OPT_PROVIDER:-official}}" recipe releases formats os arch
    recipe="$(eng_recipe_path "$prov")"
    os="$(eng_norm_os "$ENG_OPT_PLATFORM")"; arch="$(eng_norm_arch "$ENG_OPT_ARCH")"
    releases="$(eng_releases "$prov")" || exit 1
    if [ "$os" != "$(eng_norm_os)" ]; then formats='["tar.xz","tar.gz","tar","zip","7z"]'; else formats="$(eng_formats)"; fi
    local cands
    cands="$(jq -c -n --slurpfile rs <(printf '%s' "$releases") --slurpfile rc "$recipe" \
        --arg os "$os" --arg arch "$arch" --arg crt "$ENG_OPT_CRT" --arg threads "$ENG_OPT_THREADS" --arg release "" \
        --argjson formats "$formats" \
        '$rs[0] as $releases | $rc[0] as $recipe | '"$ENG_CANDIDATES_JQ")" || eng_die "Failed to evaluate releases for '$prov'"
    if [ "$ENG_OPT_JSON" -eq 1 ]; then
        jq '[.[] | {provider: "'"$prov"'", release: .tag, llvm_version, gcc_version, crt: .variant.crt, asset: .asset.name}]' <<<"$cands"
    else
        jq -r '.[] | [.tag, ("LLVM " + (.llvm_version // "?")), (if .gcc_version then "GCC " + .gcc_version else empty end), (.variant.crt // empty), .asset.name] | join("  ")' <<<"$cands"
    fi
}

cmd_update() {
    # llvmup update [selector]: install the newest release of the same provider, LLVM major and variant.
    # Existing installations, aliases, defaults and project pins are left untouched.
    eng_parse_common "$@"
    local targets=() m sel="${ENG_POSITIONAL[0]:-}"
    if [ -n "$sel" ]; then
        m="$(eng_resolve_or_die "$sel")" || exit 1
        targets+=("$m")
    else
        while IFS= read -r m; do [ -n "$m" ] && targets+=("$m"); done < <(eng_all_toolchains | jq -c '.[] | select(.origin == "managed")')
    fi
    [ ${#targets[@]} -gt 0 ] || { eng_info "No managed toolchains to update."; return 0; }
    local prov ver major crt plan cid rc=0
    for m in "${targets[@]}"; do
        [ "$(jq -r '.origin' <<<"$m")" = managed ] || { eng_warn "Skipping $(jq -r '.install_name' <<<"$m"): $(jq -r '.origin' <<<"$m") toolchains are not updated."; continue; }
        prov="$(jq -r '.provider' <<<"$m")"; ver="$(jq -r '.llvm_version // ""' <<<"$m")"
        major="${ver%%.*}"; [ -n "$major" ] || major=latest
        crt="$(jq -r '.variant.crt // "" | select(. != "system" and . != "unknown")' <<<"$m")"
        plan="$(eng_resolve_plan "$prov" "$( [ "$major" = latest ] && echo latest || echo "$major.*")" "" "$crt" "" "$(eng_norm_os)" "$(eng_norm_arch)" "")" || { rc=1; continue; }
        cid="$(jq -r '.canonical_id' <<<"$plan")"
        if eng_resolve_installed "$cid" >/dev/null 2>&1; then
            printf '%s is up to date (%s).\n' "$(jq -r '.install_name' <<<"$m")" "$cid"
            continue
        fi
        printf 'Update available for %s: installing %s as a new installation.\n' "$(jq -r '.install_name' <<<"$m")" "$cid"
        if ( LLVMUP_SUPPRESS_USE_HINT=1 cmd_install "$prov@$major" ${crt:+--crt "$crt"} --release "$(jq -r '.release_tag' <<<"$plan")" ); then
            printf 'The previous installation (%s) remains available; aliases, defaults and pins were not changed.\nTo use the new one:\n  llvmup use %s\n' "$(jq -r '.install_name' <<<"$m")" "$cid"
        else rc=1; fi
    done
    return "$rc"
}

usage() {
    cat <<'EOF'
Usage: llvmup-engine.sh <command> [options]

Commands:
  resolve [provider@]<expr> [--provider P] [--release TAG] [--crt C] [--platform OS] [--arch A] [--format tag|json|plan]
  install [provider@]<expr> [--name N] [--crt C] [--release TAG] [--force] [--no-cache] [--verify warn|strict|skip] [--extractor auto|tar|7z|zip|python]
  env [selector|--config] [--target T] [--compiler C] [--format shell|github|json]
  run [selector] [--target T] [--compiler C] [--install] -- <command> [args...]
  which <tool> [--toolchain S]      where [S]      info [S] [--json]      status [--json]
  provides <tool> [--json]          list [--json]  list-providers
  alias set|list|show|remove        toolchain link|unlink|list
  cmake-toolchain [S] [--target T] [--compiler C] [--output FILE]
  pin [S|--current]                 shell [S]
  sync [--locked]                   config lock [--platform OS] [--arch A]
  run --locked -- <command>         update [S]          resolve --config
EOF
}

main() {
    local cmd="${1:-help}"
    [ $# -eq 0 ] || shift
    case "$cmd" in
        resolve) cmd_resolve "$@" ;;
        install) cmd_install "$@" ;;
        env) cmd_env "$@" ;;
        run) cmd_run "$@" ;;
        +*) cmd_run "${cmd#+}" "$@" ;;
        which) cmd_which "$@" ;;
        where) cmd_where "$@" ;;
        info) cmd_info "$@" ;;
        status) cmd_status "$@" ;;
        provides) cmd_provides "$@" ;;
        list) cmd_list_installed "$@" ;;
        list-providers) cmd_list_providers ;;
        list-remote) cmd_list_remote "$@" ;;
        alias) cmd_alias "$@" ;;
        toolchain) cmd_toolchain "$@" ;;
        cmake-toolchain) cmd_cmake_toolchain "$@" ;;
        shell) cmd_shell "$@" ;;
        pin) cmd_pin "$@" ;;
        sync) cmd_sync "$@" ;;
        lock) cmd_lock "$@" ;;
        update) cmd_update "$@" ;;
        config)
            case "${1:-}" in
                lock) shift; cmd_lock "$@" ;;
                *) eng_die "The engine handles 'config lock'; other config subcommands run in llvmup." ;;
            esac ;;
        discover) eng_discover "${1:?root}" "${2:-official}" ;;
        delta) eng_delta "$(eng_resolve_installed "${1:?selector}")" "${2:-}" "${3:-}" ;;
        help|-h|--help) usage ;;
        *) eng_err "Unknown engine command: $cmd"; usage >&2; exit 2 ;;
    esac
}

main "$@"
