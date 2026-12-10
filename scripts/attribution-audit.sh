#!/bin/bash
# Attribution audit: verify every completed contributor PR's authorship is
# represented in main - by their original commits (head reachable),
# their login in an author email, or a GitHub-linked co-author
# trailer. Fails (exit 1) if any contributor is missing.
#
# Run after every merge (required by AGENTS.md rule 1).
set -euo pipefail
cd "$(dirname "$0")/.."

git fetch --quiet origin main
git fetch --quiet origin '+refs/pull/*/head:refs/remotes/origin/pr/*' 2>/dev/null || true
MAIN=origin/main

# Collected once (command substitution, not pipes: grep -q's early
# exit would SIGPIPE git log under pipefail and false-negative).
AUTHOR_EMAILS=$(git log "$MAIN" --format='%ae')
COMMIT_BODIES=$(git log "$MAIN" --format='%B')

PRS=$(gh pr list --state all --limit 200 --json number,state,author --jq '.[] | [.number, .state, .author.login] | @tsv')
MISSING=0
while IFS=$'\t' read -r number state author; do
    # Pending PRs have not landed yet. Keep checking closed PRs because
    # their contributions may have landed through a superseding PR.
    case "$state" in
        MERGED|CLOSED) ;;
        *) continue ;;
    esac

    # The repo owner's own PRs carry their attribution trivially.
    if [ "$author" = "sulthonzh" ]; then
        continue
    fi
    login="${author#app/}"

    # 1. Their PR's head commit is reachable from main (landed as-is).
    head_ref="refs/remotes/origin/pr/$number"
    if git rev-parse --verify --quiet "$head_ref" >/dev/null; then
        if git merge-base --is-ancestor "$(git rev-parse "$head_ref")" "$MAIN"; then
            echo "OK      PR #$number ($author, $state): original commits in main"
            continue
        fi
    fi

    # 2. Their login appears in an author email on main.
    if grep -qi "$login" <<<"$AUTHOR_EMAILS"; then
        echo "OK      PR #$number ($author, $state): author email in main"
        continue
    fi

    # 3. A GitHub-linked co-author trailer on main mentions them.
    if grep -qi "co-authored-by:.*$login" <<<"$COMMIT_BODIES"; then
        echo "OK      PR #$number ($author, $state): co-author trailer in main"
        continue
    fi

    echo "MISSING PR #$number ($author, $state): no commits, author email, or trailer in main"
    MISSING=$((MISSING + 1))
done <<<"$PRS"

echo "attribution audit: $MISSING contributor PR(s) missing from main"
if [ "$MISSING" -ne 0 ]; then
    exit 1
fi
