#!/bin/bash
# Fails if the same URLProtocolStub port is claimed by two different
# test files (PR #20's scheduling-dependent failure class). A port
# appearing twice in the SAME file is fine; two DIFFERENT files is a
# collision under parallel scheduling.
set -uo pipefail
cd "$(dirname "$0")/.."

TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT
find Tests/OpenMountTests -type f -name '*.swift' | sort | while IFS= read -r f; do
    grep -oE '(stubPrefix = "http://127\.0\.0\.1:|rcPort: )[0-9]+' "$f" 2>/dev/null \
        | grep -oE '[0-9]+$' | sort -nu \
        | while read -r p; do echo "$p $f"; done >> "$TMP" || true
done

DUPES=$(awk '{print $1}' "$TMP" 2>/dev/null | sort | uniq -d)
if [ -n "$DUPES" ]; then
    echo "check-stub-ports: FAIL - port(s) claimed by multiple test files:" >&2
    for p in $DUPES; do
        grep "^$p " "$TMP" | awk '{print "  port " $1 ": " $2}' >&2
    done
    echo "Each test must own a unique stub port across the entire suite." >&2
    exit 1
fi
echo "check-stub-ports: OK (all stub ports unique across files)"
