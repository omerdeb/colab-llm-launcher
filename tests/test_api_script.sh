#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
A="${ROOT_DIR}/test_api.sh"

"$A" --help | grep -q "Usage:"
"$A" --help | grep -q -- "--model"
"$A" --help | grep -q -- "--stream"
"$A" --help | grep -q -- "--json"
rc=0
"$A" --bogus >/dev/null 2>&1 || rc=$?
[[ "$rc" == "2" ]] || { echo "FAIL unknown arg exit $rc" >&2; exit 1; }
# shellcheck disable=SC2086
bad_cases=(
  "--port 0"
  "--port abc"
  "--timeout 0"
  "--timeout -1"
)
for bad in "${bad_cases[@]}"; do
  # shellcheck disable=SC2086
  rc=0; "$A" $bad >/dev/null 2>&1 || rc=$?
  [[ "$rc" == "2" ]] || { echo "FAIL '$bad' exit $rc" >&2; exit 1; }
done
# Test --model with empty string
rc=0; "$A" --model "" >/dev/null 2>&1 || rc=$?
[[ "$rc" == "2" ]] || { echo "FAIL --model '' exit $rc" >&2; exit 1; }
# Test --model with whitespace only
rc=0; "$A" --model "   " >/dev/null 2>&1 || rc=$?
[[ "$rc" == "2" ]] || { echo "FAIL --model '   ' exit $rc" >&2; exit 1; }

port_file="$(mktemp)"
server_pid=""
cleanup() {
  rm -f -- "$port_file"
  if [[ -n "$server_pid" ]]; then
    kill "$server_pid" 2>/dev/null || true
  fi
}
trap cleanup EXIT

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
            self._send_json(200, {"data": [
                {"id": "mock-glm", "context_length": 32768, "status": {"value": "loaded"}},
                {"id": "mock-other", "context_length": 8192, "status": {"value": "loaded"}}
            ]})
        else:
            self._send_json(404, {"error": "not found"})
    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        _ = self.rfile.read(n)
        time.sleep(0.01)
        if self.path == "/v1/chat/completions":
            accept = self.headers.get("Accept", "")
            if "text/event-stream" in accept:
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.end_headers()
                chunks = [
                    {"choices": [{"delta": {"content": "Streaming "}}]},
                    {"choices": [{"delta": {"content": "response "}}]},
                    {"choices": [{"delta": {"content": "ok"}, "finish_reason": "stop"}]},
                ]
                for c in chunks:
                    self.wfile.write(f"data: {json.dumps(c)}\n\n".encode())
                    self.wfile.flush()
                    time.sleep(0.01)
                self.wfile.write(b"data: [DONE]\n\n")
            else:
                self._send_json(200, {
                    "choices": [{"message": {"role": "assistant", "content": "OpenAI mock ok"}, "finish_reason": "stop"}],
                    "usage": {"prompt_tokens": 12, "completion_tokens": 6},
                })
        elif self.path == "/v1/messages":
            self._send_json(200, {
                "type": "message", "role": "assistant",
                "content": [{"type": "text", "text": "Anthropic mock ok"}],
                "usage": {"output_tokens": 5},
            })
        else:
            self._send_json(404, {"error": "not found"})

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
with open(port_file, "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
MOCK_PY
server_pid=$!

for _ in $(seq 1 40); do
  [[ -s "$port_file" ]] && break
  sleep 0.05
done
mock_port="$(cat "$port_file")"
"$A" --host 127.0.0.1 --port "$mock_port" --timeout 10 | grep -q "ALL CHECKS PASSED"

# Test --model override with valid model
"$A" --host 127.0.0.1 --port "$mock_port" --timeout 10 --model mock-other | grep -q "ALL CHECKS PASSED"

# Test --model override with invalid model (should fail)
rc=0
"$A" --host 127.0.0.1 --port "$mock_port" --timeout 10 --model nonexistent >/dev/null 2>&1 || rc=$?
[[ "$rc" != "0" ]] || { echo "FAIL --model nonexistent should fail" >&2; exit 1; }

# Test --stream flag
"$A" --host 127.0.0.1 --port "$mock_port" --timeout 10 --stream | grep -q "ALL CHECKS PASSED"

# Test --json flag
output=$("$A" --host 127.0.0.1 --port "$mock_port" --timeout 10 --json)
echo "$output" | python3 -c "import sys, json; d=json.load(sys.stdin); assert d['base_url'].startswith('http://'); assert len(d['results']) == 3; print('JSON output valid')"

# Test --json with --stream
output=$("$A" --host 127.0.0.1 --port "$mock_port" --timeout 10 --stream --json)
echo "$output" | python3 -c "import sys, json; d=json.load(sys.stdin); assert d['base_url'].startswith('http://'); assert len(d['results']) == 3; r=[x for x in d['results'] if x['endpoint']=='/v1/chat/completions'][0]; assert r['stream'] == True; print('JSON with stream valid')"

echo "test_api_script.sh ok"
