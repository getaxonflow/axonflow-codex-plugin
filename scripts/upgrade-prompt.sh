#!/usr/bin/env bash
# Hosted upgrade-prompt envelope handling (umbrella getaxonflow/axonflow-enterprise#1958).
#
# Sourceable helpers used by the plugin's hook scripts to:
#   1. Detect the structured Hosted limit envelope on 429 / 403 responses
#      from the AxonFlow agent.
#   2. Tell the operator on stderr, in the plugin's own neutral words, that an
#      AxonFlow limit was reached, with a once-per-day stamp so the message
#      doesn't spam every hook. The server's upgrade.wording is never
#      repeated (servers before the Hosted Starter rename sold a retired
#      plan in it). Only an envelope whose upgrade.tier is "HostedStarter"
#      also gets an upgrade line, which always points at the public pricing
#      page; the envelope's buy_url and compare_url are never printed.
#   3. Honor the Retry-After header by stamping a throttle-until file —
#      subsequent invocations short-circuit the network call locally
#      until the deadline passes (matches the deadline carried in the
#      envelope's resets_at). Prevents the silent-retry pattern that
#      generated 581 retries from one IP in 18h pre-envelope.
#
# All output goes to stderr; stdout is reserved for the Claude Code hook
# protocol (any byte on stdout from a non-deny path breaks the parser).
#
# Cache layout (mode 0700):
#   ~/.cache/axonflow/throttle-until                 — epoch deadline file
#   ~/.cache/axonflow/upgrade-prompt-last-shown      — date stamp (YYYY-MM-DD)
#   ~/.cache/axonflow/auth-failure-prompt-last-shown — date stamp (YYYY-MM-DD)
#
# Functions exported to callers:
#   axonflow_throttle_active            — exit 0 if throttle deadline still in future
#   axonflow_handle_envelope_response   — args: <http_code> <body_file> <headers_file>
#   axonflow_handle_auth_failure        — args: <http_code> <body_file> <headers_file>

# Guard against multi-source.
if [ -n "${_AXONFLOW_UPGRADE_PROMPT_LOADED:-}" ]; then
  return 0 2>/dev/null || exit 0
fi
_AXONFLOW_UPGRADE_PROMPT_LOADED=1

_AXONFLOW_CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/axonflow"
_AXONFLOW_THROTTLE_FILE="${_AXONFLOW_CACHE_DIR}/throttle-until"
_AXONFLOW_PROMPT_STAMP="${_AXONFLOW_CACHE_DIR}/upgrade-prompt-last-shown"
_AXONFLOW_AUTH_PROMPT_STAMP="${_AXONFLOW_CACHE_DIR}/auth-failure-prompt-last-shown"
# 5-minute back-off after a 401 — long enough to break a tight retry loop
# (the audit-storm pattern from axonflow-enterprise#2275: 716 × 401 in 24h
# from a single source IP), short enough that the user can recover quickly
# after refreshing credentials. Resolved at call time in
# axonflow_handle_auth_failure so AXONFLOW_AUTH_FAILURE_COOLDOWN_SECONDS
# (canonical env-var name shared across the AxonFlow plugin family) can
# override for testing/tuning without re-sourcing.

_axonflow_ensure_cache_dir() {
  if [ ! -d "$_AXONFLOW_CACHE_DIR" ]; then
    mkdir -p "$_AXONFLOW_CACHE_DIR" 2>/dev/null && chmod 0700 "$_AXONFLOW_CACHE_DIR" 2>/dev/null
  fi
}

# axonflow_throttle_active
#   Returns 0 if a throttle deadline is in effect (current epoch < stamp).
#   Caller should skip outbound governed calls and fall open for this hook.
#   On first hook of a new throttle period the function also re-emits a
#   short stderr nudge so the operator sees they're in the back-off window.
axonflow_throttle_active() {
  if [ ! -f "$_AXONFLOW_THROTTLE_FILE" ]; then
    return 1
  fi
  local until_epoch
  until_epoch=$(awk 'NR==1 {print $1}' "$_AXONFLOW_THROTTLE_FILE" 2>/dev/null)
  if [ -z "$until_epoch" ] || ! [[ "$until_epoch" =~ ^[0-9]+$ ]]; then
    rm -f "$_AXONFLOW_THROTTLE_FILE" 2>/dev/null
    return 1
  fi
  local now
  now=$(date -u +%s)
  if [ "$now" -lt "$until_epoch" ]; then
    return 0
  fi
  # Deadline passed — clear the stamp so the next call goes through normally.
  rm -f "$_AXONFLOW_THROTTLE_FILE" 2>/dev/null
  return 1
}

