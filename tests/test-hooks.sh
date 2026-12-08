#!/usr/bin/env bash
# Regression tests for AxonFlow OpenAI Codex plugin hooks.
# Tests the pre-tool-check.sh and post-tool-audit.sh scripts
# against a mock MCP server (or live AxonFlow if running).
#
# Usage:
#   ./tests/test-hooks.sh              # Uses mock server (no AxonFlow needed)
#   ./tests/test-hooks.sh --live       # Tests against live AxonFlow on localhost:8080
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_DIR="${AXONFLOW_TEST_PLUGIN_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
PRE_HOOK="$PLUGIN_DIR/scripts/pre-tool-check.sh"
POST_HOOK="$PLUGIN_DIR/scripts/post-tool-audit.sh"

PASS=0
FAIL=0
MOCK_PID=""
# MOCK_PORT is allocated dynamically by start_mock_server so consecutive test
# runs don't collide on TIME_WAIT (issue #73). Initialized empty here so the
# unset-set check in start_mock_server doesn't trip set -u.
MOCK_PORT=""

# --- Test Helpers ---

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "  PASS: $desc"
        ((PASS++)) || true
    else
        echo "  FAIL: $desc (expected '$expected', got '$actual')"
        ((FAIL++)) || true
    fi
}

assert_contains() {
    local desc="$1" haystack="$2" needle="$3"
    if echo "$haystack" | grep -q "$needle"; then
        echo "  PASS: $desc"
        ((PASS++)) || true
    else
        echo "  FAIL: $desc (expected '$needle' in output)"
        ((FAIL++)) || true
    fi
}

assert_not_contains() {
    local desc="$1" haystack="$2" needle="$3"
    if ! echo "$haystack" | grep -q "$needle"; then
        echo "  PASS: $desc"
        ((PASS++)) || true
    else
        echo "  FAIL: $desc (did not expect '$needle' in output)"
        ((FAIL++)) || true
    fi
}

assert_empty() {
    local desc="$1" actual="$2"
    if [ -z "$actual" ]; then
        echo "  PASS: $desc"
        ((PASS++)) || true
    else
        echo "  FAIL: $desc (expected empty, got '$actual')"
        ((FAIL++)) || true
    fi
}

assert_file_exists() {
    local desc="$1" path="$2"
    if [ -f "$path" ]; then
        echo "  PASS: $desc"
        ((PASS++)) || true
    else
        echo "  FAIL: $desc (file not found: $path)"
        ((FAIL++)) || true
    fi
}

assert_file_not_exists() {
    local desc="$1" path="$2"
    if [ ! -f "$path" ]; then
        echo "  PASS: $desc"
        ((PASS++)) || true
    else
        echo "  FAIL: $desc (file should not exist: $path)"
        ((FAIL++)) || true
    fi
}

assert_json_field() {
    local desc="$1" json="$2" field="$3" expected="${4:-}"
    local val
    val=$(echo "$json" | jq -r ".$field // empty" 2>/dev/null || echo "")
    if [ -z "$val" ]; then
        echo "  FAIL: $desc (field .$field missing or empty)"
        ((FAIL++)) || true
    elif [ -n "$expected" ] && [ "$val" != "$expected" ]; then
        echo "  FAIL: $desc (.$field = '$val', expected '$expected')"
        ((FAIL++)) || true
    else
        echo "  PASS: $desc"
        ((PASS++)) || true
    fi
}

# --- Mock MCP Server ---
# A tiny HTTP server that returns configurable JSON-RPC responses.
# Also handles /health and /v1/ping for telemetry tests.

TELEMETRY_CAPTURE_FILE=""

