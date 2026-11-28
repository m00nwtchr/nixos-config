#!/usr/bin/env zsh

setopt nounset pipefail extendedglob

usage() {
    cat <<'EOF'
Usage:
  imv-cbz FILE.cbz
  imv-cbz --help
  imv-cbz --completions zsh

Open a CBZ archive in imv, extracting its pages into a
temporary directory and displaying them in natural order.

Temporary files are removed when imv exits.
EOF
}

die() {
    print -ru2 -- "imv-cbz: $*"
    exit 1
}

completions() {
    case "${1-}" in
        zsh)
            cat <<'EOF'
#compdef imv-cbz

_imv_cbz_has_archive() {
    local -x LC_ALL=C
    local -F 6 remaining
    local result
    local -i rc

    remaining=$(( _imv_cbz_deadline - EPOCHREALTIME ))

    # Fail open when the shared search budget is exhausted.
    (( remaining > 0 )) || return 0

    # Limit individual directory searches to 25 ms.
    (( remaining > 0.025 )) && remaining=0.025

    result=$(
        command timeout -k 0.02s "${remaining}s" \
            find -L "${REPLY:a}" \
            -type f \
            -iname '*.cbz' \
            -printf x -quit 2>/dev/null
    )
    rc=$?

    # Keep directories visible if searching times out,
    # encounters permission errors or otherwise fails.
    (( rc == 0 )) || return 0

    # Hide directories only when confirmed empty of CBZ files.
    [[ -n "$result" ]]
}

_imv_cbz_files() {
    local -F 6 _imv_cbz_deadline

    # Fall back to ordinary completion if dependencies
    # required for bounded searches are unavailable.
    if (( ! $+commands[timeout] || ! $+commands[find] )) ||
       ! zmodload zsh/datetime 2>/dev/null; then
        _files -g '*.[cC][bB][zZ]'
        return
    fi

    # Shared 100 ms budget for directory inspection.
    _imv_cbz_deadline=$(( EPOCHREALTIME + 0.1 ))

    _path_files \
        -g '*.[cC][bB][zZ](-.)' \
        -g '*(-/+_imv_cbz_has_archive)'
}

_arguments -S \
    '(- *)'{-h,--help}'[Show usage]' \
    '(- *)--completions[Generate completions]:shell:(zsh)' \
    '1:CBZ archive:_imv_cbz_files'
EOF
            ;;
        *)
            die "Unsupported completion shell: ${1:-unspecified}"
            ;;
    esac
}

# Handle informational arguments before dependency checks.
case "${1-}" in
    -h|--help)
        usage
        exit 0
        ;;
    --completions)
        (( $# == 2 )) || die "Usage: imv-cbz --completions zsh"
        completions "$2"
        exit $?
        ;;
    --)
        shift
        ;;
esac

# Validate arguments.
if (( $# != 1 )); then
    usage >&2
    exit 2
fi

archive="${1:a}"

[[ -e "$archive" ]] ||
    die "File does not exist: $archive"

[[ -f "$archive" ]] ||
    die "Not a regular file: $archive"

[[ -r "$archive" ]] ||
    die "File is not readable: $archive"

# Check runtime dependencies.
for cmd in unzip imv mktemp rm; do
    command -v "$cmd" >/dev/null 2>&1 ||
        die "Missing dependency: $cmd"
done

# Create temporary extraction directory.
tmp=$(mktemp -d) ||
    die "Cannot create temporary directory"

# Clean up on normal exit, failure or interruption.
trap 'rm -rf -- "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Extract archive.
unzip -q -o "$archive" -d "$tmp" </dev/null ||
    die "Cannot extract archive: $archive"

# Discover supported images recursively.
# N: allow zero matches
# .: regular files only
# n: natural numeric sorting
typeset -a pages

pages=(
    "$tmp"/**/*.(#i)(jxl|jpg|jpeg|png|webp|avif|gif|bmp|tif|tiff|heic|heif)(N.n)
)

(( ${#pages} > 0 )) ||
    die "Archive contains no supported image files"

# Launch viewer.
imv "${pages[@]}"
rc=$?

if (( rc != 0 )); then
    print -ru2 -- "imv-cbz: imv exited with status $rc"
fi

exit "$rc"