# axonflow_throttle_reason
#   Prints the reason recorded alongside the active throttle deadline
#   ("auth_failure" for a 401 cooldown, the envelope's limit_type for
#   quota throttles, empty when absent). Callers use this to branch on
#   WHY governance is paused — e.g. pre-tool-check.sh fails CLOSED on an
#   auth_failure throttle when a per-user token is configured
#   (axonflow-enterprise#2944), instead of the default fall-open.
axonflow_throttle_reason() {
  [ -f "$_AXONFLOW_THROTTLE_FILE" ] || return 0
  awk 'NR==1 {print $2}' "$_AXONFLOW_THROTTLE_FILE" 2>/dev/null
}

# _axonflow_should_show_prompt_today
#   Returns 0 if today's date stamp is missing (so we should show the
#   upgrade prompt at most once per UTC day).
_axonflow_should_show_prompt_today() {
  _axonflow_ensure_cache_dir
  local today
  today=$(date -u +%Y-%m-%d)
  if [ -f "$_AXONFLOW_PROMPT_STAMP" ]; then
    local last
    last=$(awk 'NR==1 {print $1}' "$_AXONFLOW_PROMPT_STAMP" 2>/dev/null)
    if [ "$last" = "$today" ]; then
      return 1
    fi
  fi
  echo "$today" >"$_AXONFLOW_PROMPT_STAMP" 2>/dev/null
  return 0
}

# _axonflow_iso8601_to_epoch <iso8601-string>
#   Converts an RFC 3339 / ISO 8601 timestamp to a UTC epoch.
#   Handles GNU date and BSD date (macOS). Echoes the epoch on success;
#   echoes empty + returns 1 on failure.
_axonflow_iso8601_to_epoch() {
  local ts="$1"
  [ -z "$ts" ] && return 1
  local epoch
  # GNU date
  epoch=$(date -u -d "$ts" +%s 2>/dev/null) && [ -n "$epoch" ] && {
    echo "$epoch"; return 0;
  }
  # BSD date (macOS) — strip 'Z' fractional seconds suffix variations
  local clean="${ts%Z}"
  clean="${clean%.*}"
  epoch=$(date -u -j -f "%Y-%m-%dT%H:%M:%S" "$clean" +%s 2>/dev/null) && [ -n "$epoch" ] && {
    echo "$epoch"; return 0;
  }
  return 1
}

# --- Hosted plan named in the limit envelope -----------------------------------
# A Hosted server's limit envelope names the plan (plan_display_name: "Free",
# "Hosted Starter", "Hosted Team", "Hosted Scale"), when governance resumes
# (period_resets_at) and where to upgrade (upgrade_url). The handler below
# stores sanitised copies in these variables for the hook's warning; each is
# empty when the envelope does not carry it (an older server), and the warning
# then keeps its earlier wording. No server string is printed as sent.
AXONFLOW_LIMIT_PLAN=""
AXONFLOW_LIMIT_RESUMES_AT=""
AXONFLOW_LIMIT_UPGRADE_LINK=""
# Where the upgrade link points when the envelope's upgrade_url is missing or
# is not an https getaxonflow.com URL.
AXONFLOW_HOSTED_PRICING_URL="https://getaxonflow.com/saas-pricing/"

# _axonflow_plan_name <raw>: letters, digits and single spaces only, at most 40
# characters; empty when nothing is left.
_axonflow_plan_name() {
  printf '%s' "$1" | tr -cd 'A-Za-z0-9 ' | tr -s ' ' | cut -c1-40 | sed 's/^ //; s/ $//'
}

