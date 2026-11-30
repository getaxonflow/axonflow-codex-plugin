#!/usr/bin/env bash
# The retired licence token never reaches the wire.
#
# AxonFlow no longer sells a licence token for the plugin: Hosted Starter,
# bought in the AxonFlow customer portal, is the paid Hosted plan, and the
# platform serves a request that still carries X-License-Token exactly as
# one without it. So the plugin must not send the header on ANY surface,
# even when an old install still has AXONFLOW_LICENSE_TOKEN exported or a
# license_token line in ~/.codex/axonflow.toml:
#
#   1. pre-tool-check.sh  -> check_policy and the blocked-attempt audit POST
#   2. post-tool-audit.sh -> audit_tool_call and check_output
#   3. scripts/mcp-auth-headers.sh (the MCP header reference helper)
#   4. .mcp.json env_http_headers
#   5. ~/.codex/config.toml as written by install-mcp-with-headers.sh
#
# Each leg first asserts that requests WERE captured, so a hook that sent
# nothing cannot pass as "sent no licence token".
#
# Stdlib-only (bash + python3 + jq).

set -uo pipefail
unset AXONFLOW_CONFIG_DIR

PLUGIN_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PRE_HOOK="$PLUGIN_DIR/scripts/pre-tool-check.sh"
POST_HOOK="$PLUGIN_DIR/scripts/post-tool-audit.sh"
HEADERS_HELPER="$PLUGIN_DIR/scripts/mcp-auth-headers.sh"
INSTALLER="$PLUGIN_DIR/scripts/install-mcp-with-headers.sh"

PASS=0
FAIL=0
fail() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
pass() { echo "  PASS: $1"; PASS=$((PASS+1)); }

for bin in python3 jq curl; do
  command -v "$bin" >/dev/null 2>&1 || { echo "SKIP: $bin not on PATH"; exit 0; }
done

