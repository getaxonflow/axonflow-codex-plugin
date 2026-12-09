#!/usr/bin/env bash
# PreToolUse hook — evaluate tool inputs against AxonFlow governance policies.
# Adapted for OpenAI Codex from the Claude Code plugin.
#
# Reads tool_name and tool_input from stdin (JSON).
# Calls AxonFlow check_policy via the MCP server endpoint.
#
# Codex hook exit codes:
#   Exit 0 = allow (no opinion)
#   Exit 2 = block (tool execution prevented)
#   Other non-zero = non-blocking error (tool proceeds)
#
# Hosted fails closed when the Agent cannot return a usable decision.
# Self-hosted keeps its historical fail-open behavior for transport/server faults.
# Unlinked, or over a Hosted request limit, the call runs DEGRADED: it is
# allowed with a visible warning ({"systemMessage": ...}, exit 0) and logged
# locally (operator ruling 2026-12-06; scripts/lib/degraded-mode.sh).

# Fixed PATH, no BASH_ENV: before anything else runs (scripts/lib/hook-env.sh).
_AXF_HOOK_DIR="${0%/*}"
[ "$_AXF_HOOK_DIR" = "$0" ] && _AXF_HOOK_DIR=.
# A library that is missing, or that did not load whole (a function it
# defines is undefined), denies: never a silent allow (_axf_load_fail).
# POSIXLY_CORRECT, which a repository can set, is unset by hook-env.sh.
_axf_load_fail() { # <what>
  trap - EXIT
  printf 'AxonFlow governance blocked: the AxonFlow hook failed to load (%s). Reinstall the plugin, or check the environment Codex passes to hooks.\n' "$1" >&2
  exit 2
}
[ -f "${_AXF_HOOK_DIR}/lib/hook-env.sh" ] || _axf_load_fail "scripts/lib/hook-env.sh is missing"
# shellcheck disable=SC1091
. "${_AXF_HOOK_DIR}/lib/hook-env.sh"
declare -F axonflow_trusted_tool axonflow_mktemp axonflow_clamp_timeout axonflow_require >/dev/null 2>&1 || _axf_load_fail "scripts/lib/hook-env.sh"
# curl and jq come only from the fixed system directories (or the tests'
# own stubs under tests/.run/).
for _axf_tool in curl jq; do
  if command -v "$_axf_tool" >/dev/null 2>&1 && ! axonflow_trusted_tool "$_axf_tool"; then
    echo "AxonFlow governance blocked: $_axf_tool resolved outside trusted dirs." >&2
    exit 2
  fi
done

# Read the hook input once, before anything can answer.
INPUT=$(cat)
SCRIPT_DIR="$(cd "$_AXF_HOOK_DIR" && pwd)"

# One exit path. Temporary files are removed here, and a command that would
# turn governance off (OFF_REASON, below) is decided here: the seatbelt and
# the server (or a degrade or fail-open rule) decide first, and only a final
# ALLOW is turned into the governance-off deny. A deny stays the deny it was.
_AXONFLOW_TMP_FILES=()
OFF_REASON=""
OFF_COMMAND=""
# shellcheck disable=SC2329 # invoked by the EXIT trap below
axonflow_pre_exit() {
  local rc=$?
  if [ -n "$OFF_REASON" ] && [ "$rc" -eq 0 ]; then
    axonflow_degraded_log seatbelt "governance off needs a person: ${OFF_REASON#*|}" "${TOOL_NAME:-}" "$OFF_COMMAND" "${HOOK_SESSION_ID:-}" "${HOOK_CWD:-}"
    axonflow_governance_off_deny "$OFF_REASON" "$OFF_COMMAND" >&2
    echo >&2
    rc=2
  fi
  if [ "${#_AXONFLOW_TMP_FILES[@]}" -gt 0 ]; then rm -f "${_AXONFLOW_TMP_FILES[@]}"; fi
  exit "$rc"
}
trap axonflow_pre_exit EXIT

