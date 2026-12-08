# Contributing to OpenMount

OpenMount is free and open source. All contributions are welcome
and are included in the free version.

## The model (transparent)

- The **free version** (this repo, brew) is the complete product:
  unlimited drives, all mounting features, all reliability features.
  It is the best free cloud-mount tool on macOS. Free forever.
- The **App Store version** ($14.99, one-time) adds features that
  require Apple's Developer Program ($99/year): FSKit local-disk
  mounting, notarization, and auto-updates. Plus offline sync and
  the encryption wizard (expensive to build, included as Pro value).

Your contributions make the free version better for everyone.
Contributors with merged PRs receive the App Store version for free.

## How to contribute

### Report a bug

[Open an issue](https://github.com/sulthonzh/openmount/issues) with:
1. What you did
2. What you expected
3. What happened instead (copy the exact error)
4. Your macOS version and OpenMount version

### Suggest a feature

[Open a discussion](https://github.com/sulthonzh/openmount/discussions)
describing the problem you're trying to solve. Features are prioritized
by community demand (GitHub reactions and comments).

### Submit a pull request

1. Fork and clone the repo
2. Create a branch: `git checkout -b feat/your-feature` (or `fix/...`)
3. Make your changes
4. Run the test suite: `./scripts/test.sh` — it must pass with 100%
   coverage (the CI enforces this)
5. Add tests for your changes (the 100% gate requires it)
6. Push and open a PR

**PR guidelines**:
- One topic per PR (don't mix a feature and a refactor)
- Every changed line traces to the PR's purpose
- Tests are colocated: `YourFile.swift` + `YourFileTests.swift`
- No `as any`, `@ts-ignore`, or type escapes (it's Swift, but the
  principle applies: no silencing the compiler)
- The 455-test suite must stay green; if your change breaks a test,
  either your change or the test is wrong — fix it before pushing

### Code style

- Swift 5, functional components, typed properties
- Named exports only
- Logic in `Services/`, state in `Models/`, views in `Views/`
- Tests colocated with the source file

## Contributor perks

- Merged PR → your name in the changelog
- 3+ merged PRs → the App Store version for free (we'll send a
  promo code when it ships)
- Significant contribution → named in the README footer

## Questions?

Open a [GitHub discussion](https://github.com/sulthonzh/openmount/discussions)
or [book a session](https://cal.com/sulthonzh/openmount) if you want
to pair on a contribution.