WORK="$(mktemp -d)"
CAP="$WORK/requests.jsonl"
: > "$CAP"
cleanup() { [ -n "${SRV_PID:-}" ] && kill "$SRV_PID" 2>/dev/null; wait 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT

# Header-recording agent. MOCK_BLOCK=1 answers check_policy with a block so
# the pre-tool hook also fires its blocked-attempt audit POST.
cat > "$WORK/server.py" <<'PY'
import http.server, json, os, sys
CAP = os.environ["CAP_FILE"]
BLOCK = os.environ.get("MOCK_BLOCK", "") == "1"
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        self.send_response(200 if self.path == "/health" else 404); self.end_headers()
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(n) if n else b""
        try:
            method = json.loads(raw).get("params", {}).get("name", "")
        except Exception:
            method = ""
        with open(CAP, "a") as f:
            f.write(json.dumps({"tool": method,
                                "headers": {k.lower(): v for k, v in self.headers.items()}}) + "\n")
        result = {"allowed": not BLOCK, "block_reason": "wire-test block" if BLOCK else "",
                  "policies_evaluated": 1}
        out = json.dumps({"jsonrpc": "2.0", "id": "x",
                          "result": {"content": [{"type": "text", "text": json.dumps(result)}]}}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
server = http.server.HTTPServer(("127.0.0.1", 0), H)
sys.stdout.write(str(server.server_address[1]) + "\n"); sys.stdout.flush()
server.serve_forever()
PY

start_server() { # <block-flag>
  if [ -n "${SRV_PID:-}" ]; then kill "$SRV_PID" 2>/dev/null; wait 2>/dev/null; fi
  : > "$WORK/port"
  CAP_FILE="$CAP" MOCK_BLOCK="$1" python3 "$WORK/server.py" > "$WORK/port" 2>/dev/null &
  SRV_PID=$!
  for _ in $(seq 1 50); do [ -s "$WORK/port" ] && break; sleep 0.1; done
  PORT="$(cat "$WORK/port" 2>/dev/null)"
  [ -n "$PORT" ] || { echo "FAIL: header-recording server did not start"; exit 1; }
  ENDPOINT="http://127.0.0.1:$PORT"
}

TOKEN_ENV="AXON-retired-env-token.eyJleHAiOjQxMDI0NDQ4MDB9.sig-ENVV"
TOKEN_TOML="AXON-retired-toml-token.eyJleHAiOjQxMDI0NDQ4MDB9.sig-TOML"
AUTH_B64="$(printf '%s' 'client-id:client-secret' | base64 | tr -d '\n')"

# run_hook <hook> <source> — source is "env" (AXONFLOW_LICENSE_TOKEN exported)
# or "toml" (license_token line in the plugin's axonflow.toml). Fresh HOME per
# run so no stamp, throttle or credential from the host leaks in.
RUN_N=0
run_hook() {
  local hook="$1" source="$2"
  RUN_N=$((RUN_N+1))
  local run_home="$WORK/home-$RUN_N" toml="$WORK/home-$RUN_N/.codex/axonflow.toml"
  mkdir -p "$run_home/.codex"
  local -a extra_env=()
  case "$source" in
    env)  extra_env=(AXONFLOW_LICENSE_TOKEN="$TOKEN_ENV") ;;
    toml) printf 'license_token = "%s"\n' "$TOKEN_TOML" > "$toml"; chmod 600 "$toml" ;;
  esac
  local input='{"tool_name":"Bash","tool_input":{"command":"echo wire-probe"},"tool_response":{"stdout":"ok","exitCode":0}}'
  ( cd "$WORK" && echo "$input" | env -u AXONFLOW_LICENSE_TOKEN -u AXONFLOW_USER_TOKEN -u XDG_CACHE_HOME \
      HOME="$run_home" AXONFLOW_ENDPOINT="$ENDPOINT" AXONFLOW_AUTH="$AUTH_B64" \
      AXONFLOW_CODEX_CONFIG="$toml" AXONFLOW_TELEMETRY=off AXONFLOW_PLUGIN_VERSION_CHECK=off \
      ${extra_env[@]+"${extra_env[@]}"} "$hook" >"$WORK/stdout.log" 2>"$WORK/stderr.log" )
  sleep 0.5  # let a backgrounded audit POST land in the capture log
}

total() { wc -l < "$CAP" | tr -d ' '; }
with_licence() { jq -s '[.[] | select(.headers["x-license-token"] != null)] | length' "$CAP"; }
tool_count() { jq -s --arg t "$1" '[.[] | select(.tool == $t)] | length' "$CAP"; }

assert_clean() { # <label> <tool that must have been captured>...
  local label="$1"; shift
  local t n
  for t in "$@"; do
    n="$(tool_count "$t")"
    if [ "$n" -lt 1 ]; then
      fail "$label: no $t request was captured, so the header check proves nothing"
      return
    fi
  done
  n="$(with_licence)"
  if [ "$n" = "0" ]; then
    pass "$label: $(total) request(s) captured ($*), none carries X-License-Token"
  else
    fail "$label: $n of $(total) request(s) carried X-License-Token"
  fi
  if grep -qF -e "$TOKEN_ENV" -e "$TOKEN_TOML" "$CAP"; then
    fail "$label: the token value appears in a captured request"
  fi
}

echo "== the retired licence token never reaches the wire =="

for src in env toml; do
  start_server 0
  : > "$CAP"; run_hook "$PRE_HOOK" "$src"
  assert_clean "pre-tool-check.sh, allowed call, token from $src" check_policy

  : > "$CAP"; run_hook "$POST_HOOK" "$src"
  assert_clean "post-tool-audit.sh, token from $src" audit_tool_call check_output

  start_server 1
  : > "$CAP"; run_hook "$PRE_HOOK" "$src"
  assert_clean "pre-tool-check.sh, blocked call, token from $src" check_policy audit_tool_call
done

