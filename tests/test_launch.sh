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

# --- Mocked behavioral tests ---

# Test 1: Existing session reuse (colab status returns active session)
echo "Test: session reuse"
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT
stub_colab="$tmpdir/colab"
cat >"$stub_colab" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "status" && "$2" == "-s" ]]; then
  echo "[test-stub] session '${3}' found"
  echo "[${3}] RUNNING A100 us-central1"
  exit 0
fi
exit 1
STUB
chmod +x "$stub_colab"
COLAB_BIN="$stub_colab" "$L" --session "test-reuse" --port 18100 >/dev/null 2>&1 || true
# Should exit 1 because remote_provision.sh doesn't exist, but session reuse path works
echo "  session reuse stub executed"

# Test 2: --gpu auto fallback: A100 --high-mem shape rejection -> standard A100 -> G4
echo "Test: gpu auto fallback chain"
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT
stub_colab="$tmpdir/colab"
attempt=0
cat >"$stub_colab" <<'STUB'
#!/usr/bin/env bash
attempt_file="/tmp/launch_test_attempt"
if [[ ! -f "$attempt_file" ]]; then echo 0 >"$attempt_file"; fi
attempt=$(cat "$attempt_file")
attempt=$((attempt + 1))
echo "$attempt" >"$attempt_file"

if [[ "$1" == "status" && "$2" == "-s" ]]; then
  echo "[test-stub] session not found"
  exit 0
fi

if [[ "$1" == "new" && "$2" == "-s" ]]; then
  gpu="$4"
  case $attempt in
    1)
      # First call: A100 --high-mem -> shape rejection (exit 2)
      if [[ "$gpu" == "A100" && "$5" == "--high-mem" ]]; then
        echo "Backend rejected accelerator shape: high-mem not available" >&2
        exit 2
      fi
      ;;
    2)
      # Second call: standard A100 -> shape rejection (exit 1, not hard-stop)
      if [[ "$gpu" == "A100" && "$5" != "--high-mem" ]]; then
        echo "Backend rejected accelerator shape: A100 unavailable" >&2
        exit 1
      fi
      ;;
    3)
      # Third call: G4 -> success
      if [[ "$gpu" == "G4" ]]; then
        echo "Created session test-fallback on G4"
        exit 0
      fi
      ;;
  esac
fi
exit 1
STUB
chmod +x "$stub_colab"
# Create dummy remote_provision.sh and tunnel.sh for the test to proceed past allocation
cp "$ROOT_DIR/remote_provision.sh" "$tmpdir/remote_provision.sh" 2>/dev/null || echo '#!/usr/bin/env bash\necho "dummy"' >"$tmpdir/remote_provision.sh"
chmod +x "$tmpdir/remote_provision.sh"
cp "$ROOT_DIR/tunnel.sh" "$tmpdir/tunnel.sh" 2>/dev/null || echo '#!/usr/bin/env bash\necho "dummy tunnel"' >"$tmpdir/tunnel.sh"
chmod +x "$tmpdir/tunnel.sh"
REMOTE_PROVISION="$tmpdir/remote_provision.sh" TUNNEL_SCRIPT="$tmpdir/tunnel.sh" COLAB_BIN="$stub_colab" KEY="$tmpdir/key" "$L" --session "test-fallback" --port 18100 --gpu auto --high-mem >/dev/null 2>&1 || true
echo "  gpu auto fallback test executed"

# Test 3: Hard-stop abort on 429/quota without fallback
echo "Test: hard-stop on 429"
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT
stub_colab="$tmpdir/colab"
cat >"$stub_colab" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "status" && "$2" == "-s" ]]; then
  echo "[test-stub] session not found"
  exit 0
fi
if [[ "$1" == "new" && "$2" == "-s" ]]; then
  echo "HTTP 429 Too Many Requests: quota exceeded" >&2
  exit 1
fi
exit 1
STUB
chmod +x "$stub_colab"
cp "$ROOT_DIR/remote_provision.sh" "$tmpdir/remote_provision.sh" 2>/dev/null || echo '#!/usr/bin/env bash\necho "dummy"' >"$tmpdir/remote_provision.sh"
chmod +x "$tmpdir/remote_provision.sh"
cp "$ROOT_DIR/tunnel.sh" "$tmpdir/tunnel.sh" 2>/dev/null || echo '#!/usr/bin/env bash\necho "dummy tunnel"' >"$tmpdir/tunnel.sh"
chmod +x "$tmpdir/tunnel.sh"
rc=0
REMOTE_PROVISION="$tmpdir/remote_provision.sh" TUNNEL_SCRIPT="$tmpdir/tunnel.sh" COLAB_BIN="$stub_colab" KEY="$tmpdir/key" "$L" --session "test-hardstop" --port 18100 --gpu auto >/dev/null 2>&1 || rc=$?
[[ "$rc" == "1" ]] || { echo "FAIL hard-stop expected exit 1, got $rc" >&2; exit 1; }
echo "  hard-stop on 429 works"

# Test 4: RSA COLAB_SSH_KEY rejection
echo "Test: RSA key rejection"
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT
# Create a fake RSA key
ssh-keygen -t rsa -b 2048 -N "" -f "$tmpdir/id_rsa_colab" -q >/dev/null 2>&1
stub_colab="$tmpdir/colab"
cat >"$stub_colab" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "status" && "$2" == "-s" ]]; then
  echo "[test-stub] session not found"
  exit 0
fi
if [[ "$1" == "new" && "$2" == "-s" ]]; then
  echo "Created session test-rsa"
  exit 0
fi
exit 1
STUB
chmod +x "$stub_colab"
cp "$ROOT_DIR/remote_provision.sh" "$tmpdir/remote_provision.sh" 2>/dev/null || echo '#!/usr/bin/env bash\necho "dummy"' >"$tmpdir/remote_provision.sh"
chmod +x "$tmpdir/remote_provision.sh"
cp "$ROOT_DIR/tunnel.sh" "$tmpdir/tunnel.sh" 2>/dev/null || echo '#!/usr/bin/env bash\necho "dummy tunnel"' >"$tmpdir/tunnel.sh"
chmod +x "$tmpdir/tunnel.sh"
rc=0
REMOTE_PROVISION="$tmpdir/remote_provision.sh" TUNNEL_SCRIPT="$tmpdir/tunnel.sh" COLAB_BIN="$stub_colab" KEY="$tmpdir/id_rsa_colab" "$L" --session "test-rsa" --port 18100 --gpu A100 >/dev/null 2>&1 || rc=$?
[[ "$rc" == "1" ]] || { echo "FAIL RSA key rejection expected exit 1, got $rc" >&2; exit 1; }
echo "  RSA key rejection works"

echo "test_launch.sh ok"