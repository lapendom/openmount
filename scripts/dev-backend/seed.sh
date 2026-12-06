#!/bin/bash
# Seeds the local dev backends (svr1 Docker engine, tailnet address)
# with test content, then verifies rclone sees them. Safe to re-run.
set -euo pipefail
cd "$(dirname "$0")/../.."

RCLONE="${RCLONE:-/usr/local/bin/rclone}"
HOST="${DEV_BACKEND_HOST:-100.116.88.76}"
CONF=$(mktemp)
trap 'rm -f "$CONF"' EXIT

touch "$CONF"
"$RCLONE" --config "$CONF" config create devminio s3 \
  provider "Other" endpoint "http://$HOST:9000" \
  access_key_id openmount secret_access_key openmount-dev-secret \
  --non-interactive >/dev/null

# Content (idempotent).
mkdir -p /tmp/om-dev-seed/docs
echo "read me first" > /tmp/om-dev-seed/README.txt
echo "quarterly numbers" > /tmp/om-dev-seed/docs/report.txt
"$RCLONE" --config "$CONF" copy /tmp/om-dev-seed devminio:openmount-dev
rm -rf /tmp/om-dev-seed

# SFTP seed + verify.
"$RCLONE" --config "$CONF" config create devsftp sftp \
  host "$HOST" port 2222 user foo pass pass \
  --non-interactive --obscure >/dev/null
mkdir -p /tmp/om-dev-sftp
echo "hello from sftp" > /tmp/om-dev-sftp/hello.txt
"$RCLONE" --config "$CONF" copy /tmp/om-dev-sftp devsftp: 2>/dev/null || \
  echo "NOTE: SFTP seed skipped (server still starting?)"
rm -rf /tmp/om-dev-sftp

echo "== S3 root:"
"$RCLONE" --config "$CONF" lsd devminio: | sed 's/^/  /'
echo "== openmount-dev bucket content:"
"$RCLONE" --config "$CONF" lsf devminio:openmount-dev | sed 's/^/  /'
echo "== SFTP content:"
"$RCLONE" --config "$CONF" lsf devsftp: | sed 's/^/  /'
echo
echo "Seeded. Wizard values for a LOCAL drive:"
echo "  S3:  service 'S3-compatible', access key 'openmount',"
echo "       secret 'openmount-dev-secret', endpoint http://$HOST:9000"
echo "  SFTP: host $HOST, port 2222, user foo, password pass"
