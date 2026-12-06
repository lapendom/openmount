#!/bin/bash
# OAuth stub for the GUI harness: execs the REAL rclone (same pid, so the
# app's pgrep-signature adoption is unchanged) but intercepts the flows
# the harness needs:
#   - `authorize <type>`: prints a canned token block (no browser), with
#     an artificial delay from $STUB_AUTHORIZE_DELAY (default 1s).
#   - everything else passes through untouched.
# The canned token's access_token is a synthetic string (gitleaks-safe).
# Selected through settings.preferredRclonePath in the isolated config.
REAL="${STUB_REAL_RCLONE:-/usr/local/bin/rclone}"

if [ "${1:-}" = "--selftest" ]; then
  echo "stub ok"; exit 0
fi

if [ "${1:-}" = "authorize" ]; then
  delay="${STUB_AUTHORIZE_DELAY:-1}"
  [ "$delay" -gt 0 ] 2>/dev/null && sleep "$delay"
  cat << 'EOF'
NOTICE: Log in and authorize rclone for access
NOTICE: Waiting for code...
Got code
Paste the following into your remote machine --->
{"access_token":"harness-stub-access-token","token_type":"Bearer","refresh_token":"harness-stub-refresh","expiry":"2099-01-01T00:00:00.000Z"}
<---End paste
EOF
  exit 0
fi

# D6: delay the remote creation so the cancel race window is testable.
# rclone args: --config <path> config create <name> ...
if [ "${3:-}" = "config" ] && [ "${4:-}" = "create" ] && [ -n "${STUB_CONFIG_DELAY:-}" ]; then
  sleep "$STUB_CONFIG_DELAY"
fi

exec "$REAL" "$@"
