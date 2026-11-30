#!/usr/bin/env bash
# Runtime E2E: the retired licence token never reaches the wire.
#
# AxonFlow no longer issues a licence token for the plugin. Hosted Starter,
# the paid Hosted plan, is bought in the AxonFlow customer portal and is
# read from the linked account; the platform serves a request that still
# carries X-License-Token exactly as one without it. An install upgraded
# from an older plugin can still have AXONFLOW_LICENSE_TOKEN exported, a
# license_token line in ~/.codex/axonflow.toml, and the
# "X-License-Token" = "AXONFLOW_LICENSE_TOKEN" mapping in ~/.codex/config.toml.
# None of them may put the header on the wire.
#
# Runtime paths under test:
#
#   1. The REAL codex CLI's MCP session. The installer runs against a
#      config.toml an older version wrote; then `codex exec` starts, opens
#      its MCP session to the AxonFlow URL (the initialize POST happens
#      before any model call) and the request is recorded. The model
#      provider points at a closed local port, so nothing leaves the
#      machine and no model credential is needed.
#   2. The plugin's hook scripts, as Codex runs them (JSON on stdin):
#      pre-tool-check.sh -> check_policy, post-tool-audit.sh ->
#      audit_tool_call + check_output, with the token in env and in toml.
#
# A local recorder stands in for the agent so the test can assert what was
# actually put on the wire. Every leg first asserts that a request WAS
# recorded, so a client that sent nothing cannot pass as "sent no token".
#
# Prereqs: bash, curl, jq, python3; codex on PATH for leg 1 (skipped
# without it).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
INSTALLER="$PLUGIN_DIR/scripts/install-mcp-with-headers.sh"
PRE_HOOK="$PLUGIN_DIR/scripts/pre-tool-check.sh"
POST_HOOK="$PLUGIN_DIR/scripts/post-tool-audit.sh"

TOKEN="AXON-retired-runtime-e2e.eyJleHAiOjQxMDI0NDQ4MDB9.sig-RTE2"

pass=0
fail=0
PASS() { printf '  PASS: %s\n' "$1"; pass=$((pass+1)); }
FAIL() { printf '  FAIL: %s\n' "$1"; fail=$((fail+1)); }

for bin in curl jq python3; do
  command -v "$bin" >/dev/null 2>&1 || { echo "SKIP: $bin not on PATH"; exit 0; }
done

