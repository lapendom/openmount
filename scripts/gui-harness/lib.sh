#!/bin/bash
# GUI harness library: orca (discovery + clicks) + System Events
# (keystrokes into focused fields). System Events alone cannot read
# SwiftUI button labels; orca's accessibility bridge can.

# The System Events/orca process name equals the executable's FILENAME.
HARNESS_PROC="OpenMount"
HARNESS_PID=""
# All orca calls address the app by PID: orca's app-name registry is
# cached and unreliable for freshly-launched bare binaries; pids are
# always current.
harness_orca_selector() { echo "pid:${HARNESS_PID:-0}"; }
harness_set_app() {
  HARNESS_PROC="$(basename "$1")"
}

harness_app_pid() { pgrep -x "$HARNESS_PROC" | head -1; }

harness_quit_app() {
  local pid; pid=$(harness_app_pid)
  [ -n "$pid" ] && kill "$pid" 2>/dev/null
  for _ in $(seq 1 20); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.5
  done
  kill -9 "$pid" 2>/dev/null
}

# Launch the app binary DIRECTLY (never `open`: it scrubs the
# environment) with the isolated home; wait for the wizard window.
harness_launch() {
  local app="$1" home="$2"
  harness_set_app "$app"
  CFFIXED_USER_HOME="$home" "$app" >/dev/null 2>&1 &
  local pid=$!
  HARNESS_PID="$pid"
  for _ in $(seq 1 40); do
    [ "$(orca computer list-windows --app "$(harness_orca_selector)" --json 2>/dev/null | python3 -c 'import sys,json
try:
    d = json.load(sys.stdin)
    print(len(d.get("result", {}).get("windows", [])))
except Exception:
    print(0)')" -ge 1 ] && { echo "$pid"; return 0; }
    sleep 0.5
  done
  echo "ERROR: app window never appeared" >&2
  return 1
}

# Full accessibility state (elements, labels, values), one per line.
harness_state() {
  orca computer get-app-state --app "$(harness_orca_selector)" --no-screenshot 2>/dev/null
}

# The wizard's visible text (labels + values, greppable).
harness_window_text() {
  harness_state | sed -E 's/^[[:space:]]*[0-9]+ [a-z ]+ ?//' | grep -vE '^(--[]*$|[0-9,\.]+$)'
}

# Wait until the wizard text contains a string (or timeout).
harness_wait_text() {
  local needle="$1" timeout="${2:-20}"
  local deadline=$(( $(date +%s) + timeout ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if harness_window_text | grep -qF "$needle"; then return 0; fi
    sleep 0.5
  done
  return 1
}

# Click the button whose accessibility label contains the needle.
# Snapshots the tree immediately before the click (indices shift on
# navigation/focus changes).
harness_click() {
  local needle="$1"
  local idx
  idx=$(harness_state | grep -E "^[[:space:]]*[0-9]+ button" | grep -F "$needle" | head -1 | sed -E 's/^[[:space:]]*([0-9]+).*/\1/')
  if [ -z "$idx" ]; then
    echo "not-found: $needle" >&2
    return 1
  fi
  orca computer click --app "$(harness_orca_selector)" --element-index "$idx" --no-screenshot >/dev/null 2>&1
}


# Bring the app frontmost and let activation settle (the FIRST
# keystroke typed during activation is lost).
harness_activate() {
  osascript -e "tell application \"System Events\" to tell process \"$HARNESS_PROC\" to set frontmost to true" >/dev/null 2>&1
  sleep 1
}

# Fill a text field by placeholder. The field NUMBER within the main
# scroll area is derived from orca's element order (orca and System
# Events enumerate the same AX children); the field is focused via a
# positional specifier and typed into with real keystrokes (SwiftUI
# bindings do NOT fire from AX set-value; typing does).
harness_fill_field() {
  local placeholder="$1" text="$2"
  local field_k
  field_k=$(harness_state | grep -E "^[[:space:]]*[0-9]+ (secure )?text field" | grep -nF "$placeholder" | head -1 | cut -d: -f1)
  if [ -z "$field_k" ]; then
    echo "not-found: $placeholder" >&2
    return 1
  fi
  local attempt
  for attempt in 1 2 3; do
    osascript -e "tell application \"System Events\"
      tell process \"$HARNESS_PROC\"
        set frontmost to true
        delay 0.3
        set focused of (text field $field_k of scroll area 1 of group 1 of window 1) to true
        delay 0.2
        keystroke \"a\" using command down
        keystroke \"$text\"
      end tell
    end tell" >/dev/null 2>&1
    sleep 0.4
    # Verify: non-secure fields must show a Value in the tree.
    if harness_state | grep -E "^[[:space:]]*[0-9]+ text field" | grep -F "$placeholder" | grep -q "Value:"; then
      return 0
    fi
    # Secure fields are always redacted; accept after typing.
    if harness_state | grep -E "^[[:space:]]*[0-9]+ secure text field" | grep -qF "$placeholder"; then
      [ "$attempt" -eq 3 ] && return 0
    fi
  done
  echo "fill-failed: $placeholder" >&2
  return 1
}

# Click the Nth checkbox in the wizard (1-based, from orca's order).
harness_click_checkbox() {
  local n="$1"
  local idx
  idx=$(harness_state | grep -E "^[[:space:]]*[0-9]+ checkbox" | sed -n "${n}p" | sed -E 's/^[[:space:]]*([0-9]+).*/\1/')
  if [ -z "$idx" ]; then
    echo "no-checkbox-$n" >&2
    return 1
  fi
  orca computer click --app "$(harness_orca_selector)" --element-index "$idx" --no-screenshot >/dev/null 2>&1
  sleep 0.3
}

# --- state inspection -------------------------------------------------------

harness_store_dir() { echo "$1/Library/Application Support/OpenMount"; }
harness_config_json() { echo "$(harness_store_dir "$1")/config.json"; }
harness_conf_sections() {
  grep -E "^\[" "$(harness_store_dir "$1")/rclone.conf" 2>/dev/null | tr -d '[]' || true
}
harness_seed_config() {
  local home="$1" json="$2"
  mkdir -p "$(harness_store_dir "$home")"
  printf '%s' "$json" > "$(harness_config_json "$home")"
  touch "$(harness_store_dir "$home")/rclone.conf"
}
