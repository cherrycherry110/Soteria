#!/usr/bin/env bash
#
# skeleton.sh — print a file's structure (declarations + section markers) with
# current line numbers, so a large file can be navigated and then read in
# slices instead of whole.
#
# Why this exists rather than a checked-in index: the app's hot files change in
# most commits (and CLAUDE.md mandates a BuildInfo bump on every .swift edit),
# so any committed line-number map would be stale within days — and a stale map
# is worse than none, because it gets trusted. This derives the map at the
# moment of use, so it cannot go stale.
#
# Cost, measured 2026-07-27: the whole iOS app is ~7.5k tokens as a skeleton
# versus ~134k read whole. One 1,500-line file is ~700 tokens versus ~19k.
#
# Usage:
#   tools/skeleton.sh                      # the whole iOS app target
#   tools/skeleton.sh path/to/File.swift   # one file
#   tools/skeleton.sh 01_Band_nRF52/src    # a directory, recursively
#   tools/skeleton.sh --all                # app + firmware + python tooling
#
# Supports .swift, .c/.cpp/.h/.hpp and .py. Output is "line: declaration",
# grouped by file.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/03_iOSApp/Soteria"

usage() { sed -n '2,28p' "${BASH_SOURCE[0]}" | sed 's|^# \{0,1\}||'; exit 0; }

# --- per-language extractors -------------------------------------------------
# Each prints "<line>:<text>" for the structural lines of one file.

skel_swift() {
    grep -nE \
        -e '^[[:space:]]*// MARK:' \
        -e '^[[:space:]]*(@[A-Za-z]+[[:space:]]+)*(public |internal |private |fileprivate |open )?(final )?(class|struct|enum|extension|protocol|actor) ' \
        -e '^[[:space:]]*(public |internal |private |fileprivate |static |nonisolated |@[A-Za-z]+ )*func ' \
        -e '^[[:space:]]*(public |internal |private |fileprivate |static )*var [A-Za-z_][A-Za-z0-9_]*:[^=]*\{[[:space:]]*$' \
        "$1"
}

skel_c() {
    # Column-0 definitions (functions, types) plus the titled banner comments
    # the firmware uses in place of MARKs. Constant #defines are deliberately
    # excluded — they are 60 % of main.cpp's declarations and add no navigation
    # value (grep them by name); the banner that heads each block is enough.
    grep -nE \
        -e '^(static |inline |extern "C" )*[A-Za-z_][A-Za-z0-9_ *&:<>]*\(' \
        -e '^(typedef |struct |enum |class |union )' \
        -e '^//[[:space:]]*[=-]{2,}[[:space:]]*[A-Za-z]' \
        "$1" | grep -vE '\);[[:space:]]*$'   # drop forward declarations
}

skel_py() {
    grep -nE '^[[:space:]]*(def |class |# ---|# ===)' "$1"
}

emit() {
    local f="$1" rel out
    rel="${f#"$ROOT"/}"
    case "$f" in
        *.swift)                out="$(skel_swift "$f")" ;;
        *.c|*.cpp|*.h|*.hpp)    out="$(skel_c "$f")" ;;
        *.py)                   out="$(skel_py "$f")" ;;
        *)                      return ;;
    esac
    printf '\n== %s (%s lines)\n' "$rel" "$(wc -l < "$f" | tr -d ' ')"
    # Collapse runs of whitespace so the output stays cheap to read.
    printf '%s\n' "$out" | sed -e 's/[[:space:]]\{2,\}/ /g' -e 's/[[:space:]]*{[[:space:]]*$//'
}

walk() {
    if [ -d "$1" ]; then
        find "$1" \( -name '*.swift' -o -name '*.c' -o -name '*.cpp' \
                     -o -name '*.h' -o -name '*.hpp' -o -name '*.py' \) \
             -not -path '*/.build/*' -not -path '*/build/*' \
             -not -path '*/.pio/*' -not -path '*/DerivedData/*' \
             | sort | while read -r f; do emit "$f"; done
    elif [ -f "$1" ]; then
        emit "$1"
    else
        echo "skeleton.sh: no such file or directory: $1" >&2
        return 1
    fi
}

case "${1-}" in
    -h|--help) usage ;;
    --all)     walk "$APP/Soteria"; walk "$APP/SoteriaWidgets"
               walk "$ROOT/01_Band_nRF52/src"; walk "$ROOT/01_Band_nRF52/tools"
               walk "$ROOT/TestVectors" ;;
    "")        walk "$APP/Soteria"; walk "$APP/SoteriaWidgets" ;;
    *)         for a in "$@"; do walk "$a"; done ;;
esac
