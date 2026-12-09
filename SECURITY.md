# Security Policy

## Supported versions

The latest release on the `main` branch. Security fixes are released as
patch versions.

## Reporting a vulnerability

Do not open a public issue for a security vulnerability.

Email: `security@quadbyte.dev` (the maintainer's private contact; the
address also appears in the repo's GitHub Security tab once published
advisories exist).

Include what you found, how to reproduce it, and any affected versions.
You will get an acknowledgment within 48 hours, an assessment within a
week, and a fix timeline once triaged. Please do not disclose the
details publicly until a fix is released.

## What counts here

- Credential handling: OAuth tokens, S3 keys, SFTP keys, crypt
  passwords, the per-mount remote-control credentials
- The privileged helpers (mount-point creation, the /etc/hosts alias,
  FUSE-T install)
- The rclone subprocess argument surface (secrets must not appear in
  argv; the current design passes them via environment variables and
  the config file)
- The loopback remote-control API on each mounted drive
- Download integrity: the managed rclone installer and any release
  artifact verification

## Design notes worth knowing

- Secrets live in `rclone.conf` (mode 0600), the same format rclone
  itself uses; a Keychain backend is a documented future design
  (docs/adr-0001-keychain-secrets.md)
- Mount-time RC credentials ride environment variables, never argv
- The app runs unprivileged: no root daemon, no kernel extensions
- `docs/security-review.md` records the independent adversarial review
  the v0.1.0 implementation passed

## Scope

Out of scope: vulnerabilities in rclone itself (report those upstream),
and attacks requiring local code execution as your own user.
