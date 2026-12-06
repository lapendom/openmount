#!/bin/bash
# Prints the uncovered line numbers of one OpenMountCore source file,
# based on the last ./scripts/test.sh coverage run. Usage:
#   scripts/uncovered.sh Sources/OpenMountCore/Utilities.swift
set -euo pipefail
cd "$(dirname "$0")/.."

TARGET="${1:?usage: uncovered.sh <source path>}"
LCOV="build/tests/coverage.lcov"
if [ ! -f "$LCOV" ]; then
    echo "no coverage data; run ./scripts/test.sh first" >&2
    exit 1
fi

REPO_ROOT="$(pwd)"
current=""
found=0
while IFS= read -r line; do
    case "$line" in
        SF:*)
            current="${line#SF:}"
            if [ -z "${current##$REPO_ROOT/*}" ]; then
                current="${current#$REPO_ROOT/}"
            fi
            ;;
        DA:*)
            if [ "$current" == "$TARGET" ]; then
                lineno="${line#DA:}"; lineno="${lineno%%,*}"
                count="${line#DA:}"; count="${count#*,}"
                if [ "$count" == "0" ]; then
                    echo "$lineno"
                    found=$((found+1))
                fi
            fi
            ;;
    esac
done < "$LCOV"

if [ "$found" -eq 0 ] && ! grep -q "^SF:.*$TARGET\$" "$LCOV"; then
    echo "note: $TARGET not present in coverage data" >&2
fi
