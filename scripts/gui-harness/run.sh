#!/bin/bash
# GUI harness runner for the OpenMount v0.2.1 sweep.
# Usage:
#   scripts/gui-harness/run.sh preflight
#   scripts/gui-harness/run.sh flow <name> [--app <binary>] [--expect baseline|fixed]
#   scripts/gui-harness/run.sh all   [--app <binary>] [--expect fixed]
# Flows live in flows.sh; driving helpers in lib.sh. Each flow is fully
# isolated: the app runs with CFFIXED_USER_HOME under .omo/evidence/.
set -uo pipefail
HARNESS_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$HARNESS_DIR/../.." && pwd)"
cd "$REPO_ROOT"
# shellcheck source=scripts/gui-harness/lib.sh
source "$HARNESS_DIR/lib.sh"
# shellcheck source=scripts/gui-harness/flows.sh
source "$HARNESS_DIR/flows.sh"

APP="build/release/OpenMount"
EXPECT="fixed"
STUB="$HARNESS_DIR/stub-rclone.sh"
EVID_ROOT="$REPO_ROOT/.omo/evidence/v0.2.1"

cmd="${1:-}"; shift || true
flow_name=""
if [ "$cmd" = "flow" ] && [ $# -gt 0 ] && [[ "$1" != --* ]]; then
  flow_name="$1"; shift
fi
while [ $# -gt 0 ]; do
  case "$1" in
    --app) APP="$2"; shift 2 ;;
    --expect) EXPECT="$2"; shift 2 ;;
    *) shift ;;
  esac
done

real_store="$HOME/Library/Application Support/OpenMount"
conf_hash_before=""

preflight() {
  local fail=0
  # a) No second instance (mounts survive quit by design; one app at a time).
  if [ -n "$(harness_app_pid)" ]; then
    echo "PREFLIGHT-FAIL: an OpenMount instance is running - quit it first (mounts survive)"
    fail=1
  fi
  # b) Isolation: launch against a scratch home and verify the store lands
  #    there and the real rclone.conf is untouched.
  local scratch="$EVID_ROOT/preflight"
  rm -rf "$scratch"; mkdir -p "$scratch"
  conf_hash_before=$(shasum "$real_store/rclone.conf" 2>/dev/null | cut -d' ' -f1)
  local pid; pid=$(harness_launch "$APP" "$scratch/home") || { echo "PREFLIGHT-FAIL: app did not launch"; return 1; }
  sleep 3
  local isolated_store; isolated_store=$(harness_store_dir "$scratch/home")
  if [ ! -d "$isolated_store" ]; then
    echo "PREFLIGHT-FAIL: isolated store was NOT used ($isolated_store missing) - CFFIXED_USER_HOME ignored; add the OPENMOUNT_HOME seam"
    harness_quit_app; return 1
  fi
  local conf_hash_after; conf_hash_after=$(shasum "$real_store/rclone.conf" 2>/dev/null | cut -d' ' -f1)
  if [ "$conf_hash_before" != "$conf_hash_after" ]; then
    echo "PREFLIGHT-FAIL: the real rclone.conf changed during the isolated run"
    harness_quit_app; return 1
  fi
  # c) The wizard window opens and its text is readable.
  if ! harness_window_text | grep -q "Choose a provider"; then
    echo "PREFLIGHT-FAIL: wizard text not readable (Accessibility?)"
    harness_quit_app; return 1
  fi
  harness_quit_app
  rm -rf "$scratch"
  echo "PREFLIGHT-PASS (isolation + accessibility + single instance)"
  return $fail
}

run_flow() {
  local name="$1"
  local fn="flow_$name"
  if ! declare -f "$fn" >/dev/null; then
    echo "ERROR: unknown flow: $name"; return 2
  fi
  local evid="$EVID_ROOT/$name-$EXPECT"
  rm -rf "$evid"; mkdir -p "$evid"
  echo "--- flow $name (expect: $EXPECT, app: $APP)"
  # orca cannot track a bare process named exactly like a bundled app
  # (OpenMount); give the target binary a unique process name per run.
  local target="$evid/target-app"
  cp "$APP" "$target"; chmod +x "$target"
  # shellcheck disable=SC2094
  ( "$fn" "$target" "$evid/home" "$EXPECT" "$STUB" ) 2>&1 | tee "$evid/flow.log"
  local rc=${PIPESTATUS[0]}
  rm -f "$target"
  [ "$rc" -eq 0 ] && echo "FLOW-PASS: $name" || echo "FLOW-FAIL: $name (exit $rc)"
  return "$rc"
}

case "$cmd" in
  preflight) preflight ;;
  flow) run_flow "$flow_name" ;;
  all)
    rc=0
    for f in u1_dup_path d1_mount_failure d5_missing_section d9_crypt_test d4_finishing d6_cancel_orphan d7_cancel_alert; do
      run_flow "$f" || rc=1
    done
    exit "$rc"
    ;;
  *) echo "usage: $0 preflight | flow <name> | all [--app <binary>] [--expect baseline|fixed]"; exit 64 ;;
esac