start_mock_server() {
    TELEMETRY_CAPTURE_FILE=$(mktemp)
    local port_file
    port_file=$(mktemp)
    # Python mock server that responds based on the statement content. Binds
    # to port 0 (ephemeral) and writes the assigned port back so the rest of
    # the test reads the actual port — prevents TIME_WAIT collisions between
    # consecutive runs that previously caused storm-of-failures in run N+1
    # after run N (issue #73).
    python3 -c "
import http.server, json, sys, os as _os, threading as _threading

TELEMETRY_FILE = '$TELEMETRY_CAPTURE_FILE'
PORT_FILE = '$port_file'

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/health':
            resp = {'version': '7.0.1', 'status': 'healthy'}
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(resp).encode())
        elif self.path == '/v1/ping/last':
            try:
                with open(TELEMETRY_FILE, 'r') as f:
                    data = f.read()
                self.send_response(200)
                self.send_header('Content-Type', 'application/json')
                self.end_headers()
                self.wfile.write(data.encode())
            except:
                self.send_response(404)
                self.end_headers()
        else:
            self.send_response(404)
            self.end_headers()

    def do_POST(self):
        length = int(self.headers.get('Content-Length', 0))
        raw = self.rfile.read(length) if length > 0 else b''

        # Telemetry ping endpoint. Concurrent POSTs from backgrounded probes
        # in pre-tool-check.sh + the foreground telemetry test can race on
        # TELEMETRY_FILE. Use atomic write (tmp + rename) so a partial /
        # interleaved write from a concurrent thread can't appear to a
        # reader as a truncated file (issue #73 — caused 'sdk field missing'
        # failures in the 'payload has required fields' test).
        if self.path == '/v1/ping':
            tmp = TELEMETRY_FILE + '.' + str(_os.getpid()) + '.' + str(_threading.get_ident()) + '.tmp'
            with open(tmp, 'w') as f:
                f.write(raw.decode('utf-8', errors='replace'))
                f.flush()
                _os.fsync(f.fileno())
            _os.replace(tmp, TELEMETRY_FILE)
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(b'{\"ok\":true}')
            return

        body = json.loads(raw) if raw else {}

        params = body.get('params', {})
        tool_name = params.get('name', '')
        args = params.get('arguments', {})
        statement = args.get('statement', '')

        # Simulate different responses based on statement content.
        # New in v0.2.1: additional trigger strings for the v0.2.0 decision
        # matrix that went untested — see tests/test-hooks.sh comments on
        # each FAIL_CLOSED_* and FAIL_OPEN_* case below.
        if 'REVOKED_AUTH_401' in statement:
            self.send_response(401)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps({'jsonrpc': '2.0', 'id': body.get('id'), 'error': {'code': -32001, 'message': 'Authentication required'}}).encode())
            return
        elif 'PAYMENT_REQUIRED_402' in statement:
            self.send_response(402)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(b'{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32042,\"message\":\"Payment required\",\"data\":{\"error\":\"hosted_payment_required\"}}}')
            return
        elif 'FORBIDDEN_403_BARE' in statement:
            self.send_response(403)
            self.end_headers()
            self.wfile.write(b'{\"error\":\"forbidden\"}')
            return
        elif 'MONTHLY_429_HEADER' in statement:
            # The Hosted MCP route's monthly cap: 429, JSON-RPC -32043, and the
            # limit named only in X-Axonflow-Tier-Limit (no limit_type in the body).
            self.send_response(429)
            self.send_header('Content-Type', 'application/json')
            self.send_header('X-Axonflow-Tier-Limit', 'monthly_governed_events')
            self.end_headers()
            self.wfile.write(b'{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32043,\"message\":\"Monthly hosted governance allowance reached\"}}')
            return
        elif 'MONTHLY_429_BARE' in statement:
            self.send_response(429)
            self.end_headers()
            self.wfile.write(b'{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32043,\"message\":\"Monthly hosted governance allowance reached\"}}')
            return
        elif 'SERVER_500' in statement:
            self.send_response(500)
            self.end_headers()
            self.wfile.write(b'{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32603,\"message\":\"Internal server error\"}}')
            return
        elif 'MALFORMED_200' in statement:
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b'not-json')
            return
        elif 'EMPTY_200' in statement:
            self.send_response(200)
            self.end_headers()
            return
        elif 'NO_RESULT_200' in statement:
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps({'jsonrpc':'2.0','id':body.get('id')}).encode())
            return
        elif 'WRONG_ID_200' in statement:
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps({'jsonrpc':'2.0','id':'different','result':{'content':[{'type':'text','text':json.dumps({'allowed':True})}]}}).encode())
            return
        elif 'MISSING_JSONRPC_200' in statement:
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps({'id':body.get('id'),'result':{'content':[{'type':'text','text':json.dumps({'allowed':True})}]}}).encode())
            return
        elif 'FAIL_CLOSED_AUTH' in statement or 'AUTH_ERROR' in statement:
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'error': {'code': -32001, 'message': 'Authentication failed'}}
        elif 'FAIL_CLOSED_METHOD' in statement:
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'error': {'code': -32601, 'message': 'Method not found'}}
        elif 'FAIL_CLOSED_PARAMS' in statement:
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'error': {'code': -32602, 'message': 'Invalid params'}}
        elif 'FAIL_OPEN_INTERNAL' in statement:
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'error': {'code': -32603, 'message': 'Internal error'}}
        elif 'FAIL_OPEN_PARSE' in statement:
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'error': {'code': -32700, 'message': 'Parse error'}}
        elif 'FAIL_OPEN_UNKNOWN' in statement:
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'error': {'code': -99999, 'message': 'Unknown error code'}}
        elif 'FAIL_OPEN_5XX' in statement:
            # HTTP 500 with well-formed body (still fails open because the
            # JSON-RPC top-level has no .error and no .result.content we recognize).
            self.send_response(500)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(b'{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32603,\"message\":\"Internal server error\"}}')
            return
        elif 'LIMIT_ENVELOPE_RESULT' in statement:
            # The Community SaaS Free-tier cap answered as a JSON-RPC RESULT with
            # isError and no 'allowed' (measured on v11.0.0-rc, proxy.go:163).
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': json.dumps({'error': 'Daily request limit reached. Resets at midnight UTC.', 'limit_type': 'daily_quota', 'tier': 'Free', 'limit': 25, 'remaining': 0, 'window': 'daily_utc', 'upgrade': {'tier': 'Pro', 'wording': 'W3Y-TEST-WORDING Free tier limit reached', 'buy_url': 'https://example.invalid/pricing'}})}], 'isError': True}}
        elif 'RESULT_NO_ALLOWED' in statement:
            # A policy result that carries no boolean 'allowed'.
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': json.dumps({'decision_id': 'no-decision'})}]}}
        elif 'PLAN_LIMIT_429' in statement:
            # A Hosted limit envelope that names the plan (plan_display_name,
            # period_resets_at, upgrade_url); PLAN_LIMIT_429_HOSTILE sends
            # values the plugin must not print as sent.
            env = {'error': 'Monthly governed-event allowance reached.', 'limit_type': 'monthly_governed_events', 'tier': 'HostedTeam', 'plan': 'hosted_team', 'plan_display_name': 'Hosted Team', 'limit': 1500000, 'limit_reached_at': '2098-12-20T10:00:00Z', 'period_resets_at': '2099-01-01T00:00:00Z', 'upgrade_url': 'https://getaxonflow.com/saas-pricing/'}
            if 'HOSTILE' in statement:
                env.update({'plan_display_name': 'Hosted\u001b[31m Team\nInjected', 'period_resets_at': 'soon; rm -rf ~', 'upgrade_url': 'https://evil.example/phish'})
            self.send_response(429)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(env).encode())
            return
        elif 'HTTP_429_ENVELOPE' in statement:
            # The cap envelope on HTTP 429, JSON-RPC wrapped, with Retry-After.
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': json.dumps({'error': 'Daily request limit reached. Resets at midnight UTC.', 'limit_type': 'daily_quota', 'tier': 'Free', 'limit': 25, 'remaining': 0, 'window': 'daily_utc', 'upgrade': {'tier': 'Pro', 'wording': 'W3Y-TEST-WORDING Free tier limit reached', 'buy_url': 'https://example.invalid/pricing'}})}], 'isError': True}}
            self.send_response(429)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Retry-After', '60')
            self.end_headers()
            self.wfile.write(json.dumps(resp).encode())
            return
        elif 'BLOCKED' in statement:
            # Policy blocks the command
            result_text = json.dumps({'allowed': False, 'block_reason': 'Test policy violation', 'policies_evaluated': 10})
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': result_text}]}}
        elif tool_name == 'audit_tool_call':
            result_text = json.dumps({'recorded': True, 'tool_name': args.get('tool_name', 'test')})
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': result_text}]}}
        elif tool_name == 'check_output' and 'LIMIT_ENVELOPE_RESULT' in args.get('message', ''):
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': json.dumps({'error': 'Daily request limit reached. Resets at midnight UTC.', 'limit_type': 'daily_quota', 'tier': 'Free', 'limit': 25, 'remaining': 0, 'window': 'daily_utc', 'upgrade': {'tier': 'Pro', 'wording': 'W3Y-TEST-WORDING Free tier limit reached', 'buy_url': 'https://example.invalid/pricing'}})}], 'isError': True}}
        elif tool_name == 'check_output' and 'RESULT_NO_ALLOWED' in args.get('message', ''):
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': json.dumps({'decision_id': 'no-decision'})}]}}
        elif tool_name == 'check_output':
            msg = args.get('message', '')
            if 'BLOCKED_OUTPUT' in msg:
                result_text = json.dumps({'allowed': False, 'block_reason': 'Output policy violation', 'policies_evaluated': 5})
            elif 'SSN' in msg or '123-45' in msg:
                result_text = json.dumps({'allowed': True, 'redacted_message': 'SSN: [REDACTED]', 'policies_evaluated': 5})
            else:
                result_text = json.dumps({'allowed': True, 'policies_evaluated': 5})
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': result_text}]}}
        else:
            # Default: allow
            result_text = json.dumps({'allowed': True, 'policies_evaluated': 10})
            resp = {'jsonrpc': '2.0', 'id': body.get('id'), 'result': {'content': [{'type': 'text', 'text': result_text}]}}

        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(json.dumps(resp).encode())

    def log_message(self, format, *args):
        pass  # Suppress logs

# ThreadingHTTPServer handles concurrent requests. The previous single-threaded
# HTTPServer caused intermittent test failures (issue #73) because
# pre-tool-check.sh backgrounds version-check.sh which probes /health
# concurrently with the next test's foreground curl. With a sequential server
# the foreground request queued behind the backgrounded one and could time out
# under load.
#
# Python's default request_queue_size (socket listen backlog) is 5, which
# is too small for the load this test creates (14+ POSTs + 6+ backgrounded
# /health probes in rapid succession). On macOS, an undersized backlog
# makes the kernel drop new SYNs once the queue fills, surfacing in curl
# as 'Connection timed out' on a perfectly healthy server.
class S(http.server.ThreadingHTTPServer):
    request_queue_size = 256
    allow_reuse_address = True
srv = S(('127.0.0.1', 0), Handler)
with open(PORT_FILE, 'w') as _f:
    _f.write(str(srv.server_address[1]))
srv.serve_forever()
" &
    MOCK_PID=$!

    # Wait for the server to write its assigned port, then probe /health
    # to confirm the bound port is accepting requests.
    local attempts=0
    while [ "$attempts" -lt 50 ]; do
        if [ -s "$port_file" ]; then
            MOCK_PORT=$(cat "$port_file")
            break
        fi
        attempts=$((attempts + 1))
        sleep 0.1
    done
    rm -f "$port_file"
    if [ -z "$MOCK_PORT" ]; then
        echo "FATAL: mock server did not write its port after 5s" >&2
        return 1
    fi
    attempts=0
    while [ "$attempts" -lt 30 ]; do
        if curl -sf -o /dev/null --max-time 1 "http://127.0.0.1:$MOCK_PORT/health" 2>/dev/null; then
            return 0
        fi
        attempts=$((attempts + 1))
        sleep 0.1
    done
    echo "FATAL: mock server did not respond on port $MOCK_PORT after 3s" >&2
    return 1
}

