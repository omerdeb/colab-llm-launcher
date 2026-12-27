#!/usr/bin/env bash
set -euo pipefail

HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-18100}"
TIMEOUT="${TIMEOUT:-240}"
MODEL_OVERRIDE=""
MODEL_SET=0
STREAM=0
JSON_OUTPUT=0

usage() {
  cat <<'EOF'
Usage: test_api.sh [--port PORT] [--host HOST] [--timeout SECONDS] [--model ID] [--stream] [--json]
Environment overrides: PORT (default 18100), HOST (default 127.0.0.1), TIMEOUT (default 240)

Options:
  --port PORT         Local port to connect to (default: 18100)
  --host HOST         Host to connect to (default: 127.0.0.1)
  --timeout SECONDS   Request timeout in seconds (default: 240)
  --model ID          Override auto-detected model ID (must be non-empty)
  --stream            Test SSE streaming on /v1/chat/completions
  --json              Output machine-readable JSON summary
  -h, --help          Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --port)
      PORT="${2:?missing value for --port}"
      shift 2
      ;;
    --host)
      HOST="${2:?missing value for --host}"
      shift 2
      ;;
    --timeout)
      TIMEOUT="${2:?missing value for --timeout}"
      shift 2
      ;;
    --model)
      [[ $# -lt 2 ]] && { echo "ERROR: missing value for --model" >&2; exit 2; }
      MODEL_OVERRIDE="$2"
      MODEL_SET=1
      shift 2
      ;;
    --stream)
      STREAM=1
      shift
      ;;
    --json)
      JSON_OUTPUT=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    [0-9]*)
      PORT="$1"
      shift
      ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1 || PORT > 65535 )); then
  echo "ERROR: invalid --port: $PORT" >&2
  exit 2
fi
if ! [[ "$TIMEOUT" =~ ^[0-9]+([.][0-9]+)?$ ]] || ! awk "BEGIN { exit ($TIMEOUT > 0) ? 0 : 1 }"; then
  echo "ERROR: invalid --timeout: $TIMEOUT" >&2
  exit 2
fi
if [[ "$MODEL_SET" -eq 1 ]] && [[ -z "${MODEL_OVERRIDE// }" ]]; then
  echo "ERROR: --model requires non-empty ID" >&2
  exit 2
fi

# Validate --model override against a mock server is not possible here; validation happens in Python
BASE_URL="http://${HOST}:${PORT}"
if [[ "$JSON_OUTPUT" -eq 0 ]]; then
  echo "=== GLM-5.3 API Smoke Test (${BASE_URL}) ==="
fi

python3 - "$BASE_URL" "$TIMEOUT" "$MODEL_OVERRIDE" "$STREAM" "$JSON_OUTPUT" <<'PY'
import json
import sys
import time
import urllib.error
import urllib.request

base_url = sys.argv[1].rstrip("/")
timeout_s = float(sys.argv[2])
model_override = sys.argv[3] if sys.argv[3] != "" else None
stream = sys.argv[4] == "1"
json_output = sys.argv[5] == "1"

results = []

def http_json(method: str, path: str, payload=None, extra_headers=None, stream_mode=False):
    url = f"{base_url}{path}"
    headers = {"Accept": "text/event-stream"} if stream_mode else {"Accept": "application/json"}
    data = None
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    if extra_headers:
        headers.update(extra_headers)
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    t0 = time.monotonic()
    try:
        with urllib.request.urlopen(req, timeout=timeout_s) as resp:
            if stream_mode and resp.headers.get("Content-Type", "").startswith("text/event-stream"):
                chunks = []
                for line in resp:
                    decoded = line.decode("utf-8", errors="replace")
                    if decoded.startswith("data: "):
                        data_str = decoded[6:].strip()
                        if data_str == "[DONE]":
                            break
                        try:
                            chunks.append(json.loads(data_str))
                        except json.JSONDecodeError:
                            pass
                elapsed = time.monotonic() - t0
                return resp.status, chunks, elapsed
            else:
                raw = resp.read().decode("utf-8", errors="replace")
                elapsed = time.monotonic() - t0
                return resp.status, json.loads(raw), elapsed
    except urllib.error.HTTPError as exc:
        elapsed = time.monotonic() - t0
        body = exc.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"{method} {path} returned HTTP {exc.code} in {elapsed:.2f}s: {body}") from exc
    except urllib.error.URLError as exc:
        raise RuntimeError(f"{method} {path} connection failed: {exc.reason}") from exc
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"{method} {path} returned invalid JSON: {exc}") from exc


