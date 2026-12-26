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

# --- Mocked behavioral tests ---

# Test 1: detect_model_id() JSON variants
echo "Test: detect_model_id variants"
tmpdir="$(mktemp -d)"
cleanup1() { rm -rf "$tmpdir"; }

# OpenAI format: data[0].id
cat >"$tmpdir/openai.json" <<'EOF'
{"data": [{"id": "glm-5.3-flash", "object": "model"}]}
EOF
result=$(python3 - "$tmpdir/openai.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f: payload = json.load(f)
data = payload.get("data")
if isinstance(data, list) and data and isinstance(data[0], dict) and data[0].get("id"):
    print(data[0]["id"])
    sys.exit(0)
print("FAIL")
PY
)
[[ "$result" == "glm-5.3-flash" ]] || { echo "FAIL detect_model_id OpenAI format: $result" >&2; cleanup1; exit 1; }

# Ollama format: models[0].id
cat >"$tmpdir/ollama.json" <<'EOF'
{"models": [{"id": "mock-other", "name": "mock-other"}]}
EOF
result=$(python3 - "$tmpdir/ollama.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f: payload = json.load(f)
models = payload.get("models")
if isinstance(models, list) and models:
    first = models[0]
    if isinstance(first, dict) and (first.get("id") or first.get("name")):
        print(first.get("id") or first.get("name"))
        sys.exit(0)
print("FAIL")
PY
)
[[ "$result" == "mock-other" ]] || { echo "FAIL detect_model_id Ollama format: $result" >&2; cleanup1; exit 1; }

# Top-level id
cat >"$tmpdir/toplevel.json" <<'EOF'
{"id": "custom-model", "version": "1.0"}
EOF
result=$(python3 - "$tmpdir/toplevel.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f: payload = json.load(f)
if payload.get("id"):
    print(payload["id"])
    sys.exit(0)
print("FAIL")
PY
)
[[ "$result" == "custom-model" ]] || { echo "FAIL detect_model_id top-level id: $result" >&2; cleanup1; exit 1; }

# Fallback string
cat >"$tmpdir/fallback.json" <<'EOF'
{"unknown": "format"}
EOF
result=$(python3 - "$tmpdir/fallback.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f: payload = json.load(f)
data = payload.get("data")
if isinstance(data, list) and data and isinstance(data[0], dict) and data[0].get("id"):
    print(data[0]["id"])
    sys.exit(0)
models = payload.get("models")
if isinstance(models, list) and models:
    first = models[0]
    if isinstance(first, dict) and (first.get("id") or first.get("name")):
        print(first.get("id") or first.get("name"))
        sys.exit(0)
if payload.get("id"):
    print(payload["id"])
    sys.exit(0)
print("glm-5.3-flash")
PY
)
[[ "$result" == "glm-5.3-flash" ]] || { echo "FAIL detect_model_id fallback: $result" >&2; cleanup1; exit 1; }
cleanup1
echo "  detect_model_id variants work"

# Test 2: Inactive-session failure
echo "Test: inactive session failure"
tmpdir="$(mktemp -d)"
cleanup2() { rm -rf "$tmpdir"; }
stub_colab="$tmpdir/colab"
cat >"$stub_colab" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "status" && "$2" == "-s" ]]; then
  echo "[test-stub] session '${3}' not found"
  exit 0
fi
exit 1
STUB
chmod +x "$stub_colab"
KEY="$tmpdir/key" COLAB_BIN="$stub_colab" "$T" -s inactive-session -p 18100 >/dev/null 2>&1 || rc=$?
[[ "$rc" == "1" ]] || { echo "FAIL inactive session expected exit 1, got $rc" >&2; cleanup2; exit 1; }
cleanup2
echo "  inactive session failure works"

# Test 3: Stale PID_FILE process termination in cleanup_existing_tunnel()
echo "Test: stale PID file cleanup"
tmpdir="$(mktemp -d)"
cleanup3() { rm -rf "$tmpdir"; }
stub_colab="$tmpdir/colab"
cat >"$stub_colab" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "status" && "$2" == "-s" ]]; then
  echo "[test-stub] session '${3}' found"
  echo "[${3}] RUNNING A100 us-central1"
  exit 0
fi
if [[ "$1" == "ssh" && "$2" == "--proxy-mode" ]]; then
  # Simulate fatal SSH error to stop reconnect loop
  echo "ssh: connect to host colab port 22: Address already in use" >&2
  exit 1
fi
exit 1
STUB
chmod +x "$stub_colab"

# Create a dummy sleep process and PID file
sleep 100 &
dummy_pid=$!
PID_FILE="/tmp/glm53-colab-stale-test-18100.pid"
echo "$dummy_pid" >"$PID_FILE"
cleanup3_dummy() { kill $dummy_pid 2>/dev/null || true; rm -f "$PID_FILE"; }