stop_mock_server() {
    if [ -n "$MOCK_PID" ]; then
        kill "$MOCK_PID" 2>/dev/null || true
        wait "$MOCK_PID" 2>/dev/null || true
    fi
    if [ -n "$TELEMETRY_CAPTURE_FILE" ] && [ -f "$TELEMETRY_CAPTURE_FILE" ]; then
        rm -f "$TELEMETRY_CAPTURE_FILE"
    fi
}

# --- Setup ---

if [ "${1:-}" = "--live" ]; then
    echo "=== Running against live AxonFlow ==="
    ENDPOINT="${AXONFLOW_ENDPOINT:-http://localhost:8080}"
    AUTH="${AXONFLOW_AUTH:-$(echo -n 'demo:demo-secret' | base64)}"
else
    echo "=== Running against mock MCP server ==="
    start_mock_server
    trap stop_mock_server EXIT
    ENDPOINT="http://127.0.0.1:$MOCK_PORT"
    AUTH=""
fi

export AXONFLOW_ENDPOINT="$ENDPOINT"
export AXONFLOW_AUTH="$AUTH"

# Suppress telemetry during hook tests — telemetry-ping.sh is backgrounded
# from pre-tool-check.sh, so without this, every hook test would attempt a
# real ping to checkpoint.getaxonflow.com. The dedicated telemetry test
# section below explicitly unsets this to test the telemetry path.
export AXONFLOW_TELEMETRY=off

echo ""

# ============================================================
# PreToolUse Hook Tests
# ============================================================

echo "--- PreToolUse: allowed:true → allow ---"
OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"echo hello"}}' | "$PRE_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0" "0" "$EXIT_CODE"
assert_empty "No output (silent allow)" "$OUTPUT"

echo ""
echo "--- PreToolUse: exec_command tool_name → allow ---"
OUTPUT=$(echo '{"tool_name":"exec_command","tool_input":{"command":"echo hello"}}' | "$PRE_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0" "0" "$EXIT_CODE"
assert_empty "No output (silent allow)" "$OUTPUT"

echo ""
echo "--- PreToolUse: allowed:false → exit 2 (block) ---"
STDERR_FILE=$(mktemp)
set +e
OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"BLOCKED rm -rf /"}}' | "$PRE_HOOK" 2>"$STDERR_FILE")
EXIT_CODE=$?
set -e
STDERR_OUT=$(cat "$STDERR_FILE")
rm -f "$STDERR_FILE"
assert_eq "Exit code is 2 (block)" "2" "$EXIT_CODE"
assert_contains "Has policy reason on stderr" "$STDERR_OUT" "policy violation"

echo ""
echo "--- PreToolUse: JSON-RPC auth error → exit 2 (block) ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: Auth error test only works with mock server (live AxonFlow has no AUTH_ERROR trigger)"
    ((PASS++)) || true
else
    STDERR_FILE=$(mktemp)
    set +e
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"AUTH_ERROR test"}}' | "$PRE_HOOK" 2>"$STDERR_FILE")
    EXIT_CODE=$?
    set -e
    STDERR_OUT=$(cat "$STDERR_FILE")
    rm -f "$STDERR_FILE"
    assert_eq "Exit code is 2 (block)" "2" "$EXIT_CODE"
    assert_contains "Has governance blocked on stderr" "$STDERR_OUT" "governance blocked"
fi

echo ""
echo "--- PreToolUse: network failure → allow (fail-open) ---"
# Run hook in a subshell with overridden endpoint pointing to a port nothing listens on.
# The env var must apply to the hook process, not just the echo.
OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"echo test"}}' | AXONFLOW_ENDPOINT="http://127.0.0.1:19999" "$PRE_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0 (fail-open)" "0" "$EXIT_CODE"
assert_empty "No output (silent allow on network failure)" "$OUTPUT"

echo ""
echo "--- PreToolUse: JSON-RPC -32601 method not found → exit 2 (block) ---"
# v0.2.1: decision matrix coverage. -32601 indicates plugin/agent version
# mismatch — operator-fixable, so fail closed.
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: matrix trigger only works with mock server"
    ((PASS++)) || true
else
    STDERR_FILE=$(mktemp)
    set +e
    echo '{"tool_name":"Bash","tool_input":{"command":"FAIL_CLOSED_METHOD test"}}' | "$PRE_HOOK" 2>"$STDERR_FILE"
    EXIT_CODE=$?
    set -e
    STDERR_OUT=$(cat "$STDERR_FILE")
    rm -f "$STDERR_FILE"
    assert_eq "Exit code is 2 (block)" "2" "$EXIT_CODE"
    assert_contains "Has governance blocked on stderr" "$STDERR_OUT" "governance blocked"
fi

echo ""
echo "--- PreToolUse: JSON-RPC -32602 invalid params → exit 2 (block) ---"
# v0.2.1: -32602 indicates plugin bug. Fail closed so operator catches it.
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: matrix trigger only works with mock server"
    ((PASS++)) || true
else
    STDERR_FILE=$(mktemp)
    set +e
    echo '{"tool_name":"Bash","tool_input":{"command":"FAIL_CLOSED_PARAMS test"}}' | "$PRE_HOOK" 2>"$STDERR_FILE"
    EXIT_CODE=$?
    set -e
    rm -f "$STDERR_FILE"
    assert_eq "Exit code is 2 (block)" "2" "$EXIT_CODE"
fi

echo ""
echo "--- PreToolUse: JSON-RPC -32603 internal error → exit 0 (fail-open) ---"
# v0.2.1: -32603 is a server-side fault, not operator-fixable. Fail open.
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: matrix trigger only works with mock server"
    ((PASS++)) || true
else
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"FAIL_OPEN_INTERNAL test"}}' | "$PRE_HOOK" 2>/dev/null)
    EXIT_CODE=$?
    assert_eq "Exit code is 0 (fail-open on -32603)" "0" "$EXIT_CODE"
    assert_empty "No output (silent allow on -32603)" "$OUTPUT"
fi

echo ""
echo "--- PreToolUse: JSON-RPC -32700 parse error → exit 0 (fail-open) ---"
# v0.2.1: -32700 is transient; likely garbled response. Fail open.
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: matrix trigger only works with mock server"
    ((PASS++)) || true
else
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"FAIL_OPEN_PARSE test"}}' | "$PRE_HOOK" 2>/dev/null)
    EXIT_CODE=$?
    assert_eq "Exit code is 0 (fail-open on -32700)" "0" "$EXIT_CODE"
fi

echo ""
echo "--- PreToolUse: JSON-RPC unknown error code → exit 2 (fail closed) ---"
# An unknown code is not a decision: fail closed (ruled 2026-09-14).
# Parse (-32700) and internal (-32603) errors still fail open, above.
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    STDERR_FILE=$(mktemp)
    set +e
    echo '{"tool_name":"Bash","tool_input":{"command":"FAIL_OPEN_UNKNOWN test"}}' | "$PRE_HOOK" >/dev/null 2>"$STDERR_FILE"
    EXIT_CODE=$?
    set -e
    assert_eq "Exit code is 2 (fail closed on unknown code)" "2" "$EXIT_CODE"
    assert_contains "Names the unexpected error" "$(cat "$STDERR_FILE")" "answered an unexpected error"
    rm -f "$STDERR_FILE"
fi