# 1. GET /v1/models
if not json_output:
    print(f"[1/3] GET {base_url}/v1/models")
status, models_body, models_elapsed = http_json("GET", "/v1/models")
if status != 200:
    raise RuntimeError(f"Expected HTTP 200 from /v1/models, got {status}")

models_data = models_body.get("data")
if not isinstance(models_data, list) or not models_data:
    raise RuntimeError(f"/v1/models missing non-empty 'data' list: {models_body}")

first_model = models_data[0]
model_id = first_model.get("id")
if not isinstance(model_id, str) or not model_id.strip():
    raise RuntimeError(f"/v1/models first item missing 'id': {first_model}")

# Select the model dict that matches model_override (or first_model if no override)
selected_model = first_model
if model_override:
    for m in models_data:
        if isinstance(m, dict) and m.get("id") == model_override:
            selected_model = m
            break
    else:
        raise RuntimeError(f"--model '{model_override}' not found in /v1/models")
    model_id = model_override

model_status = (selected_model.get("status") or {}).get("value")
if model_status == "unloaded":
    raise RuntimeError(f"Served model '{model_id}' reports status=unloaded")

ctx_len = selected_model.get("context_length") or (selected_model.get("meta") or {}).get("n_ctx")
if not json_output:
    print(f"  PASS: HTTP {status} ({models_elapsed:.2f}s), model_id={model_id!r}, context_length={ctx_len}")
results.append({"endpoint": "/v1/models", "status": status, "elapsed": models_elapsed, "model": model_id})

# 2. POST /v1/chat/completions
if not json_output:
    print(f"[2/3] POST {base_url}/v1/chat/completions" + (" [streaming]" if stream else ""))
openai_payload = {
    "model": model_id,
    "messages": [
        {
            "role": "user",
            "content": "Reply in one concise sentence confirming the OpenAI chat endpoint is working.",
        }
    ],
    "max_tokens": 4096,
    "temperature": 0.2,
}
if stream:
    openai_payload["stream"] = True
stream_headers = {"Accept": "text/event-stream"} if stream else None
status, oa_body, oa_elapsed = http_json("POST", "/v1/chat/completions", payload=openai_payload, stream_mode=stream, extra_headers=stream_headers)
if status != 200:
    raise RuntimeError(f"Expected HTTP 200 from /v1/chat/completions, got {status}")

if stream:
    chunks = oa_body
    if not chunks:
        raise RuntimeError("/v1/chat/completions streaming returned no chunks")
    full_content = ""
    finish_reason = None
    completion_tokens = 0
    for chunk in chunks:
        choices = chunk.get("choices", [])
        if choices:
            delta = choices[0].get("delta", {})
            if delta.get("content"):
                full_content += delta["content"]
            # finish_reason is on choices[0] in OpenAI SSE, not delta
            if choices[0].get("finish_reason"):
                finish_reason = choices[0]["finish_reason"]
    if not full_content.strip():
        raise RuntimeError(f"/v1/chat/completions streaming returned empty content: {chunks}")
    content = full_content.strip()
    completion_tokens = len(content.split())  # rough estimate
    prompt_tokens = 0
    tok_per_s = completion_tokens / oa_elapsed if oa_elapsed > 0 else 0
    preview = " ".join(content.split())
    if len(preview) > 160:
        preview = preview[:157] + "..."
    if not json_output:
        print(
            f"  PASS: HTTP {status}, elapsed={oa_elapsed:.2f}s, "
            f"completion_tokens~={completion_tokens}, tok/s={tok_per_s:.2f}"
        )
        print(f"  Reply: {preview}")
    results.append({"endpoint": "/v1/chat/completions", "status": status, "elapsed": oa_elapsed, "stream": True, "completion_tokens": completion_tokens})