# _axonflow_rfc3339_ok <value>: 0 for a plain RFC 3339 timestamp with every
# field in range: month 01-12, a day that exists in that month (29 February
# only in a leap year), hour 00-23, minute and second 00-59, and an offset of
# 00-23 hours and 00-59 minutes. The length (at most 40) is checked before
# the pattern, so a server-sent value of any size never reaches the regex or
# the output.
_axonflow_rfc3339_ok() {
  local v="$1" re='^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(\.[0-9]{1,9})?(Z|[+-]([0-9]{2}):([0-9]{2}))$'
  [ "${#v}" -le 40 ] || return 1
  [[ "$v" =~ $re ]] || return 1
  local y=$((10#${BASH_REMATCH[1]})) mo=$((10#${BASH_REMATCH[2]})) d=$((10#${BASH_REMATCH[3]})) h=$((10#${BASH_REMATCH[4]})) mi=$((10#${BASH_REMATCH[5]})) se=$((10#${BASH_REMATCH[6]}))
  local oh=$((10#${BASH_REMATCH[9]:-0})) om=$((10#${BASH_REMATCH[10]:-0})) dim
  [ "$mo" -ge 1 ] && [ "$mo" -le 12 ] || return 1
  case "$mo" in
    2) if [ $((y % 4)) -eq 0 ] && { [ $((y % 100)) -ne 0 ] || [ $((y % 400)) -eq 0 ]; }; then dim=29; else dim=28; fi ;;
    4|6|9|11) dim=30 ;;
    *) dim=31 ;;
  esac
  [ "$d" -ge 1 ] && [ "$d" -le "$dim" ] && [ "$h" -le 23 ] && [ "$mi" -le 59 ] && [ "$se" -le 59 ] && [ "$oh" -le 23 ] && [ "$om" -le 59 ]
}

# _axonflow_plan_resumes_at <limit_type> <period_resets_at>: the period reset
# time when it is a plain RFC 3339 timestamp. A per-minute or plain rate limit
# resets within the minute, so the billing period's end is not its resume time.
_axonflow_plan_resumes_at() {
  case "$1" in per_minute|rate_limited) return 0 ;; esac
  if _axonflow_rfc3339_ok "$2"; then
    printf '%s' "$2"
  fi
}

# _axonflow_upgrade_link <raw>: the envelope's upgrade_url when it is an https
# URL on getaxonflow.com with a plain path; the public pricing page otherwise.
_axonflow_upgrade_link() {
  local re='^https://([a-z0-9][a-z0-9-]*[.])*getaxonflow[.]com(/[A-Za-z0-9._~/?=&%-]*)?$'
  if [ "${#1}" -le 200 ] && [[ "$1" =~ $re ]]; then
    printf '%s' "$1"
  else
    printf '%s' "$AXONFLOW_HOSTED_PRICING_URL"
  fi
}

# _axonflow_request_limit_type <limit_type>: 0 for a limit on request volume,
# the kind that stops Hosted governance until it resets.
_axonflow_request_limit_type() {
  case "$1" in per_minute|rate_limited|daily_quota|monthly_governed_events) return 0 ;; esac
  return 1
}

