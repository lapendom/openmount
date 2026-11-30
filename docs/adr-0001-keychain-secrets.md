# ADR 0001: Defer Keychain-backed secrets

Status: deferred (2026-11-30). Revisit when OpenMount has a paying or
widely deployed audience, or when a security review requires it.

## Context

Secrets (obscured passwords, OAuth tokens) live in the app's own
`rclone.conf` (mode 0600) under Application Support, exactly the way
rclone itself stores them. The README documents this as a v1 decision
with Keychain on the roadmap.

## Decision

Keychain-backed secret storage is deliberately deferred to its own
gated cycle. Rationale:

1. It is a security-architecture change, not a feature: moving every
   credential out of rclone.conf changes the threat model handling,
   requires a migration for existing installs, and needs its own
   adversarial review. Bundling it into a feature PR would make that
   review unreviewable.
2. The current posture is honest and bounded: a 0600 file in the
   user's own Application Support, same exposure as the rclone CLI
   that 90% of the target audience already runs; the README and the
   security review both say so explicitly.
3. Interim hardening landed instead: the OAuth flow never shows
   passwords to the app; identity lookups carry the access token only
   in Authorization headers over an ephemeral URLSession (never argv,
   never logs, never disk); per-mount RC credentials ride in
   environment variables.

## Design sketch for the future cycle (prerequisites)

- Store each remote's secrets in the Keychain; keep `rclone.conf` as
  non-secret metadata only, or drop it entirely.
- Inject secrets per process through rclone's environment-variable
  config: `RCLONE_CONFIG_<NAME>_<KEY>=value` for every field
  (rclone documents this mechanism), so nothing secret is written to
  disk or argv.
- Migration: on first launch, read existing `rclone.conf`, move each
  secret to the Keychain, rewrite the file without secrets; keep a
  backup copy for one release.
- Rollback: export from Keychain back into a restored `rclone.conf`.

## Consequences

- Until the cycle happens, the documented posture stands: secrets live
  in `rclone.conf`, 0600, and the README's manual-setup alternative
  for stricter threat models remains valid.
