#!/usr/bin/env bash
#
# check-no-emdash.sh
#
# Rejects the em-dash (U+2014), en-dash (U+2013), and Unicode rightwards-arrow
# (U+2192) in text files. The OVS curriculum writing rules forbid these glyphs;
# authors must spell relationships out in words instead.
#
# Usage:
#   scripts/check-no-emdash.sh                 Scan files staged for commit.
#   scripts/check-no-emdash.sh --files PATH... Scan the given files directly.
#
# Exit status is non-zero if any forbidden glyph is found.

set -u

# File extensions that are scanned. Anything else is ignored.
scan_extensions="md sh txt yml yaml json"

has_scannable_extension () {
    local path="$1"
    local ext="${path##*.}"
    local candidate
    for candidate in $scan_extensions; do
        if test "$ext" = "$candidate"; then
            return 0
        fi
    done
    return 1
}

collect_staged_files () {
    # Added, copied, modified, renamed files staged in the index.
    git diff --cached --name-only --diff-filter=ACMR
}

# Build the list of files to scan.
files=""
if test "$#" -gt 0 && test "$1" = "--files"; then
    shift
    files="$*"
else
    files="$(collect_staged_files)"
fi

status=0
for path in $files; do
    if ! test -f "$path"; then
        continue
    fi
    if ! has_scannable_extension "$path"; then
        continue
    fi

    # grep -n with Perl regex matches the three forbidden code points by their
    # UTF-8 byte sequences. \x{2014} em-dash, \x{2013} en-dash, \x{2192} arrow.
    matches="$(grep -nP '[\x{2014}\x{2013}\x{2192}]' "$path" 2>/dev/null)"
    if test -n "$matches"; then
        echo "Forbidden glyph (em-dash, en-dash, or rightwards-arrow) in $path:"
        echo "$matches"
        echo "Replace the glyph with plain words. See CLAUDE.md writing rules."
        status=1
    fi
done

exit "$status"