else:
    choices = oa_body.get("choices")
    if not isinstance(choices, list) or not choices:
        raise RuntimeError(f"/v1/chat/completions missing choices: {oa_body}")

    msg = choices[0].get("message") or {}
    if msg.get("role") != "assistant":
        raise RuntimeError(f"/v1/chat/completions unexpected role: {msg}")

    content = (msg.get("content") or "").strip()
    reasoning = (msg.get("reasoning_content") or "").strip()
    if not content:
        raise RuntimeError(
            f"/v1/chat/completions returned empty assistant content "
            f"(finish_reason={choices[0].get('finish_reason')!r}, reasoning_len={len(reasoning)}): {oa_body}"
        )

    usage = oa_body.get("usage") or {}
    completion_tokens = usage.get("completion_tokens")
    prompt_tokens = usage.get("prompt_tokens")
    if not isinstance(completion_tokens, int) or completion_tokens <= 0:
        raise RuntimeError(f"/v1/chat/completions missing positive integer usage.completion_tokens: {usage}")
    if oa_elapsed <= 0:
        raise RuntimeError(f"Invalid elapsed time: {oa_elapsed}")

    tok_per_s = completion_tokens / oa_elapsed
    preview = " ".join(content.split())
    if len(preview) > 160:
        preview = preview[:157] + "..."
    if not json_output:
        print(
            f"  PASS: HTTP {status}, elapsed={oa_elapsed:.2f}s, "
            f"prompt_tokens={prompt_tokens}, completion_tokens={completion_tokens}, "
            f"tok/s={tok_per_s:.2f}"
        )
        print(f"  Reply: {preview}")
    results.append({"endpoint": "/v1/chat/completions", "status": status, "elapsed": oa_elapsed, "stream": False, "prompt_tokens": prompt_tokens, "completion_tokens": completion_tokens})

# 3. POST /v1/messages
if not json_output:
    print(f"[3/3] POST {base_url}/v1/messages")
anthropic_payload = {
    "model": model_id,
    "max_tokens": 512,
    "messages": [
        {
            "role": "user",
            "content": "Reply in one concise sentence confirming the Anthropic Messages API is working.",
        }
    ],
}
anthropic_headers = {
    "anthropic-version": "2023-06-01",
    "x-api-key": "smoke-test",
}
status, ant_body, ant_elapsed = http_json(
    "POST",
    "/v1/messages",
    payload=anthropic_payload,
    extra_headers=anthropic_headers,
)
if status != 200:
    raise RuntimeError(f"Expected HTTP 200 from /v1/messages, got {status}")

if ant_body.get("type") != "message" or ant_body.get("role") != "assistant":
    raise RuntimeError(f"/v1/messages unexpected envelope: {ant_body}")

blocks = ant_body.get("content")
if not isinstance(blocks, list) or not blocks:
    raise RuntimeError(f"/v1/messages missing non-empty content blocks: {ant_body}")

text_parts = [
    b.get("text", "").strip()
    for b in blocks
    if isinstance(b, dict) and b.get("type") == "text" and isinstance(b.get("text"), str)
]
ant_text = " ".join(p for p in text_parts if p)
if not ant_text:
    raise RuntimeError(f"/v1/messages returned no non-empty text block: {blocks}")

ant_usage = ant_body.get("usage") or {}
output_tokens = ant_usage.get("output_tokens")
ant_tps = (
    f", tok/s={(output_tokens / ant_elapsed):.2f}"
    if isinstance(output_tokens, int) and output_tokens > 0 and ant_elapsed > 0
    else ""
)
ant_preview = " ".join(ant_text.split())
if len(ant_preview) > 160:
    ant_preview = ant_preview[:157] + "..."
if not json_output:
    print(
        f"  PASS: HTTP {status}, elapsed={ant_elapsed:.2f}s, "
        f"output_tokens={output_tokens}{ant_tps}"
    )
    print(f"  Reply: {ant_preview}")
results.append({"endpoint": "/v1/messages", "status": status, "elapsed": ant_elapsed, "output_tokens": output_tokens})

if not json_output:
    print("ALL CHECKS PASSED")

if json_output:
    import sys
    json.dump({"base_url": base_url, "results": results}, sys.stdout, separators=(',', ':'))
    sys.stdout.write('\n')
PY
