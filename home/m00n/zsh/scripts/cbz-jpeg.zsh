#!/usr/bin/env nix
#! nix shell nixpkgs#zsh nixpkgs#python3 nixpkgs#libjxl nixpkgs#coreutils --command zsh

setopt nounset pipefail

setopt nounset pipefail

usage() {
    print 'Usage: cbz-jpeg ARCHIVE.cbz MEMBER.jxl'
}

die() {
    print -ru2 -- "cbz-jpeg: $*"
    exit 1
}

completions() {
    case "${1-}" in
        zsh)
            cat <<'EOF'
#compdef cbz-jpeg

_cbz_jpeg_members() {
    local -a members
    local archive="${words[2]}"

    [[ -r "$archive" ]] || return 1

    members=("${(@f)$(zipinfo -1 "$archive" 2>/dev/null)}")
    members=(${members:#^*.[jJ][xX][lL]})

    compadd -a members
}

_arguments \
    '(-h --help)'{-h,--help}'[Show usage]' \
    '--completions[Generate completions]:shell:(zsh)' \
    '1:CBZ archive:_files -g "*.[cC][bB][zZ]"' \
    '2:Archive member:_cbz_jpeg_members'
EOF
            ;;
        *)
            die "Unsupported completion shell"
            ;;
    esac
}

case "${1-}" in
    -h|--help)
        usage
        exit 0
        ;;
    --completions)
        completions "${2-}"
        exit $?
        ;;
esac

if (( $# != 2 )); then
    usage >&2
    exit 2
fi

archive="${1:a}"
member="$2"

[[ -f "$archive" && -r "$archive" ]] ||
    die "Not a readable archive: $archive"

[[ "${member:e:l}" == jxl ]] ||
    die "Archive member must be a JXL file"

for cmd in python3 djxl mktemp rm; do
    command -v "$cmd" >/dev/null 2>&1 ||
        die "Missing dependency: $cmd"
done

tmp=$(mktemp -d) ||
    die "Cannot create temporary directory"

input="$tmp/input.jxl"
output="$tmp/${member:t:r}.jpg"

typeset -i success=0

cleanup() {
    if (( success )); then
        rm -f -- "$input"
    else
        rm -rf -- "$tmp"
    fi
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Extract exactly one archive member.
# Python avoids unzip's wildcard matching semantics.
python3 - "$archive" "$member" "$input" <<'PY' ||
import sys
import zipfile
import shutil

archive, member, output = sys.argv[1:]

try:
    with zipfile.ZipFile(archive) as z:
        matches = [
            entry for entry in z.infolist()
            if entry.filename == member and not entry.is_dir()
        ]

        if len(matches) != 1:
            raise ValueError(
                f"Expected exactly one matching member, got {len(matches)}"
            )

        with z.open(matches[0]) as src, open(output, "wb") as dst:
            shutil.copyfileobj(src, dst)

except Exception as e:
    sys.exit(f"cbz-jpeg: {e}")
PY
    die "Extraction failed"

# Require exact JPEG reconstruction.
djxl --reconstruct_jpeg "$input" "$output" >&2 ||
    die "Lossless JPEG reconstruction failed"

[[ -s "$output" ]] ||
    die "Decoder produced no output"

success=1
print -r -- "$output"
