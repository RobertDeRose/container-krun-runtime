#!/usr/bin/env bash
# Collectors set RESULT_DIR before sourcing this file. Keep scenario-specific
# deadlines, diagnostics and resource cleanup in the calling script.
PASSES=0
FAILURES=0

log() {
  printf '%s\n' "$*" | tee -a "$RESULT_DIR/progress.txt"
}

pass() {
  PASSES=$((PASSES + 1))
  printf 'PASS: %s\n' "$*" | tee -a "$RESULT_DIR/results.txt"
}

fail() {
  printf 'FAIL: %s\n' "$*" | tee -a "$RESULT_DIR/results.txt" >&2
  FAILURES=$((FAILURES + 1))
}

run_capture() {
  local name="$1"
  local status=0
  shift
  # Keep capture errors distinct from every possible child exit status.
  CAPTURE_FAILED=1
  {
    printf '$' && printf ' %q' "$@" && printf '\n' || return 1
    "$@" || status=$?
    printf '\nexit_status=%d\n' "$status"
  } >"$RESULT_DIR/$name.txt" 2>&1 || return 1
  CAPTURE_FAILED=0
  return "$status"
}

expect_status() {
  local expected="$1" name="$2" status=0
  shift 2
  run_capture "$name" "$@" || status=$?
  if ((CAPTURE_FAILED)); then
    fail "$name output capture failed"
  elif ((status == expected)); then
    pass "$name exited $expected"
  else
    fail "$name exited $status, expected $expected"
  fi
}

expect_success() {
  local name="$1"
  shift
  if run_capture "$name" "$@"; then
    pass "$name"
  else
    fail "$name"
  fi
}

expect_failure() {
  local name="$1"
  shift
  if run_capture "$name" "$@"; then
    fail "$name unexpectedly succeeded"
  elif ((CAPTURE_FAILED)); then
    fail "$name output capture failed"
  else
    pass "$name rejected"
  fi
}

# Collectors that use required steps define finish to archive their diagnostics.
require_run() {
  local name="$1" label="$2"
  shift 2
  if run_capture "$name" "$@"; then
    pass "$label"
  else
    fail "$label"
    finish
    exit 1
  fi
}

container_state() {
  container inspect "$1" 2>/dev/null | python3 -c '
import json, sys
try:
    items = json.load(sys.stdin)
    print(items[0]["status"]["state"])
except Exception:
    raise SystemExit(1)
' 2>/dev/null
}

wait_for_state() {
  local id="$1"
  local expected="$2"
  local timeout_seconds="${3:-${STATE_TIMEOUT_SECONDS:-20}}"
  local deadline=$((SECONDS + timeout_seconds))
  while ((SECONDS < deadline)); do
    if [[ "$(container_state "$id" || true)" == "$expected" ]]; then
      return 0
    fi
    sleep 0.1
  done
  return 1
}

wait_for_runtime_cleanup() {
  local id="$1"
  local timeout_seconds="${2:-15}"
  local deadline=$((SECONDS + timeout_seconds))
  local processes
  while ((SECONDS < deadline)); do
    # Capture first so a failed process listing cannot count as successful cleanup.
    processes="$(/bin/ps -axo command=)" || return 1
    if awk -v id="$id" -v runtime="$RUNTIME" '
      index($0, id) && (index($0, runtime) ||
          (runtime == "container-krun-runtime" && index($0, "container-krun-vmm-helper"))) { found = 1 }
      END { exit found ? 1 : 0 }
    ' <<<"$processes"; then
      return 0
    fi
    sleep 0.25
  done
  return 1
}

list_krun_runtime_dirs() {
  local directory
  for directory in /tmp/ckr-*; do
    [[ -d "$directory" ]] || continue
    printf '%s\n' "$directory"
  done | sort
}