# 3. The MCP header reference helper, with and without a Basic credential.
for auth in "$AUTH_B64" ""; do
  if [ -n "$auth" ]; then leg="auth set"; else leg="auth unset"; fi
  home="$WORK/helper-home-${#auth}"; mkdir -p "$home/.codex"
  printf 'license_token = "%s"\n' "$TOKEN_TOML" > "$home/.codex/axonflow.toml"
  OUT="$(env -u AXONFLOW_USER_TOKEN HOME="$home" AXONFLOW_ENDPOINT="http://127.0.0.1:9" \
      AXONFLOW_AUTH="$auth" AXONFLOW_LICENSE_TOKEN="$TOKEN_ENV" \
      AXONFLOW_CODEX_CONFIG="$home/.codex/axonflow.toml" AXONFLOW_TELEMETRY=off \
      bash "$HEADERS_HELPER" 2>/dev/null)"
  if ! printf '%s' "$OUT" | jq -e 'type == "object" and has("X-Axonflow-Client")' >/dev/null 2>&1; then
    fail "mcp-auth-headers.sh ($leg): did not print a header object: $OUT"
  elif printf '%s' "$OUT" | jq -e 'keys | map(ascii_downcase) | index("x-license-token")' >/dev/null 2>&1 \
       || printf '%s' "$OUT" | grep -qF -e "$TOKEN_ENV" -e "$TOKEN_TOML"; then
    fail "mcp-auth-headers.sh ($leg): emitted X-License-Token: $OUT"
  else
    pass "mcp-auth-headers.sh ($leg): no X-License-Token with the token in env and toml"
  fi
done

# 4. .mcp.json maps no header to AXONFLOW_LICENSE_TOKEN.
if jq -e '.mcpServers.axonflow.env_http_headers | type == "object"' "$PLUGIN_DIR/.mcp.json" >/dev/null 2>&1; then
  if jq -e '[.mcpServers.axonflow.env_http_headers, .mcpServers.axonflow.http_headers]
            | map(to_entries[]?) | map(select((.key | ascii_downcase) == "x-license-token"
              or .value == "AXONFLOW_LICENSE_TOKEN")) | length == 0' "$PLUGIN_DIR/.mcp.json" >/dev/null; then
    pass ".mcp.json: no header maps the licence token"
  else
    fail ".mcp.json: a header still maps the licence token"
  fi
else
  fail ".mcp.json: env_http_headers table missing"
fi

# 5. The installed config.toml maps no header to the licence token. A fake
#    codex CLI writes the base [mcp_servers.axonflow] section the way the
#    real one does.
mkdir -p "$WORK/bin" "$WORK/inst-home/.codex"
cat > "$WORK/bin/codex" <<'SH'
#!/usr/bin/env bash
CONFIG="${CODEX_HOME:-$HOME/.codex}/config.toml"
case "$1 $2" in
  "mcp add") touch "$CONFIG"; printf '\n[mcp_servers.%s]\nurl = "%s"\n' "$3" "$5" >> "$CONFIG" ;;
esac
exit 0
SH
chmod +x "$WORK/bin/codex"
env -u CODEX_HOME PATH="$WORK/bin:$PATH" HOME="$WORK/inst-home" AXONFLOW_ENDPOINT="http://agent.test:8080" \
  AXONFLOW_LICENSE_TOKEN="$TOKEN_ENV" bash "$INSTALLER" >"$WORK/install.out" 2>&1
CFG="$WORK/inst-home/.codex/config.toml"
if [ ! -f "$CFG" ] || ! grep -q '^\[mcp_servers\.axonflow\.env_http_headers\]' "$CFG"; then
  fail "installer: config.toml or its env_http_headers table was not written"
elif grep -qiE 'x-license-token|AXONFLOW_LICENSE_TOKEN' "$CFG"; then
  fail "installer: config.toml still maps the licence token"
else
  pass "installer: config.toml maps no header to the licence token"
fi
if grep -qiE 'license.?token|AXON-' "$WORK/install.out"; then
  fail "installer: output still tells the user to set a licence token"
else
  pass "installer: output says nothing about a licence token"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
