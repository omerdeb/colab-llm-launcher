#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
L="${ROOT_DIR}/launch.sh"

expect_exit() {
  local want="$1"; shift
  local rc=0
  "$L" "$@" >/dev/null 2>&1 || rc=$?
  [[ "$rc" == "$want" ]] || { echo "FAIL launch.sh $* -> exit $rc (expected $want)" >&2; exit 1; }
}

"$L" --help | grep -q "Usage:"
"$L" --list-models | grep -q "glm53-uncensored"
expect_exit 2 --gpu TPU
expect_exit 2 --model unknown-model
expect_exit 2 --model minimax --quant 4.05
expect_exit 2 --ctx 999
expect_exit 2 --ablation maybe
expect_exit 2 --port 0
expect_exit 2 --remote-port 70000
expect_exit 2 --port
expect_exit 2 --bogus-flag

# Exercise GPU allocation without a Colab account, SSH connection, or GPU.
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/launch-test.XXXXXX")"
trap 'rm -rf "${TMP_DIR:?}"' EXIT
CALL_LOG="${TMP_DIR}/calls.log"
export CALL_LOG
COLAB_BIN="${TMP_DIR}/colab"
COLAB_SSH_KEY="${TMP_DIR}/id_ed25519_test"
export COLAB_BIN COLAB_SSH_KEY
touch "$COLAB_SSH_KEY"

cat >"${TMP_DIR}/colab" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "status" ]]; then
  echo "session not found"
  exit 0
fi
[[ "${1:-}" == "new" ]] || exit 1
printf '%s\n' "$*" >>"${CALL_LOG:?}"
gpu=""
high_mem=0
while (($#)); do
  case "$1" in
    --gpu) gpu="$2"; shift 2 ;;
    --high-mem) high_mem=1; shift ;;
    *) shift ;;
  esac
done
if [[ "$gpu" == "A100" && "$high_mem" == "1" && "${FAIL_HIGH_MEM:-0}" == "1" ]]; then
  echo "Backend rejected accelerator shape high-mem" >&2
  exit 1
fi
exit 0
EOF

cat >"${TMP_DIR}/ssh" <<'EOF'
#!/usr/bin/env bash
exit 42
EOF

cat >"${TMP_DIR}/ssh-keygen" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-l" ]]; then
  echo "256 SHA256:fake test key (ED25519)"
fi
exit 0
EOF
chmod +x "${TMP_DIR}/colab" "${TMP_DIR}/ssh" "${TMP_DIR}/ssh-keygen"
export PATH="${TMP_DIR}:${PATH}"

run_auto() {
  local high_mem="$1"
  local rc=0
  : >"$CALL_LOG"
  if [[ "$high_mem" == "1" ]]; then
    FAIL_HIGH_MEM=1 "$BASH" "$L" --gpu auto --session test-auto --high-mem >"${TMP_DIR}/run.log" 2>&1 || rc=$?
  else
    FAIL_HIGH_MEM=0 "$BASH" "$L" --gpu auto --session test-auto >"${TMP_DIR}/run.log" 2>&1 || rc=$?
  fi
  # The fake SSH provisioning step fails after the allocation assertions.
  [[ "$rc" == "1" ]] || { echo "FAIL mocked launch exit $rc (expected 1)" >&2; exit 1; }
}

run_auto 0
[[ "$(wc -l <"$CALL_LOG" | tr -d ' ')" == "1" ]]
[[ "$(sed -n '1p' "$CALL_LOG")" == "new -s test-auto --gpu A100" ]]
if grep -q -- "--high-mem" "$CALL_LOG"; then
  echo "FAIL default auto unexpectedly requested --high-mem" >&2
  exit 1
fi
grep -q "probing standard A100, then G4, then L4" "${TMP_DIR}/run.log"
if grep -q "High-RAM" "${TMP_DIR}/run.log"; then
  echo "FAIL default auto logged a high-RAM fallback" >&2
  exit 1
fi

run_auto 1
[[ "$(wc -l <"$CALL_LOG" | tr -d ' ')" == "2" ]]
[[ "$(sed -n '1p' "$CALL_LOG")" == "new -s test-auto --gpu A100 --high-mem" ]]
[[ "$(sed -n '2p' "$CALL_LOG")" == "new -s test-auto --gpu A100" ]]
grep -q "probing A100 (--high-mem -> standard), then G4, then L4" "${TMP_DIR}/run.log"
grep -q "High-RAM shape rejected for A100; falling back once to standard A100" "${TMP_DIR}/run.log"

echo "test_launch.sh ok"
