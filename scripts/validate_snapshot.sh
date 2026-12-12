#!/usr/bin/env bash
set -uo pipefail

RUNTIME="container-krun-runtime"
IMAGE="alpine:3.20"
INSTALL=0
RESULT_ROOT="validation-results"

usage() {
  cat <<'USAGE'
Usage: scripts/validate_snapshot.sh [options]

Validate running-container snapshot/export through Apple Container's public CLI.

Options:
  --install          Build/install this checkout and restart Apple Container.
  --runtime NAME     Runtime name (default: container-krun-runtime).
  --image IMAGE      Image (default: alpine:3.20).
  --result-root DIR  Output directory (default: validation-results).
  -h, --help         Show help.
USAGE
}
while (($#)); do
  case "$1" in
    --install) INSTALL=1; shift ;;
    --runtime) RUNTIME="${2:?missing runtime}"; shift 2 ;;
    --image) IMAGE="${2:?missing image}"; shift 2 ;;
    --result-root) RESULT_ROOT="${2:?missing result root}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

for c in container mise git tar python3 ps; do command -v "$c" >/dev/null || { echo "missing $c" >&2; exit 1; }; done
STAMP="$(date -u '+%Y%m%dT%H%M%SZ')"
PREFIX="krun-snapshot-${STAMP}-$$"
ID="$PREFIX-live"
RESULT_DIR="$RESULT_ROOT/snapshot-${STAMP}-$$"
ARCHIVE="$RESULT_ROOT/container-krun-runtime-snapshot-${STAMP}-$$.tar.gz"
mkdir -p "$RESULT_DIR"

# shellcheck source=scripts/validation_common.sh
source "$(dirname "${BASH_SOURCE[0]}")/validation_common.sh"

finish() {
  {
    echo "runtime=$RUNTIME"
    echo "image=$IMAGE"
    echo "passes=$PASSES"
    echo "failures=$FAILURES"
  } >"$RESULT_DIR/SUMMARY.txt"
  tar -czf "$ARCHIVE" -C "$RESULT_ROOT" "$(basename "$RESULT_DIR")"
  echo "archive: $ARCHIVE"
}

check() {
  local label="$1"
  shift
  if "$@"; then
    pass "$label"
  else
    fail "$label"
  fi
}

cleanup() {
  container delete --force "$ID" >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

{
  echo "git_head=$(git rev-parse HEAD 2>/dev/null || true)"
  echo "container_version=$(container --version 2>&1 || true)"
  echo "runtime=$RUNTIME"
  echo "image=$IMAGE"
} >"$RESULT_DIR/environment.txt"

if ((INSTALL)); then
  require_run mise_doctor "mise run doctor" mise run doctor
  require_run mise_check "mise run check" mise run check
  require_run mise_test "mise run test" mise run test
  require_run mise_install "mise run install" mise run install
  require_run system_stop "container system stop" container system stop
  require_run system_start "container system start" container system start
fi

require_run start "snapshot test container started" \
  container run -d --name "$ID" --runtime "$RUNTIME" --network none "$IMAGE" \
  sh -c 'trap "exit 0" TERM; while :; do sleep 1; done'
require_run seed "seeded root filesystem" \
  container exec "$ID" sh -c 'printf before-export >/snapshot-before.txt; sync'

LIVE_TAR="$RESULT_DIR/live-export.tar"
check "live container export" \
  run_capture live_export container export --output "$LIVE_TAR" "$ID"
if tar -tf "$LIVE_TAR" >"$RESULT_DIR/live-export-list.txt" 2>&1 && grep -q 'snapshot-before.txt' "$RESULT_DIR/live-export-list.txt"; then
  member="$(grep 'snapshot-before.txt' "$RESULT_DIR/live-export-list.txt" | head -1)"
  tar -xOf "$LIVE_TAR" "$member" >"$RESULT_DIR/live-export-value.txt" 2>&1 || true
  check "export contains pre-freeze data" \
    grep -qx 'before-export' "$RESULT_DIR/live-export-value.txt"
else
  fail "export contains snapshot-before.txt"
fi

check "container remains writable after export" \
  run_capture post_export_health container exec "$ID" sh -c 'printf after-export >/snapshot-after.txt; cat /snapshot-before.txt /snapshot-after.txt'

SECOND_TAR="$RESULT_DIR/second-export.tar"
check "second live export" \
  run_capture second_export container export --output "$SECOND_TAR" "$ID"
if tar -tf "$SECOND_TAR" >"$RESULT_DIR/second-export-list.txt" 2>&1 && grep -q 'snapshot-after.txt' "$RESULT_DIR/second-export-list.txt"; then
  pass "second export sees post-first-export writes"
else
  fail "second export sees post-first-export writes"
fi

# Force a caller-side export-output failure after RuntimeClient.snapshotDisk has
# completed. The nonexistent parent makes the final archive move fail; the
# container must already have been thawed before that move is attempted.
if run_capture output_failure container export --output "$RESULT_DIR/missing-parent/export.tar" "$ID"; then
  fail "export output failure is reported"
else
  pass "export output failure is reported"
fi
check "container remains usable after failed export output" \
  run_capture after_failure_health container exec "$ID" sh -c 'echo snapshot-health-ok; test -f /snapshot-before.txt'

container system logs --debug --last 5m >"$RESULT_DIR/system-logs.txt" 2>&1 || true
grep -E "$ID|snapshotDisk|filesystemOperation" "$RESULT_DIR/system-logs.txt" \
  >"$RESULT_DIR/system-logs-relevant.txt" 2>/dev/null || true

check "container stopped" \
  run_capture stop container stop "$ID"
check "container deleted" \
  run_capture delete container delete "$ID"
check "snapshot runtime/helper cleanup" \
  wait_for_runtime_cleanup "$ID" 10

finish
trap - EXIT INT TERM
((FAILURES==0))