# axonflow_handle_envelope_response <http_code> <body_file> <headers_file>
#   Detects the structured Hosted limit envelope on the response and, when
#   present:
#     - Emits the plugin's limit line, and for a HostedStarter envelope the
#       upgrade link, to stderr (gated by once-per-day stamp)
#     - Stamps the throttle-until file so subsequent hooks answer locally
#       until the deadline passes (the calls run degraded meanwhile: allowed,
#       warned and logged locally; operator ruling 2026-12-06)
#   Returns 0 if an envelope was detected and handled; 1 otherwise.
axonflow_handle_envelope_response() {
  local http_code="$1"
  local body_file="$2"
  local headers_file="$3"
  AXONFLOW_LIMIT_PLAN=""; AXONFLOW_LIMIT_RESUMES_AT=""; AXONFLOW_LIMIT_UPGRADE_LINK=""

  if [ -z "$http_code" ] || [ ! -f "$body_file" ]; then
    return 1
  fi

  # Only 429 and 403 carry the V1 envelope. Other statuses (200, 5xx, etc.)
  # are not envelope-bearing and are handled by the caller's existing logic.
  case "$http_code" in
    429|403) ;;
    *) return 1 ;;
  esac

  if ! command -v jq >/dev/null 2>&1; then
    return 1
  fi

  # The envelope can arrive in two shapes:
  #  (a) Direct HTTP body (429 daily-quota path, 403 non-MCP gates):
  #      `{ "error": ..., "limit_type": ..., "tier": ..., "upgrade": {...} }`
  #  (b) JSON-RPC wrapped (403 returned via /api/v1/mcp-server tools/call
  #      gates): `{ "result": { "content": [ {"type":"text","text":"<json>"}],
  #      "isError": true } }` where the text payload is the envelope.
  local limit_type upgrade_tier resets_at envelope=""
  limit_type=$(jq -r '.limit_type // empty' "$body_file" 2>/dev/null)
  if [ -z "$limit_type" ]; then
    # Try the JSON-RPC wrapped shape.
    local wrapped
    wrapped=$(jq -r '.result.content[0].text // empty' "$body_file" 2>/dev/null)
    if [ -n "$wrapped" ]; then
      limit_type=$(echo "$wrapped" | jq -r '.limit_type // empty' 2>/dev/null)
      upgrade_tier=$(echo "$wrapped" | jq -r '.upgrade.tier // empty' 2>/dev/null)
      resets_at=$(echo "$wrapped" | jq -r '.resets_at // empty' 2>/dev/null)
      envelope="$wrapped"
    fi
  else
    upgrade_tier=$(jq -r '.upgrade.tier // empty' "$body_file" 2>/dev/null)
    resets_at=$(jq -r '.resets_at // empty' "$body_file" 2>/dev/null)
    envelope=$(cat "$body_file" 2>/dev/null)
  fi
  if [ -n "$envelope" ]; then
    AXONFLOW_LIMIT_PLAN=$(_axonflow_plan_name "$(echo "$envelope" | jq -r '.plan_display_name // empty | strings' 2>/dev/null)")
  fi
  if [ -n "$AXONFLOW_LIMIT_PLAN" ]; then
    AXONFLOW_LIMIT_RESUMES_AT=$(_axonflow_plan_resumes_at "$limit_type" "$(echo "$envelope" | jq -r '.period_resets_at // empty | strings' 2>/dev/null)")
    AXONFLOW_LIMIT_UPGRADE_LINK=$(_axonflow_upgrade_link "$(echo "$envelope" | jq -r '.upgrade_url // empty | strings' 2>/dev/null)")
  fi

  # Any HTTP 429 is a limit, even without the envelope. The Hosted MCP route's
  # monthly cap answers 429 with JSON-RPC -32043 and the limit only in the
  # X-Axonflow-Tier-Limit header; a plain 429 is a rate limit.
  if [ -z "$limit_type" ] && [ "$http_code" = "429" ]; then
    limit_type=$(awk 'BEGIN{IGNORECASE=1} tolower($1)=="x-axonflow-tier-limit:" {gsub(/\r/,""); print $2; exit}' "$headers_file" 2>/dev/null | tr -cd 'a-z_' | cut -c1-40)
    [ -n "$limit_type" ] || limit_type="rate_limited"
  fi
  if [ -z "$limit_type" ]; then
    return 1
  fi

  # Stamp the throttle-until deadline. Prefer the envelope's resets_at (when
  # present); fall back to the Retry-After header. For object-count limits
  # (active_policies) and binary feature gates (feature_pro_only) neither
  # is set — use a short cooldown so we don't hammer the agent on retries.
  _axonflow_ensure_cache_dir
  local deadline_epoch=""
  # Only a checked timestamp is parsed: an unchecked value can be any size,
  # and the date conversion is slow on a long one (bash 3.2).
  if _axonflow_rfc3339_ok "$resets_at"; then
    deadline_epoch=$(_axonflow_iso8601_to_epoch "$resets_at" || true)
  fi
  if [ -z "$deadline_epoch" ] && [ -f "$headers_file" ]; then
    local retry_after
    retry_after=$(awk 'BEGIN{IGNORECASE=1} /^retry-after:/ {gsub(/\r/,""); print $2; exit}' "$headers_file" 2>/dev/null)
    if [ -n "$retry_after" ] && [[ "$retry_after" =~ ^[0-9]+$ ]]; then
      deadline_epoch=$(($(date -u +%s) + retry_after))
    fi
  fi
  if [ -z "$deadline_epoch" ] && [ "$limit_type" = "monthly_governed_events" ]; then
    # No deadline on the wire: back off five minutes, then re-probe.
    deadline_epoch=$(($(date -u +%s) + 300))
  fi
  if [ -z "$deadline_epoch" ]; then
    # No clock-driven deadline — short cooldown to avoid a tight retry loop.
    deadline_epoch=$(($(date -u +%s) + 60))
  fi
  echo "$deadline_epoch $limit_type" >"$_AXONFLOW_THROTTLE_FILE" 2>/dev/null

  # Emit the upgrade prompt at most once per UTC day so we don't spam every
  # hook fire. The throttle-until file ensures we still back off the network
  # immediately even when the prompt is suppressed.
  if _axonflow_should_show_prompt_today; then
    local resets="" type_word
    type_word=$(printf '%s' "$limit_type" | tr -cd 'a-z_' | cut -c1-40)
    # The server's resets_at is printed only as a plain RFC 3339 timestamp.
    if _axonflow_rfc3339_ok "$resets_at"; then
      resets=" It resets at ${resets_at}."
    fi
    # A Hosted envelope that names the plan gets one plan-named line: which
    # plan, which limit, and (for a request limit in Hosted mode, where calls
    # run ungoverned) when governance resumes. Without plan_display_name (an
    # older server) the earlier lines are printed unchanged.
    if [ -n "$AXONFLOW_LIMIT_PLAN" ]; then
      if _axonflow_request_limit_type "$limit_type" && [ "${AXONFLOW_MODE:-}" = "community-saas" ]; then
        [ -n "$AXONFLOW_LIMIT_RESUMES_AT" ] && resets=""
        echo "[AxonFlow] Your ${AXONFLOW_LIMIT_PLAN} plan reached its limit (${type_word}).${resets} AxonFlow is not governing calls until ${AXONFLOW_LIMIT_RESUMES_AT:-the limit resets} or an upgrade: ${AXONFLOW_LIMIT_UPGRADE_LINK}" >&2
      else
        echo "[AxonFlow] Your ${AXONFLOW_LIMIT_PLAN} plan reached a limit (${type_word}).${resets} Upgrade: ${AXONFLOW_LIMIT_UPGRADE_LINK}" >&2
      fi
      return 0
    fi
    {
      echo "[AxonFlow] AxonFlow limit reached (${type_word}); on Hosted, governed tool calls run without governance, with a warning, until it resets.${resets}"
      if [ "$upgrade_tier" = "HostedStarter" ]; then
        echo "[AxonFlow] Upgrade: https://getaxonflow.com/pricing/ (Hosted Starter)"
      fi
    } >&2
  fi
  return 0
}

