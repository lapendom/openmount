# Contributing to OpenMount

OpenMount is free and open source (MIT). All contributions are
welcome; there is only one version, and it is the complete product.

## How to contribute

### Report a bug

[Open an issue](https://github.com/sulthonzh/openmount/issues) with:
1. What you did
2. What you expected
3. What happened instead (copy the exact error)
4. Your macOS version and OpenMount version

### Suggest a feature

[Open an issue](https://github.com/sulthonzh/openmount/issues)
describing the problem you're trying to solve. Features are prioritized
by community demand (issue reactions and comments).

### Submit a pull request

1. Fork and clone the repo
2. Create a branch: `git checkout -b feat/your-feature` (or `fix/...`)
3. Make your changes
4. Run the test suite: `./scripts/test.sh` - it must pass with 100%
   coverage (the CI enforces this)
5. Add tests for your changes (the 100% gate requires it)
6. Push and open a PR

### How your contribution is credited

Your work stays yours. When your PR merges:

- Your commits land in main **as you wrote them**. Contributor PRs
  are merge-committed or rebase-merged - never bare-squashed.
- If a squash is genuinely unavoidable, every commit you authored
  gets a `Co-authored-by:` trailer in the GitHub-linked form, so your
  profile and the contributors list show your work.
- After every merge we run `scripts/attribution-audit.sh` to verify
  no contributor's authorship was lost.

One tip so GitHub shows your work on your profile: commit with an
email linked to your GitHub account (or add your local email under
GitHub Settings > Emails). Commits authored with unlinked addresses
never appear on the contribution graph.

**PR guidelines**:
- One topic per PR (don't mix a feature and a refactor)
- Every changed line traces to the PR's purpose
- Tests are colocated: `YourFile.swift` + `YourFileTests.swift`
- No `as any`, `@ts-ignore`, or type escapes (it's Swift, but the
  principle applies: no silencing the compiler)
- The test suite must stay green; if your change breaks a test,
  either your change or the test is wrong - fix it before pushing

### Code style

- Swift 5, functional components, typed properties
- Named exports only
- Logic in `Services/`, state in `Models/`, views in `Views/`
- Tests colocated with the source file

## Contributor perks

- Merged PR → your name in the changelog
- Significant contribution → named in the README footer

## Questions?

Open an [issue](https://github.com/sulthonzh/openmount/issues).