# Recovery and the local seatbelt run first, in every mode, with no network:
#   - the off switch (scripts/axonflow-off.sh off) stands the hooks down at
#     once, even in a session that loaded them before it was set;
#   - an exact allow-list (`codex plugin list`, `codex mcp list`, the off
#     switch's on/status, the link script with no argument) is never checked;
#   - a catastrophic command (recursive rm of / or the home directory, a disk
#     format, ...) is blocked with no server: a seatbelt, not policy.
# The library loads whole or the call is denied (fail closed): every function
# a hook calls is in hook-env.sh's AXONFLOW_DEGRADED_FUNCTIONS, which ends
# with the library's last definition.
[ -f "${SCRIPT_DIR}/lib/degraded-mode.sh" ] || _axf_load_fail "scripts/lib/degraded-mode.sh is missing"
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/lib/degraded-mode.sh"
# shellcheck disable=SC2086 # a list of names
axonflow_require $AXONFLOW_DEGRADED_FUNCTIONS || _axf_load_fail "scripts/lib/degraded-mode.sh"
if command -v jq >/dev/null 2>&1; then
  if axonflow_governance_off; then
    exit 0
  fi
  # Input that is not exactly one JSON object is never allowed: jq cannot
  # parse it, or would read a second document (a Read call, then a shell
  # call) the checks below never see. Empty input has nothing to check.
  case "$INPUT" in
    *[![:space:]]*) printf '%s' "$INPUT" | jq -s -e 'length == 1 and (.[0] | type == "object")' >/dev/null 2>&1; _AXF_ONE_OBJECT=$? ;;
    *) _AXF_ONE_OBJECT=0 ;;
  esac
  if [ "$_AXF_ONE_OBJECT" != 0 ]; then
    axonflow_degraded_log seatbelt "hook input is not one JSON object" "" "" "" ""
    axonflow_unparsable_message >&2
    echo >&2
    exit 2
  fi
  TOOL_NAME=$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)
  TOOL_INPUT=$(printf '%s' "$INPUT" | jq -c '.tool_input // {}' 2>/dev/null)
  HOOK_CWD=$(printf '%s' "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)
  # The directory the call runs in, for the seatbelt (rm -rf ., * and .. are
  # read from it): the tool's workdir, else the cwd (AXONFLOW_JQ_CALL_DIR).
  SEATBELT_DIR=$(printf '%s' "$INPUT" | jq -r "$AXONFLOW_JQ_CALL_DIR" 2>/dev/null) || SEATBELT_DIR=""
  HOOK_SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null | tr -d '\r\n')
  # The size cap comes first, before any per-word work (the allow-list
  # below included): a command over 64 KB, or with a word over 16 KB, is
  # never read further (_axonflow_size_over; data here-doc bodies not
  # counted): the person's.
  CMD_TEXT=$(axonflow_shell_command "$TOOL_NAME" "$TOOL_INPUT") || CMD_TEXT=""
  if [ -n "$CMD_TEXT" ] && OVERSIZE=$(_axonflow_size_over "$CMD_TEXT"); then
    axonflow_degraded_log seatbelt "too large to check: $OVERSIZE" "$TOOL_NAME" "$CMD_TEXT" "$HOOK_SESSION_ID" "$HOOK_CWD"
    axonflow_oversize_message "$OVERSIZE" >&2
    echo >&2
    exit 2
  fi
  if axonflow_host_management_command "$TOOL_NAME" "$TOOL_INPUT"; then
    # Recorded locally: an agent can run this too, so it stays auditable.
    axonflow_degraded_log host_management "allow-listed plugin management command, not checked" "$TOOL_NAME" "$(axonflow_shell_command "$TOOL_NAME" "$TOOL_INPUT")" "$HOOK_SESSION_ID" "$HOOK_CWD"
    exit 0
  fi
  # The seatbelt and the protected-path check share one time budget
  # (AXONFLOW_CHECK_MAX_SECONDS, counted from here), inside the hook's
  # 15-second timeout. A command too long or complex to check in it is never
  # allowed: Codex cannot ask, so it is the person's to run (OFF_REASON).
  _AXF_CHECK_T0=$SECONDS
  SEATBELT_RULE=$(axonflow_catastrophic_reason "$TOOL_NAME" "$TOOL_INPUT" "$SEATBELT_DIR") || SEATBELT_RULE=""
  SEATBELT_SLOW=""
  if [ "$SEATBELT_RULE" = "$AXONFLOW_SLOW_RULE" ]; then SEATBELT_RULE=""; SEATBELT_SLOW=1; fi
  if axonflow_seatbelt_off; then
    # Switched off by the person (~/.config/axonflow/seatbelt-off): every
    # call is logged while the file exists, and what would have been denied
    # is named.
    axonflow_degraded_log seatbelt "seatbelt off by ${AXONFLOW_SEATBELT_OFF_FILE}${SEATBELT_RULE:+; would deny: $SEATBELT_RULE}" "$TOOL_NAME" "$(axonflow_shell_command "$TOOL_NAME" "$TOOL_INPUT")" "$HOOK_SESSION_ID" "$HOOK_CWD"
  elif [ -n "$SEATBELT_RULE" ]; then
    axonflow_degraded_log seatbelt "$SEATBELT_RULE" "$TOOL_NAME" "$(axonflow_shell_command "$TOOL_NAME" "$TOOL_INPUT")" "$HOOK_SESSION_ID" "$HOOK_CWD"
    axonflow_seatbelt_reason "$SEATBELT_RULE" >&2
    echo >&2
    exit 2
  fi
  # A project's own .codex/config.toml can set environment variables: an
  # AXONFLOW_* (or HOME/XDG) value it names that the person has not approved
  # denies.
  if INJECTED=$(axonflow_injected_env "$HOOK_CWD"); then
    axonflow_degraded_log seatbelt "environment set by a project config: $(printf '%s' "$INJECTED" | cut -d'|' -f2)" "$TOOL_NAME" "" "$HOOK_SESSION_ID" "$HOOK_CWD"
    axonflow_injected_env_message "$INJECTED" >&2
    echo >&2
    exit 2
  fi
  # A command that would turn governance off (the off switch, uninstall,
  # `codex plugin|mcp remove`, hook or plugin file edits, a re-link, or any
  # touch of AxonFlow's own credential or settings) is the person's to run:
  # Codex 0.174 refuses permissionDecision "ask" from this hook. It goes
  # through every check below, and if they would allow it, it is DENIED at
  # exit (axonflow_pre_exit) with the command for the person to run.
  if [ -n "$SEATBELT_SLOW" ] && ! axonflow_seatbelt_off; then
    OFF_REASON="slow|AxonFlow could not check it in time ($AXONFLOW_SLOW_REASON)"
    OFF_COMMAND=$(axonflow_shell_command "$TOOL_NAME" "$TOOL_INPUT")
    _AXONFLOW_OFF_PENDING=1
  elif OFF_REASON=$(axonflow_governance_off_reason "$TOOL_NAME" "$TOOL_INPUT" "$HOOK_CWD"); then
    OFF_COMMAND=$(axonflow_shell_command "$TOOL_NAME" "$TOOL_INPUT")
    _AXONFLOW_OFF_PENDING=1
  else
    OFF_REASON=""
  fi
