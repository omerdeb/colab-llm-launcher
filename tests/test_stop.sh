#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
S="${ROOT_DIR}/stop.sh"

expect_exit() {
  local want="$1"; shift
  local rc=0
  "$S" "$@" >/dev/null 2>&1 || rc=$?
  [[ "$rc" == "$want" ]] || { echo "FAIL stop.sh $* -> exit $rc (expected $want)" >&2; exit 1; }
}

"$S" --help | grep -q "Usage:"
expect_exit 2 -p
expect_exit 2 --bogus
expect_exit 2 -p 0
expect_exit 2 --port 70000
rc=0
COLAB_BIN="/nonexistent/colab-cli" "$S" --session "ci-isolated-$$" --port 59999 >/dev/null 2>&1 || rc=$?
[[ "$rc" == "1" ]] || { echo "FAIL missing COLAB_BIN -> exit $rc" >&2; exit 1; }

# --tunnel-only: should skip COLAB_BIN requirement and exit 0
"$S" --help | grep -q -- "--tunnel-only"
rc=0
COLAB_BIN="/nonexistent/colab-cli" "$S" --session "ci-tunnel-only-$$" --port 59998 --tunnel-only >/dev/null 2>&1 || rc=$?
[[ "$rc" == "0" ]] || { echo "FAIL --tunnel-only with missing COLAB_BIN -> exit $rc (expected 0)" >&2; exit 1; }

# --tunnel-only with invalid port should still exit 2
expect_exit 2 --tunnel-only -p 0
expect_exit 2 --tunnel-only --port 70000

# --tunnel-only kills dummy tunnel process and removes PID file
sleep 10 &
mock_pid=$!
PID_FILE="/tmp/glm53-colab-ci-stoptest-$$-19100.pid"
echo "$mock_pid" > "$PID_FILE"
rc=0
COLAB_BIN="/nonexistent/colab-cli" "$S" --session "ci-stoptest-$$" --port 19100 --tunnel-only >/dev/null 2>&1 || rc=$?
[[ "$rc" == "0" ]] || { echo "FAIL --tunnel-only kill mock -> exit $rc" >&2; kill "$mock_pid" 2>/dev/null || true; exit 1; }
[[ ! -f "$PID_FILE" ]] || { echo "FAIL PID file not removed" >&2; kill "$mock_pid" 2>/dev/null || true; exit 1; }
# Clean up mock process if still running
kill "$mock_pid" 2>/dev/null || true

# --tunnel-only with non-existent PID file should not error
rc=0
COLAB_BIN="/nonexistent/colab-cli" "$S" --session "ci-no-pid-$$" --port 19101 --tunnel-only >/dev/null 2>&1 || rc=$?
[[ "$rc" == "0" ]] || { echo "FAIL --tunnel-only no PID file -> exit $rc" >&2; exit 1; }

# --- Mocked behavioral tests per issue #26 ---

# Test 1: Terminating a dummy sleep process and removing PID file
echo "Test: dummy process termination and PID file cleanup"
tmpdir="$(mktemp -d)"
cleanup1() { rm -rf "$tmpdir"; }
stub_colab="$tmpdir/colab"
cat >"$stub_colab" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "stop" && "$2" == "-s" ]]; then
  echo "[stub] stop -s $3"
  exit 0
fi
if [[ "$1" == "sessions" ]]; then
  echo "[stub] sessions"
  exit 0
fi
if [[ "$1" == "usage" ]]; then
  echo "[stub] usage"
  exit 0
fi
exit 1
STUB
chmod +x "$stub_colab"

# Create a dummy sleep process and PID file
sleep 100 &
dummy_pid=$!
SESSION="test-stop-$$"
LOCAL_PORT=18100
PID_FILE="/tmp/glm53-colab-${SESSION}-${LOCAL_PORT}.pid"
echo "$dummy_pid" >"$PID_FILE"
cleanup1_dummy() { kill $dummy_pid 2>/dev/null || true; rm -f "$PID_FILE"; }