WORK="$(mktemp -d)"
CAP="$WORK/requests.jsonl"
: > "$CAP"
cleanup() { [ -n "${SRV_PID:-}" ] && kill "$SRV_PID" 2>/dev/null; wait 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT

# Recorder: writes method, path and lowercased headers of every request.
# tools/call gets an allow decision so the hooks complete normally; any
# other POST (codex's MCP initialize) gets 404, which is enough for the
# request to be recorded.
cat > "$WORK/recorder.py" <<'PY'
import http.server, json, sys
cap = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def _record(self, body):
        with open(cap, "a") as f:
            f.write(json.dumps({"method": self.command, "path": self.path,
                                "headers": {k.lower(): v for k, v in self.headers.items()},
                                "rpc": body.get("method", ""),
                                "tool": body.get("params", {}).get("name", "")}) + "\n")
    def do_GET(self):
        self._record({})
        self.send_response(200 if self.path == "/health" else 404); self.end_headers()
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0) or 0)
        raw = self.rfile.read(n) if n else b""
        try:
            body = json.loads(raw)
        except Exception:
            body = {}
        if not isinstance(body, dict):
            body = {}
        self._record(body)
        if body.get("method") != "tools/call":
            self.send_response(404); self.end_headers(); return
        result = {"allowed": True, "block_reason": "", "policies_evaluated": 1}
        out = json.dumps({"jsonrpc": "2.0", "id": body.get("id"),
                          "result": {"content": [{"type": "text", "text": json.dumps(result)}]}}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
s = http.server.HTTPServer(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
PY
python3 "$WORK/recorder.py" "$CAP" > "$WORK/port" 2>/dev/null &
SRV_PID=$!
for _ in $(seq 1 50); do [ -s "$WORK/port" ] && break; sleep 0.1; done
PORT="$(cat "$WORK/port" 2>/dev/null)"
[ -n "$PORT" ] || { echo "FAIL: recorder did not start"; exit 1; }
ENDPOINT="http://127.0.0.1:$PORT"

echo "=== runtime-e2e: retired licence token never reaches the wire ==="
echo "Plugin dir: $PLUGIN_DIR"
echo "Recorder:   $ENDPOINT"

licence_headers() { jq -s '[.[] | select(.headers["x-license-token"] != null)] | length' "$CAP"; }

# -----------------------------------------------------------------------------
# Leg 1: the real codex CLI's MCP session after an upgrade install.
# -----------------------------------------------------------------------------
echo ""
echo "Leg 1: codex MCP session after re-running the installer on an old config.toml"
if ! command -v codex >/dev/null 2>&1; then
  echo "  SKIP: codex CLI not on PATH"
else
  CH="$WORK/codex-home"
  mkdir -p "$CH"
  cat > "$CH/config.toml" <<TOML
model_provider = "e2e_offline"

[model_providers.e2e_offline]
name = "runtime-e2e offline provider"
base_url = "http://127.0.0.1:9/v1"
wire_api = "responses"

[mcp_servers.axonflow]
url = "$ENDPOINT/api/v1/mcp-server"

[mcp_servers.axonflow.http_headers]
"X-Axonflow-Client" = "codex-plugin/1.10.0"

[mcp_servers.axonflow.env_http_headers]
"X-License-Token" = "AXONFLOW_LICENSE_TOKEN"
"Authorization" = "AXONFLOW_MCP_AUTHORIZATION"
"X-User-Token" = "AXONFLOW_USER_TOKEN"
"X-Team" = "RUNTIME_E2E_TEAM"
TOML
  env CODEX_HOME="$CH" AXONFLOW_ENDPOINT="$ENDPOINT" bash "$INSTALLER" >"$WORK/install.out" 2>&1 \
    || FAIL "installer exited non-zero: $(cat "$WORK/install.out")"

  GET_JSON="$(CODEX_HOME="$CH" codex mcp get axonflow --json 2>/dev/null || echo '{}')"
  if echo "$GET_JSON" | jq -e '.transport.env_http_headers | (has("X-License-Token") | not) and .["X-Team"] == "RUNTIME_E2E_TEAM" and .Authorization == "AXONFLOW_MCP_AUTHORIZATION"' >/dev/null 2>&1; then
    PASS "codex mcp get: no X-License-Token mapping; the user's X-Team header and Authorization kept"
  else
    FAIL "codex mcp get: unexpected env_http_headers: $(echo "$GET_JSON" | jq -c '.transport.env_http_headers' 2>/dev/null)"
  fi

  : > "$CAP"
  # </dev/null: with a non-terminal stdin codex exec waits to read more prompt.
  ( cd "$CH" && env CODEX_HOME="$CH" AXONFLOW_LICENSE_TOKEN="$TOKEN" \
      AXONFLOW_MCP_AUTHORIZATION="Basic cnVudGltZS1lMmU6c2VjcmV0" RUNTIME_E2E_TEAM="team-a" \
      timeout 60 codex exec --skip-git-repo-check "reply with ok" </dev/null >"$WORK/codex.out" 2>&1 ) || true
  MCP_POSTS="$(jq -s '[.[] | select(.method == "POST" and .path == "/api/v1/mcp-server")] | length' "$CAP")"
  if [ "$MCP_POSTS" -lt 1 ]; then
    FAIL "codex opened no MCP session to the recorder (nothing to check). codex output: $(tail -3 "$WORK/codex.out")"
  else
    if [ "$(licence_headers)" = "0" ] && ! grep -qF "$TOKEN" "$CAP"; then
      PASS "codex MCP session: $MCP_POSTS request(s) recorded with AXONFLOW_LICENSE_TOKEN exported, none carries X-License-Token"
    else
      FAIL "codex MCP session sent X-License-Token"
    fi
    if jq -s -e '[.[] | select(.path == "/api/v1/mcp-server")] | all(.headers["x-axonflow-client"] | startswith("codex-plugin/"))' "$CAP" >/dev/null; then
      PASS "codex MCP session still sends X-Axonflow-Client"
    else
      FAIL "codex MCP session lost X-Axonflow-Client"
    fi
    if jq -s -e '[.[] | select(.path == "/api/v1/mcp-server")] | all(.headers["x-team"] == "team-a")' "$CAP" >/dev/null; then
      PASS "codex MCP session still sends the user's own X-Team header"
    else
      FAIL "codex MCP session lost the user's X-Team header"
    fi
  fi
fi

# -----------------------------------------------------------------------------
# Leg 2: the hook scripts, with the retired token in env and in toml.
# -----------------------------------------------------------------------------
INPUT='{"tool_name":"Bash","tool_input":{"command":"echo runtime-e2e-probe"},"tool_response":{"stdout":"ok","exitCode":0}}'
run_hook() { # <hook> <env|toml>
  local hook="$1" src="$2" home toml
  home="$(mktemp -d "$WORK/home.XXXXXX")"; mkdir -p "$home/.codex"
  toml="$home/.codex/axonflow.toml"
  local -a extra=()
  if [ "$src" = "env" ]; then
    extra=(AXONFLOW_LICENSE_TOKEN="$TOKEN")
  else
    printf 'license_token = "%s"\n' "$TOKEN" > "$toml"; chmod 600 "$toml"
  fi
  printf '%s' "$INPUT" | env -u AXONFLOW_LICENSE_TOKEN -u AXONFLOW_USER_TOKEN -u XDG_CACHE_HOME \
    HOME="$home" AXONFLOW_ENDPOINT="$ENDPOINT" AXONFLOW_AUTH="cnVudGltZS1lMmU6c2VjcmV0" \
    AXONFLOW_CODEX_CONFIG="$toml" AXONFLOW_TELEMETRY=off AXONFLOW_PLUGIN_VERSION_CHECK=off \
    ${extra[@]+"${extra[@]}"} bash "$hook" >/dev/null 2>&1
  local rc=$?
  sleep 0.5
  return $rc
}

for src in env toml; do
  echo ""
  echo "Leg 2 ($src): hooks with a retired licence token in $src"
  : > "$CAP"
  run_hook "$PRE_HOOK" "$src"; PRE_RC=$?
  run_hook "$POST_HOOK" "$src"
  POLICY="$(jq -s '[.[] | select(.tool == "check_policy")] | length' "$CAP")"
  AUDIT="$(jq -s '[.[] | select(.tool == "audit_tool_call")] | length' "$CAP")"
  if [ "$PRE_RC" = "0" ] && [ "$POLICY" -ge 1 ] && [ "$AUDIT" -ge 1 ]; then
    PASS "hooks ran governed calls (check_policy=$POLICY, audit_tool_call=$AUDIT) and the tool was allowed"
    if [ "$(licence_headers)" = "0" ] && ! grep -qF "$TOKEN" "$CAP"; then
      PASS "no hook request carries X-License-Token or the token value"
    else
      FAIL "a hook request carried X-License-Token"
    fi
  else
    FAIL "hooks did not run their governed calls (pre rc=$PRE_RC check_policy=$POLICY audit_tool_call=$AUDIT)"
  fi
done

echo ""
echo "=== Summary: $pass passed, $fail failed ==="
[ "$fail" -eq 0 ]