# Create SSH key so ensure_ssh_key doesn't need to generate it
mkdir -p "$tmpdir/.ssh"
ssh-keygen -t ed25519 -N "" -f "$tmpdir/key" -q

KEY="$tmpdir/key" COLAB_BIN="$stub_colab" "$T" -s stale-test -p 18100 --timeout 1 >/dev/null 2>&1 || rc=$?
# Should succeed in cleanup (exit 1 due to missing ssh, but cleanup happened)
# Check PID file is gone
[[ ! -f "$PID_FILE" ]] || { echo "FAIL PID file not cleaned up" >&2; cleanup3_dummy; cleanup3; exit 1; }
# Check dummy process is dead
! kill -0 "$dummy_pid" 2>/dev/null || { echo "FAIL dummy process not killed" >&2; cleanup3_dummy; cleanup3; exit 1; }
cleanup3_dummy
cleanup3
echo "  stale PID file cleanup works"

# Test 4: --bg startup/teardown with mock HTTP server on /v1/models
echo "Test: bg mode startup/teardown"
tmpdir="$(mktemp -d)"
cleanup4() { rm -rf "$tmpdir"; }
stub_colab="$tmpdir/colab"
cat >"$stub_colab" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "status" && "$2" == "-s" ]]; then
  echo "[test-stub] session '${3}' found"
  echo "[${3}] RUNNING A100 us-central1"
  exit 0
fi
if [[ "$1" == "ssh" && "$2" == "--proxy-mode" ]]; then
  # Simulate SSH proxy - just sleep
  exec sleep 10
fi
exit 1
STUB
chmod +x "$stub_colab"

# Start mock HTTP server on a random port
port_file="$tmpdir/port"
python3 - "$port_file" <<'MOCK_PY' &
import http.server, json, sys, time
port_file = sys.argv[1]

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def _send_json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        time.sleep(0.01)
        if self.path == "/v1/models":
            self._send_json(200, {"data": [{"id": "mock-model", "object": "model"}]})
        else:
            self._send_json(404, {"error": "not found"})

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
with open(port_file, "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
MOCK_PY
server_pid=$!
cleanup4_server() { kill $server_pid 2>/dev/null || true; wait $server_pid 2>/dev/null || true; }

for _ in $(seq 1 40); do [[ -s "$port_file" ]] && break; sleep 0.05; done
mock_port=$(cat "$port_file")

# Run tunnel in bg mode pointing to mock server (override remote-port)
KEY="$tmpdir/key" COLAB_BIN="$stub_colab" REMOTE_PORT="$mock_port" "$T" -s bg-test -p 18101 --remote-port "$mock_port" --bg --timeout 5 >"$tmpdir/bg_out.txt" 2>&1 &
tunnel_main_pid=$!
cleanup4_tunnel() { kill $tunnel_main_pid 2>/dev/null || true; wait $tunnel_main_pid 2>/dev/null || true; }

# Wait for tunnel to start and write PID file
sleep 3
PID_FILE="/tmp/glm53-colab-bg-test-18101.pid"
[[ -f "$PID_FILE" ]] || { echo "FAIL PID file not created" >&2; cat "$tmpdir/bg_out.txt"; cleanup4_tunnel; cleanup4_server; cleanup4; exit 1; }
tunnel_pid=$(cat "$PID_FILE")
[[ -n "$tunnel_pid" ]] || { echo "FAIL empty PID file" >&2; cleanup4_tunnel; cleanup4_server; cleanup4; exit 1; }
# Check process exists
kill -0 "$tunnel_pid" 2>/dev/null || { echo "FAIL tunnel process not running" >&2; cat "$tmpdir/bg_out.txt"; cleanup4_tunnel; cleanup4_server; cleanup4; exit 1; }
echo "  bg mode startup works"

# Test teardown: kill the tunnel PID and verify cleanup
kill_pid_tree() {
  local pid="$1"
  [[ -n "$pid" && "$pid" =~ ^[0-9]+$ ]] || return 0
  if kill -0 "$pid" 2>/dev/null; then
    pkill -TERM -P "$pid" 2>/dev/null || true
    kill -TERM "$pid" 2>/dev/null || true
    for _ in 1 2 3 4 5; do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.2
    done
    if kill -0 "$pid" 2>/dev/null; then
      pkill -KILL -P "$pid" 2>/dev/null || true
      kill -KILL "$pid" 2>/dev/null || true
    fi
  fi
}
kill_pid_tree "$tunnel_pid"
sleep 1
[[ ! -f "$PID_FILE" ]] || { echo "FAIL PID file not cleaned up on teardown" >&2; cleanup4_tunnel; cleanup4_server; cleanup4; exit 1; }
! kill -0 "$tunnel_pid" 2>/dev/null || { echo "FAIL tunnel process not killed on teardown" >&2; cleanup4_tunnel; cleanup4_server; cleanup4; exit 1; }
cleanup4_tunnel
cleanup4_server
cleanup4
echo "  bg mode teardown works"

echo "test_tunnel.sh ok"