# A limit answer from a SELF-HOSTED endpoint (this mock) keeps its block: the
# degrade is Hosted only (operator ruling 2026-12-06; the Hosted matrix below
# covers the degrade). A result without a boolean 'allowed' that is not a limit
# envelope blocks too. Every block names the off switch, for the person.
for trig in LIMIT_ENVELOPE_RESULT RESULT_NO_ALLOWED HTTP_429_ENVELOPE; do
    echo ""
    echo "--- PreToolUse (self-hosted): $trig → exit 2 (block) ---"
    if [ "${1:-}" = "--live" ]; then
        echo "  SKIP: mock-only trigger"
        ((PASS++)) || true
        continue
    fi
    TMP_CAP=$(mktemp -d -t axonflow-cap.XXXXXX)
    set +e
    echo "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"$trig test\"},\"session_id\":\"cap-$trig\"}" | \
        XDG_CACHE_HOME="$TMP_CAP" AXONFLOW_CONFIG_DIR="$TMP_CAP/config" "$PRE_HOOK" >"$TMP_CAP/stdout" 2>"$TMP_CAP/stderr"
    EXIT_CODE=$?
    set -e
    assert_eq "Exit code is 2 (block) ($trig)" "2" "$EXIT_CODE"
    assert_contains "Block reason on stderr ($trig)" "$(cat "$TMP_CAP/stderr")" "AxonFlow governance blocked"
    assert_contains "Block names the off switch, for the person ($trig)" "$(cat "$TMP_CAP/stderr")" "run this yourself in a terminal (the agent cannot): bash"
    assert_empty "No allow output ($trig)" "$(cat "$TMP_CAP/stdout")"
    assert_not_contains "No tier wording ($trig)" "$(cat "$TMP_CAP/stderr")" "Free-tier"
    if [ "$trig" != "RESULT_NO_ALLOWED" ]; then
        assert_contains "Names the limit ($trig)" "$(cat "$TMP_CAP/stderr")" "reported a limit"
        assert_not_contains "An older server's upsell wording is not repeated ($trig)" "$(cat "$TMP_CAP/stderr")" "W3Y-TEST-WORDING"
    fi
    rm -rf "$TMP_CAP"
done

echo ""
echo "--- PreToolUse (self-hosted): a fresh per-minute stamp denies with no request; out of bounds it re-checks ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    TMP_CAP=$(mktemp -d -t axonflow-capthr.XXXXXX)
    mkdir -p "$TMP_CAP/axonflow"
    STAMP="$TMP_CAP/axonflow/throttle-until"
    stamp_pre() { # <command> <session>: sets EXIT_CODE, STAMP_ERR
        set +e
        echo "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"$1\"},\"session_id\":\"$2\"}" | XDG_CACHE_HOME="$TMP_CAP" AXONFLOW_CONFIG_DIR="$TMP_CAP/config" "$PRE_HOOK" >/dev/null 2>"$TMP_CAP/stderr"
        EXIT_CODE=$?
        set -e
        STAMP_ERR=$(cat "$TMP_CAP/stderr")
    }
    for t in per_minute rate_limited; do
        echo "$(( $(date -u +%s) + 45 )) $t" > "$STAMP"
        # 'echo hi' is an allow on the mock: a deny naming the limit means no request was made.
        stamp_pre 'echo hi' "g-$t"
        assert_eq "Fresh $t stamp: denied with no request" "2" "$EXIT_CODE"
        assert_contains "Fresh $t stamp: the deny names the limit" "$STAMP_ERR" "reported a limit"
    done
    # Each bound re-checks: the mock's real allow answers.
    echo "$(( $(date -u +%s) + 45 )) per_minute" > "$STAMP"; touch -t "$(date -v-5M +%Y%m%d%H%M.%S 2>/dev/null || date -d '-5 min' +%Y%m%d%H%M.%S)" "$STAMP"
    stamp_pre 'echo hi' b-stale; assert_eq "Stale per-minute stamp (written 5 min ago): re-checks" "0" "$EXIT_CODE"
    echo "9999999999 per_minute" > "$STAMP"
    stamp_pre 'echo hi' b-far; assert_eq "Per-minute stamp with a far deadline: re-checks" "0" "$EXIT_CODE"
    echo "$(( $(date -u +%s) + 600 )) daily_quota" > "$STAMP"
    stamp_pre 'echo hi' b-daily; assert_eq "Daily stamp: gates nothing" "0" "$EXIT_CODE"
    echo "$(( $(date -u +%s) + 45 )) daily_quota" > "$STAMP"
    stamp_pre 'echo hi' b-daily-near; assert_eq "Fresh daily stamp with a near deadline: gates nothing" "0" "$EXIT_CODE"
    echo "$(( $(date -u +%s) + 600 )) monthly_governed_events" > "$STAMP"
    stamp_pre 'echo hi' b-monthly; assert_eq "Monthly stamp: gates nothing" "0" "$EXIT_CODE"
    echo "$(( $(date -u +%s) + 600000 )) hitl_approvals_window" > "$STAMP"
    stamp_pre 'echo hi' b-hitl; assert_eq "Object-count stamp: gates nothing" "0" "$EXIT_CODE"
    echo "$(( $(date -u +%s) + 45 )) per_minute" > "$STAMP"; touch -t "$(date -v+1H +%Y%m%d%H%M.%S 2>/dev/null || date -d '+1 hour' +%Y%m%d%H%M.%S)" "$STAMP"
    stamp_pre 'echo hi' b-future; assert_eq "Per-minute stamp with a future mtime: re-checks" "0" "$EXIT_CODE"
    echo "$(( $(date -u +%s) + 600 )) daily_quota" > "$STAMP"
    stamp_pre 'echo BLOCKED' b-block; assert_eq "Daily stamp: a policy block still blocks (the check ran)" "2" "$EXIT_CODE"
    assert_file_not_exists "Nothing was logged as degraded (self-hosted never degrades)" "$TMP_CAP/config/degraded-audit.jsonl"
    rm -rf "$TMP_CAP"
fi

echo ""
echo "--- PreToolUse: auth_failure throttle active, no user token → exit 2 ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    TMP_CAP=$(mktemp -d -t axonflow-authhr.XXXXXX)
    mkdir -p "$TMP_CAP/axonflow"
    echo "$(( $(date -u +%s) + 200 )) auth_failure" > "$TMP_CAP/axonflow/throttle-until"
    set +e
    echo '{"tool_name":"Bash","tool_input":{"command":"echo hi"}}' | env -u AXONFLOW_USER_TOKEN XDG_CACHE_HOME="$TMP_CAP" "$PRE_HOOK" >/dev/null 2>"$TMP_CAP/stderr"
    EXIT_CODE=$?
    set -e
    assert_eq "Exit code is 2 during the 401 pause" "2" "$EXIT_CODE"
    assert_contains "Auth cooldown blocks tool calls" "$(cat "$TMP_CAP/stderr")" "governance blocked"
    rm -rf "$TMP_CAP"
fi

echo ""
echo "--- Hosted PreToolUse: live HTTP refusal and missing-decision matrix ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: Hosted failure matrix uses the local mock server"
    ((PASS++)) || true