COLAB_BIN="$stub_colab" SESSION="$SESSION" LOCAL_PORT="$LOCAL_PORT" "$S" >/dev/null 2>&1 || rc=$?
[[ "$rc" == "0" ]] || { echo "FAIL stop.sh expected exit 0, got $rc" >&2; cleanup1_dummy; cleanup1; exit 1; }

# Check PID file is gone
[[ ! -f "$PID_FILE" ]] || { echo "FAIL PID file not cleaned up" >&2; cleanup1_dummy; cleanup1; exit 1; }

# Check dummy process is dead
! kill -0 "$dummy_pid" 2>/dev/null || { echo "FAIL dummy process not killed" >&2; cleanup1_dummy; cleanup1; exit 1; }

cleanup1_dummy
cleanup1
echo "  dummy process termination and PID file cleanup works"

# Test 2: Invoking stop/sessions/usage on stub COLAB_BIN
echo "Test: COLAB_BIN stop/sessions/usage invocation"
tmpdir="$(mktemp -d)"
cleanup2() { rm -rf "$tmpdir"; }
stub_colab="$tmpdir/colab"
cat >"$stub_colab" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "stop" && "$2" == "-s" ]]; then
  echo "[stub] stop -s $3" >&2
  echo "stop_called=1" > "$TMPDIR/stop_called"
  exit 0
fi
if [[ "$1" == "sessions" ]]; then
  echo "[stub] sessions" >&2
  echo "sessions_called=1" > "$TMPDIR/sessions_called"
  exit 0
fi
if [[ "$1" == "usage" ]]; then
  echo "[stub] usage" >&2
  echo "usage_called=1" > "$TMPDIR/usage_called"
  exit 0
fi
exit 1
STUB
chmod +x "$stub_colab"

SESSION="test-stop2-$$"
LOCAL_PORT=18101
PID_FILE="/tmp/glm53-colab-${SESSION}-${LOCAL_PORT}.pid"
# No PID file this time - just test the COLAB_BIN calls

TMPDIR="$tmpdir" COLAB_BIN="$stub_colab" SESSION="$SESSION" LOCAL_PORT="$LOCAL_PORT" "$S" >/dev/null 2>&1 || rc=$?
[[ "$rc" == "0" ]] || { echo "FAIL stop.sh expected exit 0, got $rc" >&2; cleanup2; exit 1; }

# Check that all three commands were called
[[ -f "$tmpdir/stop_called" ]] || { echo "FAIL stop not called" >&2; cleanup2; exit 1; }
[[ -f "$tmpdir/sessions_called" ]] || { echo "FAIL sessions not called" >&2; cleanup2; exit 1; }
[[ -f "$tmpdir/usage_called" ]] || { echo "FAIL usage not called" >&2; cleanup2; exit 1; }

cleanup2
echo "  COLAB_BIN stop/sessions/usage invocation works"

# Test 3: Invalid port handling
echo "Test: invalid port handling"
tmpdir="$(mktemp -d)"
cleanup3() { rm -rf "$tmpdir"; }
rc=0
"$S" --port abc >/dev/null 2>&1 || rc=$?
[[ "$rc" == "2" ]] || { echo "FAIL invalid port expected exit 2, got $rc" >&2; cleanup3; exit 1; }
rc=0
"$S" --port 0 >/dev/null 2>&1 || rc=$?
[[ "$rc" == "2" ]] || { echo "FAIL port 0 expected exit 2, got $rc" >&2; cleanup3; exit 1; }
rc=0
"$S" --port 65536 >/dev/null 2>&1 || rc=$?
[[ "$rc" == "2" ]] || { echo "FAIL port 65536 expected exit 2, got $rc" >&2; cleanup3; exit 1; }
cleanup3
echo "  invalid port handling works"

echo "test_stop.sh ok"