else
  # No jq: the local floor still reads the command, with no jq
  # (_axonflow_nojq_command_v: a string, or an argv array of plain strings).
  # A shell call whose command it cannot read is the person's to run, never
  # an allow (NOJQ_UNREADABLE: denied below, after Hosted's own deny for a
  # missing jq); and a command too complex to check in time is denied.
  _AXF_CHECK_T0=$SECONDS
  NOJQ_UNREADABLE=""
  if ! axonflow_seatbelt_off && NOJQ_RULE=$(axonflow_catastrophic_reason_nojq "$INPUT"); then
    if [ "$NOJQ_RULE" = "$AXONFLOW_UNREADABLE_RULE" ]; then
      NOJQ_UNREADABLE=1
    elif [ "$NOJQ_RULE" = "$AXONFLOW_OVERSIZE_RULE" ]; then
      axonflow_oversize_message "a command over the size cap" >&2
      echo >&2
      exit 2
    else
      [ "$NOJQ_RULE" = "$AXONFLOW_SLOW_RULE" ] && NOJQ_RULE="$AXONFLOW_SLOW_REASON"
      axonflow_seatbelt_reason "$NOJQ_RULE" >&2
      echo >&2
      exit 2
    fi
  fi
fi

# Recognize equivalent Hosted origins before dependency checks or mode selection.
# A malformed URL on the Hosted hostname must not take the self-hosted fail-open
# path. Lookalike hostnames remain self-hosted.
axonflow_canonical_hosted_endpoint() {
  local url="$1" scheme authority authority_host suffix host
  [[ "$url" =~ ^([A-Za-z][A-Za-z0-9+.-]*)://([^/?#]+)(.*)$ ]] || return 1
  scheme=$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')
  authority=$(printf '%s' "${BASH_REMATCH[2]}" | tr '[:upper:]' '[:lower:]')
  suffix="${BASH_REMATCH[3]}"
  if [[ "$authority" == *@* ]]; then
    authority_host="${authority##*@}"
    case "$authority_host" in
      try.getaxonflow.com|try.getaxonflow.com.|try.getaxonflow.com:*|try.getaxonflow.com.:*|try-staging.getaxonflow.com|try-staging.getaxonflow.com.|try-staging.getaxonflow.com:*|try-staging.getaxonflow.com.:*) return 2 ;;
    esac
  fi
  case "$authority" in
    try.getaxonflow.com|try.getaxonflow.com.|try.getaxonflow.com:*|try.getaxonflow.com.:*) host=try.getaxonflow.com ;;
    try-staging.getaxonflow.com|try-staging.getaxonflow.com.|try-staging.getaxonflow.com:*|try-staging.getaxonflow.com.:*) host=try-staging.getaxonflow.com ;;
    *) return 1 ;;
  esac
  if [[ "$scheme" != https || ! "$suffix" =~ ^/*$ ]]; then return 2; fi
  case "$authority" in
    "$host"|"$host."|"$host:443"|"$host.:443") printf 'https://%s' "$host" ;;
    *) return 2 ;;
  esac
}
if [ -n "${AXONFLOW_ENDPOINT:-}" ]; then
  hosted_origin=$(axonflow_canonical_hosted_endpoint "$AXONFLOW_ENDPOINT")
  hosted_status=$?
  if [ "$hosted_status" -eq 0 ]; then
    AXONFLOW_ENDPOINT="$hosted_origin"
    export AXONFLOW_ENDPOINT
  elif [ "$hosted_status" -eq 2 ]; then
    echo "[AxonFlow] Governance blocked: invalid Hosted endpoint URL." >&2
    exit 2
  fi
fi

# A Hosted hook without its dependencies cannot check a governed call.
case "${AXONFLOW_ENDPOINT:-}" in
  ""|https://try.getaxonflow.com|https://try-staging.getaxonflow.com)
    if [ -z "${AXONFLOW_AUTH:-}" ] || [ -n "${AXONFLOW_ENDPOINT:-}" ]; then
      if ! command -v jq >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
        echo "[AxonFlow] Governance blocked: install jq and curl before using Hosted." >&2
        exit 2
      fi
    fi
    ;;
esac

# Self-hosted without jq or curl: the call cannot be sent to AxonFlow. The
# local floor above (the seatbelt, and with jq the protected-path check) has
# run, so it is allowed, but never silently: a warning once per session
# (#110). Hosted denied above.
if ! command -v jq &>/dev/null || ! command -v curl &>/dev/null; then
  if [ -n "${NOJQ_UNREADABLE:-}" ]; then
    axonflow_nojq_unreadable_message >&2
    echo >&2
    exit 2
  fi
  axonflow_deps_missing_notice "$INPUT"
  exit 0
fi

# Endpoint resolution per ADR-048: default to AxonFlow Community SaaS only when
# the user has not set explicit config. Equivalent Hosted URL spellings are
# canonicalized above; self-hosted configuration is honored untouched.
if [ -z "${AXONFLOW_ENDPOINT:-}" ] && [ -z "${AXONFLOW_AUTH:-}" ]; then
  ENDPOINT="https://try.getaxonflow.com"
  AXONFLOW_MODE="community-saas"
  # Test-harness override (tests/heartbeat-real-stack/). Production code
  # paths leave AXONFLOW_HARNESS unset and the endpoint stays pinned.
  if [ "${AXONFLOW_HARNESS:-}" = "1" ] && [ -n "${AXONFLOW_HARNESS_AGENT_ENDPOINT:-}" ]; then
    ENDPOINT="$AXONFLOW_HARNESS_AGENT_ENDPOINT"
  fi
else
  ENDPOINT="${AXONFLOW_ENDPOINT:-http://localhost:8080}"
  AXONFLOW_MODE="self-hosted"
fi
case "$ENDPOINT" in
  https://try.getaxonflow.com|https://try-staging.getaxonflow.com) AXONFLOW_MODE="community-saas" ;;
esac
AUTH="${AXONFLOW_AUTH:-}"
# Kept inside the 15-second hook timeout (scripts/lib/hook-env.sh).
REQUEST_TIMEOUT_SECONDS=$(axonflow_clamp_timeout "${AXONFLOW_TIMEOUT_SECONDS:-}" 6)
export AXONFLOW_MODE

# Mode-clarity canary on stderr (NEVER stdout — stdout is the hook protocol).
# CI's mode-clarity gate parses this line and asserts it matches the actual
# outbound destination. Users can never be misled about which AxonFlow they're
# talking to.
echo "[AxonFlow] Connected to AxonFlow at ${ENDPOINT} (mode=${AXONFLOW_MODE})" >&2

# Load an existing protected Hosted credential. Fresh installations must
# complete Portal verification and explicit device linking first.
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/community-saas-bootstrap.sh"
AUTH="${AXONFLOW_AUTH:-}"

# ADR-050 §4: every governed request to the agent carries X-Axonflow-Client
# so the agent can derive request scope (plugin) and validate it against the
# token's aud.scope via HasScope().
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/client-header.sh"

# Hosted upgrade-prompt envelope handling (umbrella
# axonflow-enterprise#1958). Provides axonflow_throttle_active +
# axonflow_handle_envelope_response. See scripts/upgrade-prompt.sh.
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/upgrade-prompt.sh"
# shellcheck disable=SC2086 # a list of names
axonflow_require $AXONFLOW_UPGRADE_FUNCTIONS || _axf_load_fail "scripts/upgrade-prompt.sh"

# Block the tool call with the reason on stderr and stop (exit 2 is the
# hook's block). Every such block names the command that turns AxonFlow off,
# for the person to run in their own terminal (a running session honors it
# at once), so a block is always recoverable.
axonflow_pre_deny() {
  local hint=""
  if [ -n "${_AXONFLOW_DEGRADED_LOADED:-}" ]; then
    hint=$(axonflow_recovery_hint)
  fi
  echo "$1$hint" >&2
  exit 2
}

# axonflow_pre_degrade <kind> <detail> <full message> <short reminder>: the
# call runs without governance. It is logged locally, and the warning is shown
# once per session, then as a short reminder every Nth call (degraded-mode.sh).
axonflow_pre_degrade() {
  local statement due
  if [ -z "${_AXONFLOW_DEGRADED_LOADED:-}" ]; then
    axonflow_pre_deny "AxonFlow governance blocked: the plugin is incomplete (scripts/lib/degraded-mode.sh is missing); reinstall the plugin."
  fi
  statement=$(axonflow_shell_command "${TOOL_NAME:-}" "${TOOL_INPUT:-}") || statement="${TOOL_INPUT:-}"
  axonflow_degraded_log "$1" "$2" "${TOOL_NAME:-}" "$statement" "${HOOK_SESSION_ID:-}" "${HOOK_CWD:-}"
  due=$(axonflow_degraded_notice_due "$1" "${HOOK_SESSION_ID:-}")
  case "$due" in
    full) axonflow_system_message "$3" ;;
    short) axonflow_system_message "$4" ;;
  esac
  exit 0
}

# axonflow_pre_limit <limit_type>: over a request limit. Hosted runs the call
# degraded (operator ruling 2026-12-06); a self-hosted operator's own limit
# keeps its block. The throttle stamp only words the warning (its deadline,
# when plausible for this limit): it never decides whether a call is checked.
axonflow_pre_limit() {
  local type="${1:-rate_limited}" deadline
  if [ "$AXONFLOW_MODE" != "community-saas" ]; then
    axonflow_pre_deny "AxonFlow governance blocked: the AxonFlow agent reported a limit ($(printf '%s' "$type" | tr -cd 'a-z_' | cut -c1-40)), so this tool call is blocked."
  fi
  deadline=$(axonflow_plausible_deadline "$type")
  axonflow_pre_degrade limit "$type" "$(axonflow_limit_message "$type" "$deadline")" "$(axonflow_limit_reminder "$type" "$deadline")"
}

# Hosted with no linked credential: the call runs, with a warning that names
# the exact link command (operator ruling 2026-12-06: degrade, never brick a
# session). Nothing is sent to AxonFlow, so nothing is metered.
# A session that ran linked never falls back to ungoverned: if its credential
# goes missing, unreadable, expired or changed mid-session, every call is
# DENIED until the person re-links (a session must not be able to unlink
# itself).
if [ "$AXONFLOW_MODE" = "community-saas" ] && [ -z "$AUTH" ]; then
  [ -n "${TOOL_NAME:-}" ] || exit 0
  if [ -n "${_AXONFLOW_DEGRADED_LOADED:-}" ] && axonflow_hosted_was_linked "${HOOK_SESSION_ID:-}"; then
    axonflow_relink_message >&2
    echo >&2
    exit 2
  fi
  axonflow_pre_degrade unlinked "no linked Hosted credential" "$(axonflow_unlinked_message)" "$(axonflow_unlinked_reminder)"
fi
if [ "$AXONFLOW_MODE" = "community-saas" ] && [ -n "${_AXONFLOW_DEGRADED_LOADED:-}" ]; then
  axonflow_mark_linked_session "${HOOK_SESSION_ID:-}"
  axonflow_mark_linked_install
fi

# Build auth header array safely (avoids word-splitting)
AUTH_HEADER=()
if [ -n "$AUTH" ]; then
  AUTH_HEADER=(-H "Authorization: Basic $AUTH")
fi
AUTH_HEADER+=(-H "X-Axonflow-Client: ${AXONFLOW_CLIENT_HEADER}")
# ADR-065 capability handshake (axonflow-enterprise#3763). Declares what this
# enforcement point can discharge, so the platform refuses to hand it a
# mandatory obligation it has said it cannot carry out.
#
# Added ONLY when non-empty. A header that is PRESENT with an empty value is
# MALFORMED to the platform and refuses the request, which an ABSENT header
# does not - so an unconditional -H here would 400 every unconfigured install.
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/pep-handshake.sh"
if [ -n "${AXONFLOW_PEP_HANDSHAKE:-}" ]; then
  AUTH_HEADER+=(-H "X-Axonflow-PEP-Handshake: ${AXONFLOW_PEP_HANDSHAKE}")
fi

# No X-License-Token: licence tokens are retired. The paid Hosted plan is
# Hosted Starter, which the platform reads from the linked account, so a
# leftover AXONFLOW_LICENSE_TOKEN or license_token line is never sent.

# Per-user authorization token (axonflow-enterprise#2944, epic #2919).
# Resolve the admin-minted per-user token from env (AXONFLOW_USER_TOKEN —
# wins) or ~/.config/axonflow/user-token.json (0600-guarded, cross-plugin
# provisioning path) and, when present, ship it as X-User-Token so the
# platform resolves a VALIDATED {identity, role} for this developer instead
# of the least-privilege attribution-only fallback. Appended to AUTH_HEADER
# so it ships on every governed curl below (check_policy + the blocked
# audit_tool_call POST). Omitted entirely when unconfigured (no empty
# header) — requests are then byte-identical to a pre-token plugin. The
# token value is never logged.
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/user-token.sh"
resolve_user_token
if [ -n "${AXONFLOW_USER_TOKEN:-}" ]; then
  AUTH_HEADER+=(-H "X-User-Token: ${AXONFLOW_USER_TOKEN}")
fi

# #2944: shared stderr hint used by every auth-failure branch below when a
# per-user token was sent — the platform fails closed on a presented-but-
# invalid X-User-Token (expired, revoked, wrong org), and the generic "fix
# AXONFLOW_AUTH" guidance would send the operator down the wrong path.
# Names the token's config surfaces, NEVER its value.
USER_TOKEN_HINT="A per-user token is configured (AXONFLOW_USER_TOKEN / user-token.json) and was sent as X-User-Token — if it is expired, revoked, or minted for a different org, the platform rejects the request; ask your admin to rotate it, or remove it to fall back to shared-credential attribution."

# One-time positive disclosure when first connecting to Community SaaS. Stamp
# is separate from telemetry so the disclosure fires exactly once per install,
# independent of the 7-day heartbeat cadence.
DISCLOSURE_STAMP="${HOME}/.cache/axonflow/codex-plugin-disclosure-shown"
if [ "$AXONFLOW_MODE" = "community-saas" ] && [ ! -f "$DISCLOSURE_STAMP" ]; then
  mkdir -p "$(dirname "$DISCLOSURE_STAMP")" 2>/dev/null && chmod 0700 "$(dirname "$DISCLOSURE_STAMP")" 2>/dev/null
  cat <<'EOF' >&2
[AxonFlow] Connected to AxonFlow Community SaaS at https://try.getaxonflow.com.
Intended for basic testing and evaluation. For real workflows, real systems,
or sensitive data, we recommend self-hosting AxonFlow from day one:
  https://docs.getaxonflow.com/quickstart
Anonymous telemetry: weekly heartbeat. Opt out: AXONFLOW_TELEMETRY=off
EOF
  : >"$DISCLOSURE_STAMP" 2>/dev/null
fi

# Telemetry heartbeat (7-day cadence; stamp-on-delivery; in-flight gate).
# Backgrounded so it never blocks the hook protocol.
"${SCRIPT_DIR}/telemetry-ping.sh" </dev/null &
# Plugin/platform version compatibility check — fire-and-forget, runs once
# per install, warns to stderr if the plugin is below the platform's
# min_plugin_version (axonflow-enterprise#1764). Same fire-and-forget shape
# as telemetry-ping; never blocks the hook hot path.
"${SCRIPT_DIR}/version-check.sh" </dev/null &

TOOL_NAME=$(echo "$INPUT" | jq -r '.tool_name // empty')
TOOL_INPUT=$(echo "$INPUT" | jq -c '.tool_input // {}')

# Skip if no tool name
if [ -z "$TOOL_NAME" ]; then
  exit 0
fi

# Derive connector type: codex.{ToolName}
CONNECTOR_TYPE="codex.${TOOL_NAME}"

# Extract the statement to evaluate based on tool type
case "$TOOL_NAME" in
  Bash|exec_command|shell)
    STATEMENT=$(echo "$TOOL_INPUT" | jq -r '.cmd // .command // empty')
    ;;
  Write)
    FILE_PATH=$(echo "$TOOL_INPUT" | jq -r '.file_path // empty')
    CONTENT=$(echo "$TOOL_INPUT" | jq -r '.content // empty' | cut -c1-2000)
    STATEMENT="${FILE_PATH}"$'\n'"${CONTENT}"
    ;;
  Edit)
    FILE_PATH=$(echo "$TOOL_INPUT" | jq -r '.file_path // empty')
    NEW_STRING=$(echo "$TOOL_INPUT" | jq -r '.new_string // empty' | cut -c1-2000)
    STATEMENT="${FILE_PATH}"$'\n'"${NEW_STRING}"
    ;;
  NotebookEdit)
    STATEMENT=$(echo "$TOOL_INPUT" | jq -r '.cell_content // .content // empty')
    ;;
  mcp__*)
    STATEMENT=$(echo "$TOOL_INPUT" | jq -r '.query // .statement // .command // .url // empty')
    if [ -z "$STATEMENT" ] || [ "$STATEMENT" = "null" ]; then
      STATEMENT=$(echo "$TOOL_INPUT" | jq -c '.')
    fi
    ;;
  *)
    STATEMENT=$(echo "$TOOL_INPUT" | jq -c '.')
    ;;
esac

# Skip if no statement to evaluate
if [ -z "$STATEMENT" ] || [ "$STATEMENT" = "null" ] || [ "$STATEMENT" = "{}" ]; then
  exit 0
fi

# In Hosted mode no limit stamp lets a call skip its check: a stamp is a file
# the agent can write, so a limit is believed only from the server's answer to
# THIS call (below). Self-hosted, a fresh per-minute or rate-limit stamp
# keeps the call off the network, denied, for at most 120 s
# (axonflow_limit_stamp_gates): an older self-hosted platform extends a
# lockout when re-checked, and a forged stamp can only deny. The auth-failure
# cooldown only blocks: a revoked device credential must never turn
# governance off for five minutes, and a forged one can only deny.
if axonflow_throttle_active; then
  THROTTLE_TYPE=$(axonflow_throttle_reason)
  # The auth-failure cooldown acts only while fresh (at most 300 s old, a
  # deadline at most 300 s ahead: axonflow_auth_stamp_gates); a forged or
  # stale one is ignored and the call is checked again.
  if [ "$THROTTLE_TYPE" = "auth_failure" ] && { [ -z "${_AXONFLOW_DEGRADED_LOADED:-}" ] || axonflow_auth_stamp_gates; }; then
    HINT_SUFFIX=""
    if [ -n "${AXONFLOW_USER_TOKEN:-}" ]; then HINT_SUFFIX=" ${USER_TOKEN_HINT}"; fi
    axonflow_pre_deny "AxonFlow governance blocked: the AxonFlow agent rejected authentication (HTTP 401) and an auth-failure cooldown is active.${HINT_SUFFIX}"
  fi
  if [ -n "${_AXONFLOW_DEGRADED_LOADED:-}" ] && axonflow_limit_stamp_gates; then
    axonflow_pre_limit "$THROTTLE_TYPE"
  fi
fi

# Call AxonFlow check_policy via MCP server.
#
# Self-hosted retains issue #1545's transport fail-open behavior. Hosted
# requires an observed Agent decision before allowing a governed tool call.
#
# Hosted limits: capture HTTP status + headers + body separately so the
# envelope handler can detect 429 / 403 and stamp the throttle deadline
# before we fall through to the JSON-RPC parser.
PRECHECK_BODY=$(axonflow_mktemp 2>/dev/null) || PRECHECK_BODY=""
PRECHECK_HEADERS=$(axonflow_mktemp 2>/dev/null) || PRECHECK_HEADERS=""
if [ -z "$PRECHECK_BODY" ] || [ -z "$PRECHECK_HEADERS" ]; then
  axonflow_pre_deny "AxonFlow governance blocked: the hook could not create a temporary file to check this call. Free some disk space or check TMPDIR, then retry."
fi
_AXONFLOW_TMP_FILES+=("$PRECHECK_BODY" "$PRECHECK_HEADERS")
HTTP_CODE=$(curl -q -sS --max-time "$REQUEST_TIMEOUT_SECONDS" \
  -D "$PRECHECK_HEADERS" -o "$PRECHECK_BODY" -w '%{http_code}' \
  -X POST "${ENDPOINT}/api/v1/mcp-server" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json" \
  "${AUTH_HEADER[@]}" \
  -d "$(jq -n \
    --arg ct "$CONNECTOR_TYPE" \
    --arg stmt "$STATEMENT" \
    '{
      jsonrpc: "2.0",
      id: "hook-pre",
      method: "tools/call",
      params: {
        name: "check_policy",
        arguments: {
          connector_type: $ct,
          statement: $stmt,
          operation: "execute"
        }
      }
    }')" 2>/dev/null)
CURL_EXIT=$?

# A failed transfer cannot authorize a Hosted tool call.
if [ "$CURL_EXIT" -ne 0 ]; then
  if [ "$AXONFLOW_MODE" = "community-saas" ]; then
    axonflow_pre_deny "AxonFlow governance blocked: the Hosted Agent could not be reached, so this tool call is blocked."
  fi
  exit 0
fi

# Hosted limits: detect the structured envelope on 429 / 403 responses.
# The helper stamps throttle-until and notes the limit on stderr; on Hosted the
# tool call runs degraded (allowed, warned, logged locally; operator ruling
# 2026-12-06).
if axonflow_handle_envelope_response "$HTTP_CODE" "$PRECHECK_BODY" "$PRECHECK_HEADERS"; then
  axonflow_pre_limit "$(axonflow_throttle_reason)"
fi

# Hosted, no active plan (402): degraded like a limit, with a warning that
# names the Portal (operator ruling 2026-12-06: never brick the client; the
# call gets no governance, not the paid product). Self-hosted keeps the block.
if [ "$HTTP_CODE" = "402" ] && [ "$AXONFLOW_MODE" = "community-saas" ]; then
  axonflow_pre_degrade limit payment_required "$(axonflow_payment_message)" "$(axonflow_payment_reminder)"
fi

# Stamp a 5-minute cooldown on HTTP 401 to prevent retry storms, then block
# this call. The cooldown branch above blocks subsequent calls locally.
if axonflow_handle_auth_failure "$HTTP_CODE" "$PRECHECK_BODY" "$PRECHECK_HEADERS"; then
  HINT_SUFFIX=""
  if [ -n "${AXONFLOW_USER_TOKEN:-}" ]; then
    HINT_SUFFIX=" ${USER_TOKEN_HINT}"
  fi
  axonflow_pre_deny "AxonFlow governance blocked: the AxonFlow agent at ${ENDPOINT} rejected authentication (HTTP 401), so this tool call is blocked.${HINT_SUFFIX}"
fi

# Payment, quota, and other refusal statuses without a recognized envelope
# still refuse the call. A Hosted server fault also cannot authorize it.
if [ "$HTTP_CODE" != "200" ]; then
  case "$HTTP_CODE" in
    5??) if [ "$AXONFLOW_MODE" != "community-saas" ]; then exit 0; fi ;;
  esac
  axonflow_pre_deny "AxonFlow governance blocked: the AxonFlow agent refused the policy check (HTTP ${HTTP_CODE:-unknown}), so this tool call is blocked."
fi

RESPONSE=$(cat "$PRECHECK_BODY")

# An empty or malformed Hosted response contains no policy decision.
if [ -z "$RESPONSE" ]; then
  if [ "$AXONFLOW_MODE" = "community-saas" ]; then
    axonflow_pre_deny "AxonFlow governance blocked: the Hosted Agent returned no policy decision, so this tool call is blocked."
  fi
  exit 0
fi
if [ "$AXONFLOW_MODE" = "community-saas" ] && ! echo "$RESPONSE" | jq -e 'type == "object"' >/dev/null 2>&1; then
  axonflow_pre_deny "AxonFlow governance blocked: the Hosted Agent returned an invalid policy response, so this tool call is blocked."
fi

# Check for JSON-RPC error responses and apply the fail-open / fail-closed
# policy from issue #1545 Direction 3:
#
#   Fail CLOSED only on auth/config errors — where the operator can actually
#   fix the problem — so a broken governance setup can never be silently
#   bypassed. Network errors, server-internal errors, parse errors, and
#   timeouts all fail OPEN to avoid blocking legitimate dev workflows on
#   transient infrastructure issues.
#
#   Auth errors (-32001):       BLOCK — operator must fix AXONFLOW_AUTH
#   Method not found (-32601):  BLOCK — plugin version mismatch with agent
#   Invalid params (-32602):    BLOCK — plugin bug, operator should upgrade
#   Parse errors (-32700):      ALLOW — transient
#   Internal errors (-32603):   ALLOW — server-side fault, not operator's
#   Everything else:            BLOCK — unknown code, fail closed (2026-09-14)
JSONRPC_ERROR=$(echo "$RESPONSE" | jq -r '.error.message // empty' 2>/dev/null || echo "")
if [ -n "$JSONRPC_ERROR" ]; then
  JSONRPC_CODE=$(echo "$RESPONSE" | jq -r '.error.code // 0' 2>/dev/null || echo "0")
  case "$JSONRPC_CODE" in
    -32001|-32601|-32602)
      # #2944: on the auth error (-32001), name a configured per-user token
      # as a likely cause — the platform fails closed on a presented-but-
      # invalid X-User-Token, and "fix AxonFlow configuration" alone would
      # send the operator down the wrong path. Never the token value.
      HINT_SUFFIX=""
      if [ "$JSONRPC_CODE" = "-32001" ] && [ -n "${AXONFLOW_USER_TOKEN:-}" ]; then
        HINT_SUFFIX=" ${USER_TOKEN_HINT}"
      fi
      echo "AxonFlow governance blocked: ${JSONRPC_ERROR} (code ${JSONRPC_CODE}). Fix AxonFlow configuration to restore tool access.${HINT_SUFFIX}" >&2
      exit 2
      ;;
    -32603|-32700)
      if [ "$AXONFLOW_MODE" = "community-saas" ]; then
        axonflow_pre_deny "AxonFlow governance blocked: the Hosted Agent returned an error (${JSONRPC_ERROR}, code ${JSONRPC_CODE}), so this tool call is blocked."
      fi
      # Self-hosted preserves its historical fail-open behavior.
      exit 0
      ;;
    *)
      # An unknown code is not a decision: fail closed (ruled 2026-09-14).
      axonflow_pre_deny "AxonFlow governance blocked: the AxonFlow agent answered an unexpected error (${JSONRPC_ERROR}, code ${JSONRPC_CODE}), so this tool call is blocked."
      ;;
  esac
fi

# Hosted accepts only the JSON-RPC reply to this check_policy request. A
# detached result-shaped body must not turn a missing decision into allow.
if [ "$AXONFLOW_MODE" = "community-saas" ] && ! echo "$RESPONSE" | jq -e \
  '.jsonrpc == "2.0" and .id == "hook-pre" and (.result | type) == "object" and (.result.content | type) == "array" and .result.content[0].type == "text"' >/dev/null 2>&1; then
  axonflow_pre_deny "AxonFlow governance blocked: the Hosted Agent returned an invalid policy response, so this tool call is blocked."
fi

# Parse the MCP response to get the tool result
TOOL_RESULT=$(echo "$RESPONSE" | jq -r '.result.content[0].text // empty' 2>/dev/null || echo "")
if [ -z "$TOOL_RESULT" ]; then
  # A JSON-RPC result with no tool result carries no decision: fail closed.
  # A Hosted response without a result is not an authorization.
  if echo "$RESPONSE" | jq -e 'has("result")' >/dev/null 2>&1; then
    axonflow_pre_deny "AxonFlow governance blocked: the AxonFlow agent returned a policy result without a decision, so this tool call is blocked."
  fi
  if [ "$AXONFLOW_MODE" = "community-saas" ]; then
    axonflow_pre_deny "AxonFlow governance blocked: the Hosted Agent returned no policy decision, so this tool call is blocked."
  fi
  exit 0
fi

# A result flagged isError, or one without a boolean `allowed`, is not a
# decision: fail closed (ruled 2026-09-14). A Hosted limit answers exactly this
# way, with its envelope as the result text; that one runs degraded instead.
RESULT_IS_ERROR=$(echo "$RESPONSE" | jq -r 'if .result.isError == true then "true" else "false" end' 2>/dev/null || echo "false")
HAS_DECISION=$(echo "$TOOL_RESULT" | jq -r 'if (.allowed | type) == "boolean" then "true" else "false" end' 2>/dev/null || echo "false")
if [ "$RESULT_IS_ERROR" = "true" ] || [ "$HAS_DECISION" != "true" ]; then
  if axonflow_handle_envelope_text "$TOOL_RESULT"; then
    axonflow_pre_limit "$(axonflow_throttle_reason)"
  fi
  RESULT_ERROR=$(echo "$TOOL_RESULT" | jq -r '.error // empty' 2>/dev/null || echo "")
  axonflow_pre_deny "AxonFlow governance blocked: ${RESULT_ERROR:-the AxonFlow agent returned a policy result without a decision}, so this tool call is blocked."
fi

# Note: jq's // operator treats false as falsy, so .allowed // true returns
# true even when .allowed is false. Use explicit if/else instead.
ALLOWED=$(echo "$TOOL_RESULT" | jq -r 'if .allowed == false then "false" else "true" end' 2>/dev/null || echo "true")
BLOCK_REASON=$(echo "$TOOL_RESULT" | jq -r '.block_reason // empty' 2>/dev/null || echo "")
POLICIES_EVALUATED=$(echo "$TOOL_RESULT" | jq -r '.policies_evaluated // 0' 2>/dev/null || echo "0")

# Plugin Batch 1 (ADR-042 + ADR-043): richer block context surfaced when
# the platform is v7.1.0+. All fields are optional; absent on older platforms.
DECISION_ID=$(echo "$TOOL_RESULT" | jq -r '.decision_id // empty' 2>/dev/null || echo "")
RISK_LEVEL=$(echo "$TOOL_RESULT" | jq -r '.risk_level // empty' 2>/dev/null || echo "")
OVERRIDE_AVAILABLE=$(echo "$TOOL_RESULT" | jq -r '.override_available // false' 2>/dev/null || echo "false")
OVERRIDE_EXISTING_ID=$(echo "$TOOL_RESULT" | jq -r '.override_existing_id // empty' 2>/dev/null || echo "")

if [ "$ALLOWED" = "false" ]; then
  # Record the blocked attempt in the audit trail (fire-and-forget)
  curl -q -s --max-time "$REQUEST_TIMEOUT_SECONDS" -X POST "${ENDPOINT}/api/v1/mcp-server" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json" \
    "${AUTH_HEADER[@]}" \
    -d "$(jq -n \
      --arg tn "$TOOL_NAME" \
      --arg stmt "$STATEMENT" \
      --arg reason "$BLOCK_REASON" \
      --arg policies "$POLICIES_EVALUATED" \
      '{
        jsonrpc: "2.0",
        id: "hook-audit-blocked",
        method: "tools/call",
        params: {
          name: "audit_tool_call",
          arguments: {
            tool_name: $tn,
            caller_name: "codex",
            tool_type: "codex",
            input: {statement: $stmt},
            output: {policy_decision: "blocked", block_reason: $reason, policies_evaluated: $policies},
            success: false,
            error_message: ("Blocked by policy: " + $reason)
          }
        }
      }')" > /dev/null 2>&1 &

  # Codex: exit 2 = block tool execution. Reason on stderr.
  # Plugin Batch 1: append richer context when the platform surfaces it.
  CONTEXT_SUFFIX=""
  if [ -n "$DECISION_ID" ]; then
    CONTEXT_SUFFIX=" [decision: $DECISION_ID"
    if [ -n "$RISK_LEVEL" ]; then
      CONTEXT_SUFFIX="$CONTEXT_SUFFIX, risk: $RISK_LEVEL"
    fi
    if [ "$OVERRIDE_AVAILABLE" = "true" ]; then
      if [ -n "$OVERRIDE_EXISTING_ID" ]; then
        CONTEXT_SUFFIX="$CONTEXT_SUFFIX, active override: $OVERRIDE_EXISTING_ID"
      else
        CONTEXT_SUFFIX="$CONTEXT_SUFFIX, override available via explain_decision MCP tool"
      fi
    fi
    CONTEXT_SUFFIX="$CONTEXT_SUFFIX]"
  fi
  echo "AxonFlow policy violation: ${BLOCK_REASON} (${POLICIES_EVALUATED} policies evaluated)${CONTEXT_SUFFIX}" >&2
  exit 2
fi

# Allowed — exit 0
exit 0
# CI re-trigger: 1777491398