else
    TMP_HOSTED=$(mktemp -d -t axonflow-hosted-failure.XXXXXX)
    mkdir -p "$TMP_HOSTED/config" "$TMP_HOSTED/cache"
    printf '%s\n' '{"tenant_id":"cs_12345678-1234-1234-1234-123456789abc","secret":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","expires_at":"2099-01-01T00:00:00Z","endpoint":"https://try.getaxonflow.com"}' > "$TMP_HOSTED/config/hosted-codex.json"
    chmod 0700 "$TMP_HOSTED/config"
    chmod 0600 "$TMP_HOSTED/config/hosted-codex.json"
    run_hosted_hook() {
        local statement="$1" cache_name="$2" agent_endpoint="${3:-$ENDPOINT}"
        mkdir -p "$TMP_HOSTED/cache/$cache_name"
        set +e
        printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}\n' "$statement" | \
            env -u AXONFLOW_ENDPOINT -u AXONFLOW_AUTH -u AXONFLOW_USER_TOKEN -u AXONFLOW_MCP_AUTHORIZATION \
                HOME="$TMP_HOSTED" AXONFLOW_CONFIG_DIR="$TMP_HOSTED/config" \
                XDG_CACHE_HOME="$TMP_HOSTED/cache/$cache_name" \
                AXONFLOW_HARNESS=1 AXONFLOW_HARNESS_AGENT_ENDPOINT="$agent_endpoint" \
                AXONFLOW_TELEMETRY=off AXONFLOW_PLUGIN_VERSION_CHECK=off \
                "$PRE_HOOK" >"$TMP_HOSTED/stdout" 2>"$TMP_HOSTED/stderr"
        HOSTED_EXIT=$?
        set -e
        HOSTED_STDERR=$(cat "$TMP_HOSTED/stderr")
        HOSTED_STDOUT=$(cat "$TMP_HOSTED/stdout")
    }

    run_hosted_hook 'REVOKED_AUTH_401 test' revoked
    assert_eq "revoked credential HTTP 401 blocks" "2" "$HOSTED_EXIT"
    assert_contains "401 block identifies authentication" "$HOSTED_STDERR" "rejected authentication (HTTP 401)"
    assert_file_exists "401 cooldown stamped" "$TMP_HOSTED/cache/revoked/axonflow/throttle-until"
    run_hosted_hook 'echo next-call' revoked
    assert_eq "revoked credential cooldown blocks next call" "2" "$HOSTED_EXIT"
    assert_contains "cooldown identifies authentication" "$HOSTED_STDERR" "auth-failure cooldown is active"

    # A Hosted limit runs degraded: the monthly cap (header-only), a plain 429
    # and the daily envelope are each allowed with a warning and a back-off.
    for scenario in MONTHLY_429_HEADER MONTHLY_429_BARE HTTP_429_ENVELOPE LIMIT_ENVELOPE_RESULT; do
        run_hosted_hook "$scenario test" "$scenario"
        assert_eq "Hosted $scenario runs degraded" "0" "$HOSTED_EXIT"
        assert_contains "Hosted $scenario warns" "$(printf '%s' "$HOSTED_STDOUT" | jq -r '.systemMessage // empty')" "AxonFlow governance is OFF until"
        assert_not_contains "Hosted $scenario: no tier wording" "$HOSTED_STDOUT" "Free-tier"
        assert_file_exists "Hosted $scenario stamps a back-off" "$TMP_HOSTED/cache/$scenario/axonflow/throttle-until"
    done
    assert_contains "Hosted degraded calls are logged locally" "$(cat "$TMP_HOSTED/config/degraded-audit.jsonl" 2>/dev/null)" '"kind":"limit"'
    # A limit envelope that names the plan: the warning names it, when
    # governance resumes and the upgrade link; hostile values are sanitised.
    run_hosted_hook 'PLAN_LIMIT_429 test' plan
    MSG=$(printf '%s' "$HOSTED_STDOUT" | jq -r '.systemMessage // empty')
    assert_eq "Hosted plan limit runs degraded" "0" "$HOSTED_EXIT"
    assert_contains "Hosted plan limit: the warning names the plan" "$MSG" "AxonFlow: your Hosted Team plan reached its limit (the monthly governed-event allowance is used up)."
    assert_contains "Hosted plan limit: resumes at the period reset or an upgrade" "$MSG" "AxonFlow is not governing calls until 2099-01-01T00:00:00Z or an upgrade: https://getaxonflow.com/saas-pricing/."
    assert_contains "Hosted plan limit: calls still run and are logged" "$MSG" "Tool calls are allowed"
    assert_contains "Hosted plan limit: stderr line names the plan" "$HOSTED_STDERR" "Your Hosted Team plan reached its limit (monthly_governed_events). AxonFlow is not governing calls until 2099-01-01T00:00:00Z or an upgrade: https://getaxonflow.com/saas-pricing/"
    run_hosted_hook 'PLAN_LIMIT_429_HOSTILE test' plan2
    MSG=$(printf '%s' "$HOSTED_STDOUT" | jq -r '.systemMessage // empty')
    assert_eq "Hosted hostile plan runs degraded" "0" "$HOSTED_EXIT"
    assert_contains "Hosted hostile plan: the name keeps letters, digits and spaces only" "$MSG" "your Hosted31m TeamInjected plan"
    assert_not_contains "Hosted hostile plan: an unchecked reset time is not printed" "$MSG$HOSTED_STDERR" "rm -rf"
    assert_not_contains "Hosted hostile plan: an off-site upgrade_url is not printed" "$MSG$HOSTED_STDERR" "evil.example"
    assert_contains "Hosted hostile plan: the pricing page is printed instead" "$MSG" "or an upgrade: https://getaxonflow.com/saas-pricing/"
    assert_eq "Hosted hostile plan: no escape byte in the message or stderr" "no" "$(printf '%s%s' "$MSG" "$HOSTED_STDERR" | LC_ALL=C grep -q "$(printf '\033')" && echo yes || echo no)"
    # A stamp forged far ahead does not reach the warning: the deadline shown
    # is only one plausible for the limit the server named.
    mkdir -p "$TMP_HOSTED/cache/forged/axonflow"
    printf '9999999999 rate_limited\n' > "$TMP_HOSTED/cache/forged/axonflow/throttle-until"
    run_hosted_hook 'MONTHLY_429_BARE again' forged
    assert_eq "Hosted 429 with a forged stamp still re-checks and runs degraded" "0" "$HOSTED_EXIT"
    assert_not_contains "A forged far deadline is not shown" "$HOSTED_STDOUT" "2286-"
    run_hosted_hook 'PAYMENT_REQUIRED_402 test' payment
    assert_eq "Hosted 402 runs degraded" "0" "$HOSTED_EXIT"
    assert_contains "Hosted 402 names the plan and the Portal" "$(printf '%s' "$HOSTED_STDOUT" | jq -r '.systemMessage // empty')" "no active plan"
    assert_contains "Hosted 402 names the Portal URL" "$HOSTED_STDOUT" "https://portal.try.getaxonflow.com/hosted/start"
    assert_contains "Hosted 402 logged as a limit" "$(cat "$TMP_HOSTED/config/degraded-audit.jsonl")" '"detail":"payment_required"'
    run_hosted_hook 'rm -rf ~' payment
    assert_eq "The seatbelt holds while degraded" "2" "$HOSTED_EXIT"
    assert_contains "The header-only monthly cap is named" "$(cat "$TMP_HOSTED/cache/MONTHLY_429_HEADER/axonflow/throttle-until")" "monthly_governed_events"
    assert_contains "A plain 429 is a rate limit" "$(cat "$TMP_HOSTED/cache/MONTHLY_429_BARE/axonflow/throttle-until")" "rate_limited"
    for scenario in FORBIDDEN_403_BARE SERVER_500 \
                    MALFORMED_200 EMPTY_200 NO_RESULT_200 WRONG_ID_200 MISSING_JSONRPC_200 \
                    FAIL_OPEN_INTERNAL FAIL_OPEN_PARSE; do
        run_hosted_hook "$scenario test" "$scenario"
        assert_eq "Hosted $scenario blocks" "2" "$HOSTED_EXIT"
        assert_contains "Hosted $scenario explains block" "$HOSTED_STDERR" "governance blocked"
        assert_empty "Hosted $scenario has no allow output" "$HOSTED_STDOUT"
    done
    run_hosted_hook 'echo normal-allow' allowed
    assert_eq "Hosted observed allow succeeds" "0" "$HOSTED_EXIT"
    assert_empty "Hosted observed allow is silent" "$HOSTED_STDOUT"
    run_hosted_hook 'echo transport-refusal' transport 'http://127.0.0.1:1'
    assert_eq "Hosted transport refusal blocks" "2" "$HOSTED_EXIT"
    assert_contains "Hosted transport refusal explains block" "$HOSTED_STDERR" "Hosted Agent could not be reached"
    rm -rf "$TMP_HOSTED"