# _axonflow_should_show_auth_prompt_today
#   Returns 0 if today's date stamp is missing on the auth-failure prompt
#   (so we show the credential-refresh nudge at most once per UTC day).
#   Kept distinct from the upgrade-prompt stamp so a tier-limit nudge
#   earlier in the day doesn't suppress a later auth-failure nudge (and
#   vice versa) — they're independent operator concerns.
_axonflow_should_show_auth_prompt_today() {
  _axonflow_ensure_cache_dir
  local today
  today=$(date -u +%Y-%m-%d)
  if [ -f "$_AXONFLOW_AUTH_PROMPT_STAMP" ]; then
    local last
    last=$(awk 'NR==1 {print $1}' "$_AXONFLOW_AUTH_PROMPT_STAMP" 2>/dev/null)
    if [ "$last" = "$today" ]; then
      return 1
    fi
  fi
  echo "$today" >"$_AXONFLOW_AUTH_PROMPT_STAMP" 2>/dev/null
  return 0
}

# axonflow_handle_auth_failure <http_code> <body_file> <headers_file>
#   Detects HTTP 401 responses from the AxonFlow agent and stamps a
#   short cooldown so subsequent hook fires short-circuit locally
#   instead of re-firing the same auth-failing request in a tight loop.
#
#   Background — axonflow-enterprise#2275: a single source IP fired 716 ×
#   401 in 24h against /api/v1/audit/tool-call. The envelope handler above
#   only fires on 429 / 403. This helper stamps the cooldown; the pre-tool
#   hook blocks during it so a revoked credential never permits a tool call.
#
#   Returns 0 iff the response is HTTP 401; 1 otherwise. The body_file +
#   headers_file arguments are accepted for API parity with
#   axonflow_handle_envelope_response and reserved for future use (e.g.
#   reading Retry-After or surfacing an agent-supplied wording) — neither
#   is currently consulted because 401 envelopes from the agent are not
#   currently structured.
axonflow_handle_auth_failure() {
  local http_code="$1"
  # body_file ($2) + headers_file ($3) accepted for symmetry with
  # axonflow_handle_envelope_response; intentionally unused today.

  if [ -z "$http_code" ]; then
    return 1
  fi

  case "$http_code" in
    401) ;;
    *) return 1 ;;
  esac

  _axonflow_ensure_cache_dir
  local cooldown deadline_epoch
  cooldown="${AXONFLOW_AUTH_FAILURE_COOLDOWN_SECONDS:-300}"
  # Reject non-integer / negative overrides — fall back to 300s so a typo
  # in the env var doesn't disable the back-off entirely.
  if ! [[ "$cooldown" =~ ^[0-9]+$ ]] || [ "$cooldown" -lt 1 ]; then
    cooldown=300
  fi
  deadline_epoch=$(($(date -u +%s) + cooldown))
  echo "$deadline_epoch auth_failure" >"$_AXONFLOW_THROTTLE_FILE" 2>/dev/null

  # One-time-per-UTC-day stderr prompt so the operator sees the credential
  # refresh nudge without spam. The throttle file ensures we still back
  # off the network immediately even when the prompt is suppressed.
  if _axonflow_should_show_auth_prompt_today; then
    {
      echo "[AxonFlow] Authentication failed (HTTP 401) against the AxonFlow agent. Requests are paused for 5 minutes; governed tool calls remain blocked."
      echo "[AxonFlow] Refresh your credentials: https://getaxonflow.com/dashboard"
      # axonflow-enterprise#2944: when a per-user token was sent, name it as
      # a likely cause — the platform fails closed on a presented-but-invalid
      # X-User-Token (expired, revoked, wrong org), and the generic
      # credential-refresh guidance would send the operator down the wrong
      # path. Never print the token value.
      if [ -n "${AXONFLOW_USER_TOKEN:-}" ]; then
        echo "[AxonFlow] A per-user token is configured (AXONFLOW_USER_TOKEN / user-token.json) and was sent as X-User-Token — if it is expired, revoked, or minted for a different org, the platform rejects every governed request; ask your admin to rotate it, or remove it to fall back to shared-credential attribution."
      fi
    } >&2
  fi
  return 0
}

# axonflow_handle_envelope_text gives an envelope that arrived as a tool
# RESULT's text (HTTP 200) the same handling as a 429/403 body: the throttle
# stamp and the once-a-day upgrade prompt. Returns 0 when the text is an
# envelope, 1 otherwise.
axonflow_handle_envelope_text() {
  local text="$1" tmp rc
  [ -n "$text" ] || return 1
  echo "$text" | jq -e 'type == "object" and has("limit_type")' >/dev/null 2>&1 || return 1
  tmp=$(mktemp "${TMPDIR:-/tmp}/axonflow.XXXXXXXXXX") || return 1
  printf '%s' "$text" >"$tmp"
  axonflow_handle_envelope_response "429" "$tmp" "/dev/null"
  rc=$?
  rm -f "$tmp"
  return $rc
}
