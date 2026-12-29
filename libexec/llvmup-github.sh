# Shared by Bash and Zsh. Callers supply their own timeouts and response limits.
_llvmup_github_get() {
    local url="$1" token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
    shift
    case "$url" in
        https://api.github.com/*)
            if [ -n "$token" ]; then
                set -- "$@" -H "Authorization: Bearer $token"
            fi
            ;;
    esac
    curl "$@" "$url"
}