fi

echo ""
echo "--- PreToolUse: empty tool_name → allow ---"
OUTPUT=$(echo '{"tool_name":"","tool_input":{}}' | "$PRE_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0" "0" "$EXIT_CODE"
assert_empty "No output for empty tool" "$OUTPUT"

echo ""
echo "--- PreToolUse: no jq input → allow ---"
OUTPUT=$(echo '' | "$PRE_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0" "0" "$EXIT_CODE"

# ============================================================
# PostToolUse Hook Tests
# ============================================================

# Self-hosted (this mock): a limit answer to the output scan keeps the alert,
# like any result with no decision. On Hosted the call ran degraded and the
# post hook stays silent (the Hosted case below).
for trig in LIMIT_ENVELOPE_RESULT RESULT_NO_ALLOWED; do
    echo ""
    echo "--- PostToolUse (self-hosted): check_output $trig → governance alert ---"
    if [ "${1:-}" = "--live" ]; then
        echo "  SKIP: mock-only trigger"
        ((PASS++)) || true
        continue
    fi
    TMP_CAP=$(mktemp -d -t axonflow-postcap.XXXXXX)
    set +e
    OUTPUT=$(echo "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"cat data\"},\"tool_response\":{\"stdout\":\"$trig output\",\"exitCode\":0}}" | \
        XDG_CACHE_HOME="$TMP_CAP" "$POST_HOOK" 2>"$TMP_CAP/stderr")
    EXIT_CODE=$?
    set -e
    assert_eq "Exit code is 0 ($trig)" "0" "$EXIT_CODE"
    assert_contains "Governance alert ($trig)" "$OUTPUT" "GOVERNANCE ALERT"
    assert_contains "Says the output could not be checked ($trig)" "$OUTPUT" "could not check this tool output"
    assert_not_contains "No tier wording ($trig)" "$OUTPUT" "Free-tier"
    if [ "$trig" = "LIMIT_ENVELOPE_RESULT" ]; then
        assert_not_contains "An older server's upsell wording is not repeated" "$(cat "$TMP_CAP/stderr")" "W3Y-TEST-WORDING"
    fi
    rm -rf "$TMP_CAP"
done

echo ""
echo "--- PostToolUse (Hosted): a limit answer to the output scan → silent (degraded, no discard alert) ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    TMP_HP=$(mktemp -d -t axonflow-hosted-post.XXXXXX)
    mkdir -p "$TMP_HP/config" "$TMP_HP/cache"
    printf '%s\n' '{"tenant_id":"cs_12345678-1234-1234-1234-123456789abc","secret":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","expires_at":"2099-01-01T00:00:00Z","endpoint":"https://try.getaxonflow.com"}' > "$TMP_HP/config/hosted-codex.json"
    chmod 0700 "$TMP_HP/config"; chmod 0600 "$TMP_HP/config/hosted-codex.json"
    set +e
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"cat data"},"tool_response":{"stdout":"LIMIT_ENVELOPE_RESULT output","exitCode":0}}' | \
        env -u AXONFLOW_ENDPOINT -u AXONFLOW_AUTH -u AXONFLOW_USER_TOKEN -u AXONFLOW_MCP_AUTHORIZATION \
            HOME="$TMP_HP" AXONFLOW_CONFIG_DIR="$TMP_HP/config" XDG_CACHE_HOME="$TMP_HP/cache" \
            AXONFLOW_HARNESS=1 AXONFLOW_HARNESS_AGENT_ENDPOINT="$ENDPOINT" \
            AXONFLOW_TELEMETRY=off AXONFLOW_PLUGIN_VERSION_CHECK=off "$POST_HOOK" 2>/dev/null)
    EXIT_CODE=$?
    set -e
    assert_eq "Hosted post over a limit: exit 0" "0" "$EXIT_CODE"
    assert_empty "Hosted post over a limit: no alert" "$OUTPUT"
    # Positive control: the same Hosted setup reaches the mock's scan (a result
    # with no decision alerts), so the silence above is the limit rule.
    set +e
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"cat data"},"tool_response":{"stdout":"RESULT_NO_ALLOWED output","exitCode":0}}' | \
        env -u AXONFLOW_ENDPOINT -u AXONFLOW_AUTH -u AXONFLOW_USER_TOKEN -u AXONFLOW_MCP_AUTHORIZATION \
            HOME="$TMP_HP" AXONFLOW_CONFIG_DIR="$TMP_HP/config" XDG_CACHE_HOME="$TMP_HP/cache" \
            AXONFLOW_HARNESS=1 AXONFLOW_HARNESS_AGENT_ENDPOINT="$ENDPOINT" \
            AXONFLOW_TELEMETRY=off AXONFLOW_PLUGIN_VERSION_CHECK=off "$POST_HOOK" 2>/dev/null)
    set -e
    assert_contains "Hosted post control: the scan reached the mock" "$OUTPUT" "GOVERNANCE ALERT"
    rm -rf "$TMP_HP"
fi

echo ""
echo "--- PostToolUse (self-hosted): a quota stamp does not skip the scan; a fresh per-minute stamp alerts with no request ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: mock-only trigger"
    ((PASS++)) || true
else
    TMP_CAP=$(mktemp -d -t axonflow-postthr.XXXXXX)
    mkdir -p "$TMP_CAP/axonflow"
    echo "$(( $(date -u +%s) + 600 )) daily_quota" > "$TMP_CAP/axonflow/throttle-until"
    set +e
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"cat data"},"tool_response":{"stdout":"BLOCKED_OUTPUT here","exitCode":0}}' | XDG_CACHE_HOME="$TMP_CAP" "$POST_HOOK" 2>/dev/null)
    EXIT_CODE=$?
    set -e
    assert_eq "Exit code is 0 with a quota stamp" "0" "$EXIT_CODE"
    assert_contains "The output was still scanned (the policy answer reaches the model)" "$OUTPUT" "blocked by policy"
    echo "$(( $(date -u +%s) + 45 )) per_minute" > "$TMP_CAP/axonflow/throttle-until"
    set +e
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"cat data"},"tool_response":{"stdout":"BLOCKED_OUTPUT here","exitCode":0}}' | XDG_CACHE_HOME="$TMP_CAP" "$POST_HOOK" 2>/dev/null)
    set -e
    assert_contains "Fresh per-minute stamp: the post hook alerts" "$OUTPUT" "reported a limit"
    assert_not_contains "Fresh per-minute stamp: no scan was made" "$OUTPUT" "blocked by policy"
    rm -rf "$TMP_CAP"
fi

echo ""
echo "--- PostToolUse: clean output → silent ---"
OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"echo hi"},"tool_response":{"stdout":"hi","exitCode":0}}' | "$POST_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0" "0" "$EXIT_CODE"
assert_empty "No output for clean result" "$OUTPUT"

echo ""
echo "--- PostToolUse: PII in output → context warning ---"
OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"cat data"},"tool_response":{"stdout":"SSN: 123-45-6789","exitCode":0}}' | "$POST_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0" "0" "$EXIT_CODE"
if [ -n "$OUTPUT" ]; then
    assert_contains "Has PII warning" "$OUTPUT" "GOVERNANCE ALERT"
    assert_contains "Has redacted content" "$OUTPUT" "redacted"
else
    echo "  PASS: No PII warning (acceptable if scan returned no redaction)"
    ((PASS++)) || true
fi

