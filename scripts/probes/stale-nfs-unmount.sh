#!/bin/bash
# D2 environment probe: what actually clears a stale rclone NFS mount
# whose server process was SIGKILLed? Verdicts:
#   P-A: diskutil unmount force works
#   P-B: only /sbin/umount -f works
#   P-C: neither works (refuse-and-explain branch)
# Usage: scripts/probes/stale-nfs-unmount.sh [evidence-dir]
set -uo pipefail
cd "$(dirname "$0")/../.."

EVID="${1:-.omo/evidence/v0.2.1/probe}"
mkdir -p "$EVID"
WORK=$(mktemp -d /tmp/om-probe-XXXX)
SRC="$WORK/src"; MNT="$WORK/mnt"
mkdir -p "$SRC" "$MNT"
# The mount table shows the RESOLVED path (/tmp -> /private/tmp): every
# grep and unmount must use the realpath.
MNT_REAL=$(realpath "$MNT")
echo "probe" > "$SRC/seed.txt"
RCLONE="${RCLONE:-/usr/local/bin/rclone}"
SUMMARY="$EVID/stale-nfs-probe.txt"
: > "$SUMMARY"

cleanup() {
  /sbin/umount -f "$MNT_REAL" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT

# 1. Mount a local remote through the app's own engine.
"$RCLONE" nfsmount "$SRC" "$MNT" --vfs-cache-mode writes --log-level INFO >/dev/null 2>&1 &
RPID=$!
for _ in $(seq 1 30); do
  /sbin/mount | grep -q " $MNT_REAL " && break
  sleep 0.5
done
{
  echo "== mount line:"
  /sbin/mount | grep " $MNT_REAL " | head -1
} >> "$SUMMARY"
if ! /sbin/mount | grep -q " $MNT_REAL "; then
  echo "PROBE-ERROR: mount never appeared" | tee -a "$SUMMARY"
  exit 2
fi

# 2. Worst case: SIGKILL the server.
kill -9 "$RPID" 2>/dev/null
wait "$RPID" 2>/dev/null
sleep 1
{
  echo "== after SIGKILL (stale?):"
  /sbin/mount | grep " $MNT_REAL " | head -1 || echo "(entry gone)"
} >> "$SUMMARY"
if ! /sbin/mount | grep -q " $MNT_REAL "; then
  echo "verdict: P-A (mount self-cleaned on server death)" | tee -a "$SUMMARY"
  exit 0
fi

# 3. Escalation ladder, each with a hard timeout.
try_step() {
  local label=$1 cmd=$2 timeout_s=$3
  local start end rc out
  start=$(date +%s)
  out=$(timeout "$timeout_s" $cmd 2>&1)
  rc=$?
  end=$(date +%s)
  echo "== $label: exit=$rc duration=$((end - start))s out: $(echo "$out" | head -1)" >> "$SUMMARY"
  /sbin/mount | grep -q " $MNT_REAL " || return 0   # cleared
  return 1
}

if try_step "diskutil unmount" "diskutil unmount $MNT_REAL" 20; then
  echo "verdict: P-A (plain diskutil unmount cleared it)" | tee -a "$SUMMARY"
  exit 0
fi
if try_step "diskutil unmount force" "diskutil unmount force $MNT_REAL" 20; then
  echo "verdict: P-A (diskutil unmount force cleared it)" | tee -a "$SUMMARY"
  exit 0
fi
if try_step "/sbin/umount -f" "/sbin/umount -f $MNT_REAL" 10; then
  echo "verdict: P-B (only umount -f cleared it)" | tee -a "$SUMMARY"
  exit 0
fi
echo "verdict: P-C (nothing cleared the stale mount)" | tee -a "$SUMMARY"
exit 1
