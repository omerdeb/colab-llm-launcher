#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="${ROOT_DIR}/tunnel.sh"

expect_exit() {
  local want="$1"; shift
  local rc=0
  "$T" "$@" >/dev/null 2>&1 || rc=$?
  [[ "$rc" == "$want" ]] || { echo "FAIL tunnel.sh $* -> exit $rc (expected $want)" >&2; exit 1; }
}

"$T" --help | grep -q "Usage:"
expect_exit 2 -p 0
expect_exit 2 --port 65536
expect_exit 2 --remote-port abc
expect_exit 2 --timeout 0
expect_exit 2 --session
expect_exit 2 --bogus
rc=0
COLAB_BIN="/nonexistent/colab-cli" "$T" -s test-tunnel-ci >/dev/null 2>&1 || rc=$?
[[ "$rc" == "1" ]] || { echo "FAIL missing COLAB_BIN -> exit $rc" >&2; exit 1; }

# Session name validation (#20): reject empty/slash/whitespace with exit 2
expect_exit 2 --session ""
expect_exit 2 --session "../x"
expect_exit 2 --session "a/b"
expect_exit 2 --session "a b"
rc=0; SESSION="" "$T" >/dev/null 2>&1 || rc=$?
[[ "$rc" == "2" ]] || { echo "FAIL empty SESSION env -> exit $rc (expected 2)" >&2; exit 1; }
rc=0; SESSION="a b" "$T" >/dev/null 2>&1 || rc=$?
[[ "$rc" == "2" ]] || { echo "FAIL invalid SESSION env -> exit $rc (expected 2)" >&2; exit 1; }
# Valid dotted name passes validation (fails later on missing Colab CLI)
rc=0; COLAB_BIN="/nonexistent/colab-cli" "$T" --session dev.v1-test >/dev/null 2>&1 || rc=$?
[[ "$rc" == "1" ]] || { echo "FAIL valid session dev.v1-test -> exit $rc (expected 1)" >&2; exit 1; }

echo "test_tunnel.sh ok"
