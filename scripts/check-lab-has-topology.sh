#!/usr/bin/env bash
#
# check-lab-has-topology.sh
#
# Every LAB.md from Phase 05 onward must contain at least one fenced block
# whose info string is exactly the lowercase word "topology". This script
# rejects any staged labs/<NN>-*/LAB.md with NN >= 05 that lacks such a block.
#
# Phase 01 through 04 labs are exempt: they introduce build, install, and
# single-component concepts before any multi-port topology exists.
#
# Usage:
#   scripts/check-lab-has-topology.sh                 Scan staged LAB.md files.
#   scripts/check-lab-has-topology.sh --files PATH... Scan the given files.
#
# Exit status is non-zero if any in-scope LAB.md is missing a topology block.

set -u

collect_staged_files () {
    git diff --cached --name-only --diff-filter=ACMR
}

# Extract the two-digit phase number NN from a path of the form
# labs/NN-slug/LAB.md. Prints nothing if the path does not match.
phase_number_of () {
    local path="$1"
    case "$path" in
        labs/[0-9][0-9]-*/LAB.md)
            local rest="${path#labs/}"
            echo "${rest%%-*}"
            ;;
        *)
            ;;
    esac
}

# A fenced topology block opens with three backticks immediately followed by
# the word topology and nothing else on that line.
has_topology_block () {
    local path="$1"
    grep -nE '^```topology[[:space:]]*$' "$path" >/dev/null 2>&1
}

files=""
if test "$#" -gt 0 && test "$1" = "--files"; then
    shift
    files="$*"
else
    files="$(collect_staged_files)"
fi

status=0
for path in $files; do
    nn="$(phase_number_of "$path")"
    if test -z "$nn"; then
        continue
    fi
    # Force base-10 interpretation so a leading zero is not read as octal.
    if test "$((10#$nn))" -lt 5; then
        continue
    fi
    if ! test -f "$path"; then
        continue
    fi
    if ! has_topology_block "$path"; then
        echo "Missing topology block in $path"
        echo "Phase 05+ LAB.md must contain a fenced block with info string topology."
        status=1
    fi
done

exit "$status"
