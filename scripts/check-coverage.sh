#!/bin/bash
# Ratcheting coverage gate for OpenMountCore. Fails if overall line
# coverage drops below scripts/coverage-threshold.txt (percent, integer).
# Wave 4 raises the threshold to 100; until then this ratchets so
# coverage can only go up. Lines listed in scripts/coverage-exclusions.txt
# count as covered.
set -euo pipefail
cd "$(dirname "$0")/.."

LCOV="${1:-build/tests/coverage.lcov}"
EXCLUSIONS="scripts/coverage-exclusions.txt"
THRESHOLD_FILE="scripts/coverage-threshold.txt"
THRESHOLD="$(cat "$THRESHOLD_FILE")"

# Exclusions: "path:start-end justification" lines.
declare -a EX_PATHS=()
declare -a EX_RANGES=()
if [ -f "$EXCLUSIONS" ]; then
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        case "$line" in \#*) continue;; esac
        path="$(echo "$line" | cut -d: -f1)"
        range="$(echo "$line" | cut -d' ' -f1 | cut -d: -f2)"
        EX_PATHS+=("$path")
        EX_RANGES+=("$range")
    done < "$EXCLUSIONS"
fi

is_excluded() {
    local file="$1" lineno="$2"
    for i in ${EX_PATHS[@]+"${!EX_PATHS[@]}"}; do
        if [ "${EX_PATHS[$i]}" == "$file" ]; then
            start="$(echo "${EX_RANGES[$i]}" | cut -d- -f1)"
            end="$(echo "${EX_RANGES[$i]}" | cut -d- -f2)"
            if [ "$lineno" -ge "$start" ] && [ "$lineno" -le "$end" ]; then
                return 0
            fi
        fi
    done
    return 1
}

total=0
covered=0
failures=0
current=""
REPO_ROOT="$(pwd)"
while IFS= read -r line; do
    case "$line" in
        SF:*)
            current="${line#SF:}"
            # Normalize to a repo-relative path so exclusions stay stable.
            if [ -z "${current##$REPO_ROOT/*}" ]; then
                current="${current#$REPO_ROOT/}"
            fi
            ;;
        DA:*)
            lineno="${line#DA:}"; lineno="${lineno%%,*}"
            count="${line#DA:}"; count="${count#*,}"
            total=$((total+1))
            # String compare: llvm-cov can emit UINT64_MAX counts that
            # overflow bash's signed 64-bit arithmetic.
            if [ "$count" != "0" ] && [ -n "$count" ] || is_excluded "$current" "$lineno"; then
                covered=$((covered+1))
            else
                failures=$((failures+1))
                if [ "$failures" -le 20 ]; then
                    echo "UNCOVERED: $current:$lineno"
                fi
            fi
            ;;
    esac
done < "$LCOV"

if [ "$total" -eq 0 ]; then
    echo "check-coverage: no DA lines found in $LCOV" >&2
    exit 1
fi

# Completeness: every OpenMountCore source file must appear in the lcov.
# Catches the hand-maintained source-list drift class (a new file missed
# from scripts/test.sh would otherwise silently escape the gate).
# Declaration-only files (protocols, types, constants) emit no lcov
# regions at all, so "absent from lcov" is legitimate for them - but
# only if they are actually compiled (listed in scripts/test.sh).
missing=0
while IFS= read -r src; do
    rel="${src#Sources/OpenMountCore/}"
    if ! grep -qF "OpenMountCore/$rel" "$LCOV"; then
        if ! grep -qF "$src" scripts/test.sh; then
            echo "MISSING FROM COVERAGE: $rel (not in scripts/test.sh CORE_SOURCES)" >&2
            missing=$((missing+1))
        fi
    fi
done < <(find Sources/OpenMountCore -name "*.swift" | sort)
if [ "$missing" -gt 0 ]; then
    echo "check-coverage: FAIL - $missing source file(s) missing from coverage data" >&2
    exit 1
fi
percent=$(( covered * 10000 / total ))
echo "Coverage: $covered/$total lines ($(( percent / 100 )).$(( percent % 100 ))%) [threshold $THRESHOLD%]"

if [ "$percent" -lt "$(( THRESHOLD * 100 ))" ]; then
    echo "check-coverage: FAIL - below threshold ($failures uncovered lines)" >&2
    exit 1
fi
echo "check-coverage: OK"