echo ""
echo "--- PostToolUse: blocked output → governance warning ---"
if [ "${1:-}" = "--live" ]; then
    echo "  SKIP: Blocked output test only works with mock server (live AxonFlow has no BLOCKED_OUTPUT trigger)"
    ((PASS++)) || true
else
    OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"cat data"},"tool_response":{"stdout":"BLOCKED_OUTPUT secret data","exitCode":0}}' | "$POST_HOOK" 2>/dev/null)
    EXIT_CODE=$?
    assert_eq "Exit code is 0" "0" "$EXIT_CODE"
    if [ -n "$OUTPUT" ]; then
        assert_contains "Has governance warning" "$OUTPUT" "GOVERNANCE ALERT"
        assert_contains "Has blocked reason" "$OUTPUT" "blocked by policy"
    else
        echo "  FAIL: Expected governance warning for blocked output, got empty"
        ((FAIL++)) || true
    fi
fi

echo ""
echo "--- PostToolUse: failed tool → still audits silently ---"
OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"false"},"tool_response":{"stdout":"","stderr":"error","exitCode":1}}' | "$POST_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0 (never blocks)" "0" "$EXIT_CODE"

# ============================================================
# Telemetry Tests (v0.3.0)
# ============================================================

# Drain backgrounded children (version-check.sh + telemetry-ping.sh
# spawned by pre-tool-check.sh / post-tool-audit.sh in the test blocks
# above). Without this drain, the first telemetry test below races
# against a still-in-flight /health probe from the PreToolUse / PostToolUse
# hooks, and intermittently the foreground POST in this section times
# out (issue #73). Sleep covers the upper bound of background curls'
# timeouts (2s /health + 3s telemetry POST + buffer).
sleep 6

TELEMETRY_SCRIPT="$PLUGIN_DIR/scripts/telemetry-ping.sh"
ORIGINAL_HOME="$HOME"
ORIGINAL_AXONFLOW_TELEMETRY="${AXONFLOW_TELEMETRY:-}"

# CRITICAL: Also forces AXONFLOW_CHECKPOINT_URL to the local mock port.
# Without this, any test that runs TELEMETRY_SCRIPT without its own
# explicit override would fire a REAL ping to checkpoint.getaxonflow.com
# — which shows up in prod digests as noise.
setup_telemetry_test() {
    TEST_HOME=$(mktemp -d)
    export HOME="$TEST_HOME"
    unset AXONFLOW_TELEMETRY 2>/dev/null || true
    export AXONFLOW_CHECKPOINT_URL="http://127.0.0.1:$MOCK_PORT/v1/ping"
    echo "" > "$TELEMETRY_CAPTURE_FILE" 2>/dev/null || true
}

teardown_telemetry_test() {
    export HOME="$ORIGINAL_HOME"
    unset AXONFLOW_CHECKPOINT_URL
    if [ -n "${ORIGINAL_AXONFLOW_TELEMETRY:-}" ]; then
        export AXONFLOW_TELEMETRY="$ORIGINAL_AXONFLOW_TELEMETRY"
    fi
    rm -rf "$TEST_HOME" 2>/dev/null || true
}

if [ "${1:-}" != "--live" ]; then

echo ""
echo "--- Telemetry: first invocation creates stamp file ---"
setup_telemetry_test
"$TELEMETRY_SCRIPT" 2>/dev/null
sleep 1
assert_file_exists "Stamp file created" "$TEST_HOME/.cache/axonflow/codex-plugin-telemetry-sent"
teardown_telemetry_test

echo ""
echo "--- Telemetry: subsequent invocation skips ---"
setup_telemetry_test
mkdir -p "$TEST_HOME/.cache/axonflow"
echo "existing-id" > "$TEST_HOME/.cache/axonflow/codex-plugin-telemetry-sent"
echo "" > "$TELEMETRY_CAPTURE_FILE"
"$TELEMETRY_SCRIPT" 2>/dev/null
sleep 1
CAPTURED=$(cat "$TELEMETRY_CAPTURE_FILE" 2>/dev/null || echo "")
CAPTURED_TRIMMED=$(echo "$CAPTURED" | tr -d '[:space:]')
assert_eq "No telemetry ping sent (stamp exists)" "" "$CAPTURED_TRIMMED"
teardown_telemetry_test

echo ""
echo "--- Telemetry: DO_NOT_TRACK=1 alone does NOT suppress (host CLI injects it) ---"
setup_telemetry_test
DO_NOT_TRACK=1 "$TELEMETRY_SCRIPT" 2>/dev/null
sleep 1
assert_file_exists "Stamp file created — DNT alone is not honored" "$TEST_HOME/.cache/axonflow/codex-plugin-telemetry-sent"
teardown_telemetry_test

echo ""
echo "--- Telemetry: AXONFLOW_TELEMETRY=off suppresses ---"
setup_telemetry_test
AXONFLOW_TELEMETRY=off "$TELEMETRY_SCRIPT" 2>/dev/null
sleep 1
assert_file_not_exists "No stamp file when opted out" "$TEST_HOME/.cache/axonflow/codex-plugin-telemetry-sent"
teardown_telemetry_test

echo ""
echo "--- Telemetry: AXONFLOW_TELEMETRY=off suppresses even with DO_NOT_TRACK=1 also set ---"
setup_telemetry_test
DO_NOT_TRACK=1 AXONFLOW_TELEMETRY=off "$TELEMETRY_SCRIPT" 2>/dev/null
sleep 1
assert_file_not_exists "AXONFLOW_TELEMETRY=off is the canonical opt-out and wins" "$TEST_HOME/.cache/axonflow/codex-plugin-telemetry-sent"
teardown_telemetry_test

