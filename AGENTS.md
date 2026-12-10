# AGENTS.md - rules for AI agents working on OpenMount

These rules bind any AI agent (opencode, Claude Code, Codex, or other)
operating in this repository. Human contributors have their version in
CONTRIBUTING.md; the merge discipline is identical. Read this file
before your first commit or merge.

## 1. Contributor attribution is inviolable

The incident every agent must know: PR #15 (December 2026). A
contributor's PR was landed via a superseding PR that was
squash-merged. The squash carried a `Co-authored-by:` trailer with the
contributor's local machine email - an email GitHub cannot link to any
account - so their authorship vanished from main entirely: no profile
credit, no contributors entry, no commits in history. Restoring it
required rewriting main's history. Never let this happen again.

The rules, in force since:

| Situation | Required action |
|---|---|
| Merging a contributor PR (author is anyone other than the repo owner, agent sessions, or bots) | `gh pr merge --merge` or `--rebase` - NEVER `--squash`. Their commits must land in main exactly as they wrote them. |
| Squash genuinely required for a contributor PR (broken intermediate commits) | Every commit the contributor authored gets `Co-authored-by: Name <ID+login@users.noreply.github.com>` - the GitHub-linked noreply form. Fetch the ID first: `gh api users/<login> --jq .id`. Local machine emails (`user@MacBook.local`) do NOT credit GitHub profiles. |
| Landing a contributor's work via a superseding PR (their branch is unusable as-is) | Carry their original commits into the replacement branch, then merge per the rules above. Never close a contributor PR whose content lands without their authorship landing with it. |
| After ANY merge | Run `scripts/attribution-audit.sh`. It fails if any contributor PR's authorship is missing from main. Fix before anything else ships. |
| Force-pushing main | Blocked by the `main-protection` ruleset (no deletion, no force-push, green `build-and-test` + `attribution-audit` required to merge PRs, branches kept up to date). Only deliberate owner-directed history surgery justifies temporarily disabling the ruleset - and re-enabling it in the same session. Always `--force-with-lease`, verify tree identity before and after, and expect sibling agent sessions to need a fetch + rebase. |

## 2. Working in the repo

- **main is ruleset-gated**: land every change via branch + PR + green
  CI + merge (`gh pr merge --merge` or `--rebase`). Direct pushes are
  declined - the required checks cannot exist for an unpushed commit.
  The gates are `build-and-test` and `attribution-audit`, and PR
  branches must be up to date with main before merging.

- Canonical build: `./scripts/build.sh release`. Canonical test gate:
  `./scripts/test.sh` (Swift Testing; 100% line coverage enforced by
  scripts/check-coverage.sh plus the exclusions ledger).
- App bundle: `make app` - stamps Info.plist identity from Brand.swift
  via scripts/brand.py (the contract lives in FORKING.md).
- The suite must pass before every push; CI runs on every push to
  main.
- New source files must be registered in scripts/build.sh,
  scripts/test.sh, scripts/e2e.sh AND Package.swift - the coverage
  gate fails on unregistered files (declaration-only files are exempt
  once registered).
- Follow ARCHITECTURE.md (the 8 design rules) and the coding
  standards in CONTRIBUTING.md. Test files use the
  `#if canImport(OpenMount)` import guard (single-module harness).

## 3. Permanent stances (owner decisions)

- **Pure OSS**: one version, free forever. No Pro, paid-tier, or App
  Store references anywhere - text, comments, docs, or code.
- **Never-enroll**: this project never enrolls in the Apple Developer
  Program. Releases are ad-hoc signed, permanently; signing is a fork
  capability only (see .github/workflows/release.yml).
- **No em-dash or en-dash** in any commit message, doc, comment, or
  artifact - plain ASCII hyphens only.
- **gitleaks runs on every commit**: never stage secret-shaped names
  or values, including examples in documentation.
- Branding changes go through one file:
  Sources/OpenMountCore/Services/Brand.swift (see FORKING.md).