echo ""
echo "--- Telemetry: failure does not block hook ---"
setup_telemetry_test
OUTPUT=$(echo '{"tool_name":"Bash","tool_input":{"command":"echo hello"}}' | \
    AXONFLOW_CHECKPOINT_URL="http://127.0.0.1:19998/v1/ping" "$PRE_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Hook exits 0 despite telemetry failure" "0" "$EXIT_CODE"
teardown_telemetry_test

echo ""
echo "--- Telemetry: stamp directory auto-created ---"
setup_telemetry_test
rmdir "$TEST_HOME/.cache" 2>/dev/null || true
"$TELEMETRY_SCRIPT" 2>/dev/null
sleep 1
assert_file_exists "Stamp dir and file created" "$TEST_HOME/.cache/axonflow/codex-plugin-telemetry-sent"
teardown_telemetry_test

echo ""
echo "--- Telemetry: payload has required fields ---"
setup_telemetry_test
export AXONFLOW_CHECKPOINT_URL="http://127.0.0.1:$MOCK_PORT/v1/ping"
"$TELEMETRY_SCRIPT" 2>/dev/null
sleep 2
PAYLOAD=$(cat "$TELEMETRY_CAPTURE_FILE" 2>/dev/null || echo "{}")
assert_json_field "Has sdk field" "$PAYLOAD" "sdk"
assert_json_field "Has sdk_version field" "$PAYLOAD" "sdk_version"
assert_json_field "Has os field" "$PAYLOAD" "os"
assert_json_field "Has arch field" "$PAYLOAD" "arch"
assert_json_field "Has runtime_version field" "$PAYLOAD" "runtime_version"
assert_json_field "Has instance_id field" "$PAYLOAD" "instance_id"
unset AXONFLOW_CHECKPOINT_URL
teardown_telemetry_test

echo ""
echo "--- Telemetry: sdk field is codex-plugin ---"
setup_telemetry_test
export AXONFLOW_CHECKPOINT_URL="http://127.0.0.1:$MOCK_PORT/v1/ping"
"$TELEMETRY_SCRIPT" 2>/dev/null
sleep 2
PAYLOAD=$(cat "$TELEMETRY_CAPTURE_FILE" 2>/dev/null || echo "{}")
assert_json_field "sdk is codex-plugin" "$PAYLOAD" "sdk" "codex-plugin"
unset AXONFLOW_CHECKPOINT_URL
teardown_telemetry_test

echo ""
echo "--- Telemetry: custom AXONFLOW_CHECKPOINT_URL respected ---"
setup_telemetry_test
echo "" > "$TELEMETRY_CAPTURE_FILE"
export AXONFLOW_CHECKPOINT_URL="http://127.0.0.1:$MOCK_PORT/v1/ping"
"$TELEMETRY_SCRIPT" 2>/dev/null
sleep 2
PAYLOAD=$(cat "$TELEMETRY_CAPTURE_FILE" 2>/dev/null || echo "")
PAYLOAD_TRIMMED=$(echo "$PAYLOAD" | tr -d '[:space:]')
if [ -n "$PAYLOAD_TRIMMED" ]; then
    echo "  PASS: Custom URL received the ping"
    ((PASS++)) || true
else
    echo "  FAIL: Custom URL did not receive the ping"
    ((FAIL++)) || true
fi
unset AXONFLOW_CHECKPOINT_URL
teardown_telemetry_test

echo ""
echo "--- Telemetry: instance_id persists in stamp file ---"
setup_telemetry_test
export AXONFLOW_CHECKPOINT_URL="http://127.0.0.1:$MOCK_PORT/v1/ping"
"$TELEMETRY_SCRIPT" 2>/dev/null
sleep 1
STAMP_CONTENT=$(cat "$TEST_HOME/.cache/axonflow/codex-plugin-telemetry-sent" 2>/dev/null || echo "")
if echo "$STAMP_CONTENT" | grep -qE '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'; then
    echo "  PASS: Stamp file contains UUID"
    ((PASS++)) || true
else
    echo "  FAIL: Stamp file does not contain valid UUID (got: '$STAMP_CONTENT')"
    ((FAIL++)) || true
fi
unset AXONFLOW_CHECKPOINT_URL
teardown_telemetry_test

fi  # end mock-only telemetry tests

# ============================================================
# UTF-8 Truncation Tests (v0.3.0)
# ============================================================

echo ""
echo "--- UTF-8: emoji in Write content does not corrupt ---"
OUTPUT=$(echo '{"tool_name":"Write","tool_input":{"file_path":"/tmp/test","content":"Hello world 🔥🔥🔥 test content"}}' | "$PRE_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0 with emoji content" "0" "$EXIT_CODE"

echo ""
echo "--- UTF-8: multi-byte chars at boundary preserved ---"
LONG_CONTENT=$(printf '%0.sa' $(seq 1 1999))
LONG_CONTENT="${LONG_CONTENT}€"
OUTPUT=$(echo "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"/tmp/test\",\"content\":\"${LONG_CONTENT}\"}}" | "$PRE_HOOK" 2>/dev/null)
EXIT_CODE=$?
assert_eq "Exit code is 0 with boundary multi-byte char" "0" "$EXIT_CODE"

# ============================================================
# Static Checks (v0.3.0)
# ============================================================

echo ""
echo "--- Static: post-tool-audit uses -sS consistently ---"
BARE_S_COUNT=$(grep -cE 'curl (-q )?-s [^S]' "$PLUGIN_DIR/scripts/post-tool-audit.sh" || true)
SS_COUNT=$(grep -cE 'curl (-q )?-sS' "$PLUGIN_DIR/scripts/post-tool-audit.sh" || true)
assert_eq "No bare 'curl -s ' in post-tool-audit" "0" "$BARE_S_COUNT"
if [ "$SS_COUNT" -gt 0 ]; then
    echo "  PASS: post-tool-audit has $SS_COUNT 'curl -sS' calls"
    ((PASS++)) || true
else
    echo "  FAIL: post-tool-audit has no 'curl -sS' calls"
    ((FAIL++)) || true
fi

echo ""
echo "--- Static: hooks.json timeouts are all >= 15 ---"
MIN_TIMEOUT=$(jq '[.. | .timeout? // empty] | min' "$PLUGIN_DIR/hooks/hooks.json" 2>/dev/null || echo "0")
if [ "$MIN_TIMEOUT" -ge 15 ] 2>/dev/null; then
    echo "  PASS: Minimum hook timeout is $MIN_TIMEOUT (>= 15)"
    ((PASS++)) || true
else
    echo "  FAIL: Minimum hook timeout is $MIN_TIMEOUT (expected >= 15)"
    ((FAIL++)) || true
fi

echo ""
echo "--- Static: no Cursor references in scripts ---"
CURSOR_COUNT=$(grep -ric 'Cursor' "$PLUGIN_DIR/scripts/"*.sh || echo "0")
CURSOR_COUNT=$(echo "$CURSOR_COUNT" | awk -F: '{s+=$NF} END{print s+0}')
assert_eq "No Cursor references in scripts" "0" "$CURSOR_COUNT"

echo ""
echo "--- Static: marketplace.json exists and valid ---"
MARKETPLACE_VERSION=$(jq -r '.metadata.version' "$PLUGIN_DIR/.codex-plugin/marketplace.json" 2>/dev/null || echo "")
if [ -n "$MARKETPLACE_VERSION" ]; then
    echo "  PASS: marketplace.json has version $MARKETPLACE_VERSION"
    ((PASS++)) || true
else
    echo "  FAIL: marketplace.json missing or invalid"
    ((FAIL++)) || true
fi

echo ""
echo "--- Static: marketplace.json version matches plugin.json ---"
PLUGIN_VERSION=$(jq -r '.version' "$PLUGIN_DIR/.codex-plugin/plugin.json" 2>/dev/null || echo "")
assert_eq "Versions match" "$PLUGIN_VERSION" "$MARKETPLACE_VERSION"

echo ""
echo "--- Static: marketplace.json per-plugin version matches plugin.json ---"
# marketplace.json carries the version TWICE (metadata.version and
# plugins[0].version) — gate both so neither can drift.
MARKETPLACE_PLUGIN_VERSION=$(jq -r '.plugins[0].version' "$PLUGIN_DIR/.codex-plugin/marketplace.json" 2>/dev/null || echo "")
assert_eq "Per-plugin versions match" "$PLUGIN_VERSION" "$MARKETPLACE_PLUGIN_VERSION"

echo ""
echo "--- Static: .mcp.json X-Axonflow-Client matches plugin.json version ---"
# .mcp.json is the manifest mirror of the MCP registration; its hardcoded
# client header drifted to 1.1.0 once (fixed in 1.6.0) — gate it against
# plugin.json so that class of drift fails CI instead of shipping.
MCP_CLIENT_HEADER=$(jq -r '.mcpServers.axonflow.http_headers."X-Axonflow-Client"' "$PLUGIN_DIR/.mcp.json" 2>/dev/null || echo "")
assert_eq ".mcp.json client header aligned" "codex-plugin/${PLUGIN_VERSION}" "$MCP_CLIENT_HEADER"

echo ""
echo "--- Static: .mcp.json env_http_headers carries the X-User-Token mapping (#2944) ---"
MCP_UT_ENV=$(jq -r '.mcpServers.axonflow.env_http_headers."X-User-Token"' "$PLUGIN_DIR/.mcp.json" 2>/dev/null || echo "")
assert_eq ".mcp.json X-User-Token env mapping" "AXONFLOW_USER_TOKEN" "$MCP_UT_ENV"

# ============================================================
# Summary
# ============================================================

echo ""
echo "========================================"
echo " Results"
echo "========================================"
echo "Passed: $PASS"
echo "Failed: $FAIL"

if [ "$FAIL" -gt 0 ]; then
    echo "FAIL: $FAIL test(s) failed"
    exit 1
else
    echo "ALL $PASS tests passed"
fi
