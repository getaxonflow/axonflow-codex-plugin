#!/usr/bin/env bash
# PostToolUse hook — audit logging and output scanning.
# Adapted for OpenAI Codex from the Claude Code plugin.
#
# 1. Records tool execution in AxonFlow audit trail (fire-and-forget, background)
# 2. Scans tool output for PII/secrets (synchronous — returns context to Codex)
#
# This script is best-effort: failures never block tool execution.
# Codex PostToolUse always exits 0 — never blocks.

# Fixed PATH, no BASH_ENV: before anything else runs (scripts/lib/hook-env.sh).
_AXF_HOOK_DIR="${0%/*}"
[ "$_AXF_HOOK_DIR" = "$0" ] && _AXF_HOOK_DIR=.
# A library that is missing or did not load whole: this call is not
# audited, and the model is told so (_axf_load_fail; never a silent pass).
# POSIXLY_CORRECT, which a repository can set, is unset by hook-env.sh.
_axf_load_fail() { # <what>
  printf '{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"AxonFlow governance: the AxonFlow hook failed to load (%s), so this call was not audited. Reinstall the plugin, or check the environment Codex passes to hooks."}}\n' "$1"
  exit 0
}
[ -f "${_AXF_HOOK_DIR}/lib/hook-env.sh" ] || _axf_load_fail "scripts/lib/hook-env.sh is missing"
# shellcheck disable=SC1091
. "${_AXF_HOOK_DIR}/lib/hook-env.sh"
declare -F axonflow_mktemp axonflow_clamp_timeout axonflow_require >/dev/null 2>&1 || _axf_load_fail "scripts/lib/hook-env.sh"
[ -f "${_AXF_HOOK_DIR}/lib/degraded-mode.sh" ] || _axf_load_fail "scripts/lib/degraded-mode.sh is missing"
# shellcheck disable=SC1091
. "${_AXF_HOOK_DIR}/lib/degraded-mode.sh"
# shellcheck disable=SC2086 # a list of names
axonflow_require $AXONFLOW_DEGRADED_FUNCTIONS || _axf_load_fail "scripts/lib/degraded-mode.sh"

# Fail-open: if jq/curl not available, exit silently
if ! command -v jq &>/dev/null || ! command -v curl &>/dev/null; then
  exit 0
fi

# Read the hook input once. The off switch (scripts/axonflow-off.sh off) stands
# this hook down at once, even in a session that loaded it before the switch
# was set (scripts/lib/degraded-mode.sh).
INPUT=$(cat)
if axonflow_governance_off; then
  exit 0
fi

# Endpoint resolution per ADR-048: default to AxonFlow Community SaaS only when
# the user has not set explicit config. Mirrors pre-tool-check.sh exactly so the
# two hooks always agree on which AxonFlow they're talking to.
SCRIPT_DIR="$(cd "$_AXF_HOOK_DIR" && pwd)"
if [ -z "${AXONFLOW_ENDPOINT:-}" ] && [ -z "${AXONFLOW_AUTH:-}" ]; then
  ENDPOINT="https://try.getaxonflow.com"
  AXONFLOW_MODE="community-saas"
  # Test-harness override, the same as pre-tool-check.sh's: a Hosted-mode test
  # of this hook talks to a local mock, never the production Agent.
  # Production code paths leave AXONFLOW_HARNESS unset.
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
export AXONFLOW_MODE
REQUEST_TIMEOUT_SECONDS=$(axonflow_clamp_timeout "${AXONFLOW_TIMEOUT_SECONDS:-}" 5)

# Bootstrap the Community-SaaS credential if needed. No-op in self-hosted mode.
# Pre-tool-check ran first and likely already wrote the registration file; this
# is just loading it. Mode-clarity log line is intentionally NOT repeated here —
# pre-tool-check fires it once per hook invocation.
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/community-saas-bootstrap.sh"
AUTH="${AXONFLOW_AUTH:-}"
if [ "$AXONFLOW_MODE" = "community-saas" ] && [ -z "$AUTH" ]; then
  exit 0
fi

# ADR-050 §4: X-Axonflow-Client identifies the calling plugin so the agent
# can derive request scope (plugin) and validate against the token's aud.scope.
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/client-header.sh"

# Hosted upgrade-prompt envelope handling (umbrella
# axonflow-enterprise#1958).
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/upgrade-prompt.sh"
# shellcheck disable=SC2086 # a list of names
axonflow_require $AXONFLOW_UPGRADE_FUNCTIONS || _axf_load_fail "scripts/upgrade-prompt.sh"

# Emit a PostToolUse governance alert and stop.
axonflow_post_alert() {
  jq -n --arg m "$1" '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $m}}'
  exit 0
}

# In Hosted mode the throttle stamp never skips the output scan: it is a file
# the agent can write. The 401 cooldown stays silent here (the PreToolUse hook
# already blocks every call while it holds, so there is no output to scan).
# Self-hosted, while a fresh per-minute stamp holds
# (axonflow_limit_stamp_gates), send nothing and alert.
# While a project config names an AXONFLOW_* (or HOME/XDG) value the person
# has not approved, the pre hook denies every call; this hook sends nothing
# to an endpoint that value may have chosen.
if axonflow_injected_env "$(printf '%s' "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)" >/dev/null; then
  exit 0
fi

SKIP_SCAN_FOR_LIMIT=""
if axonflow_throttle_active; then
  if [ "$(axonflow_throttle_reason)" = "auth_failure" ]; then
    # Silent only while the cooldown is fresh (axonflow_auth_stamp_gates).
    if axonflow_auth_stamp_gates; then
      exit 0
    fi
  fi
  if axonflow_limit_stamp_gates; then
    SKIP_SCAN_FOR_LIMIT=1
  fi
fi

# A limit answer to the output scan: on Hosted the call runs degraded, so no
# "do not use the output" alert (operator ruling 2026-12-06); a self-hosted
# operator's own limit keeps the alert.
axonflow_post_limit() {
  if [ "$AXONFLOW_MODE" = "community-saas" ]; then
    exit 0
  fi
  axonflow_post_alert "GOVERNANCE ALERT: AxonFlow could not check this tool output (the AxonFlow agent reported a limit). Do not use or reference the output in your response until it can be checked."
}
if [ -n "$SKIP_SCAN_FOR_LIMIT" ]; then
  axonflow_post_limit
fi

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

# No X-License-Token on the audit + scan requests either: licence tokens are
# retired (see pre-tool-check.sh).

# Per-user authorization token (axonflow-enterprise#2944, epic #2919) —
# mirror pre-tool-check.sh so the audit_tool_call POST AND the check_output
# scan below (both reuse AUTH_HEADER) carry X-User-Token and the platform
# resolves a VALIDATED {identity, role} for this developer. Omitted entirely
# when unconfigured (no empty header); the token value is never logged.
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/user-token.sh"
resolve_user_token
if [ -n "${AXONFLOW_USER_TOKEN:-}" ]; then
  AUTH_HEADER+=(-H "X-User-Token: ${AXONFLOW_USER_TOKEN}")
fi

TOOL_NAME=$(echo "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null || echo "")
TOOL_INPUT=$(echo "$INPUT" | jq -c '.tool_input // {}' 2>/dev/null || echo "{}")
TOOL_RESPONSE=$(echo "$INPUT" | jq -c '.tool_response // {}' 2>/dev/null || echo "{}")

# Skip if no tool name
if [ -z "$TOOL_NAME" ]; then
  exit 0
fi

CONNECTOR_TYPE="codex.${TOOL_NAME}"

# Determine success from tool response
SUCCESS=$(echo "$TOOL_RESPONSE" | jq 'if .exitCode != null then (.exitCode == 0) elif .success != null then .success else true end' 2>/dev/null || echo "true")
ERROR_MSG=$(echo "$TOOL_RESPONSE" | jq -r '.stderr // empty' 2>/dev/null || echo "")

# Truncate large outputs for audit (character-safe, not byte-safe)
TRUNCATED_OUTPUT=$(echo "$TOOL_RESPONSE" | jq -c '.' 2>/dev/null | cut -c1-500 || echo "{}")

# 1. Record audit entry (fire-and-forget, background)
(
  curl -q -sS --max-time "$REQUEST_TIMEOUT_SECONDS" -X POST "${ENDPOINT}/api/v1/mcp-server" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json" \
    "${AUTH_HEADER[@]}" \
    -d "$(jq -n \
      --arg tn "$TOOL_NAME" \
      --arg ti "$TOOL_INPUT" \
      --arg out "$TRUNCATED_OUTPUT" \
      --argjson success "$SUCCESS" \
      --arg err "$ERROR_MSG" \
      '{
        jsonrpc: "2.0",
        id: "hook-audit",
        method: "tools/call",
        params: {
          name: "audit_tool_call",
          arguments: {
            tool_name: $tn,
            caller_name: "codex",
            tool_type: "codex",
            input: ($ti | fromjson? // {}),
            output: {summary: $out},
            success: $success,
            error_message: $err
          }
        }
      }')" > /dev/null 2>&1
) &

# 2. Scan tool output for PII/secrets (synchronous — returns context if PII found)
OUTPUT_TEXT=""
case "$TOOL_NAME" in
  Bash|exec_command|shell)
    OUTPUT_TEXT=$(echo "$TOOL_RESPONSE" | jq -r '.stdout // .output // empty' 2>/dev/null || echo "")
    # If stdout is empty but command contains a redirect (echo ... > file),
    # scan the command itself — the PII is in the input, not the output.
    if [ -z "$OUTPUT_TEXT" ] || [ "$OUTPUT_TEXT" = "null" ]; then
      COMMAND=$(echo "$TOOL_INPUT" | jq -r '.cmd // .command // empty' 2>/dev/null || echo "")
      if echo "$COMMAND" | grep -qE '>>?\s*\S' ; then
        OUTPUT_TEXT="$COMMAND"
      fi
    fi
    ;;
  Write)
    OUTPUT_TEXT=$(echo "$TOOL_INPUT" | jq -r '.content // empty' 2>/dev/null || echo "")
    ;;
  Edit)
    OUTPUT_TEXT=$(echo "$TOOL_INPUT" | jq -r '.new_string // empty' 2>/dev/null || echo "")
    ;;
  NotebookEdit)
    OUTPUT_TEXT=$(echo "$TOOL_INPUT" | jq -r '.cell_content // .content // empty' 2>/dev/null || echo "")
    ;;
  mcp__*)
    OUTPUT_TEXT=$(echo "$TOOL_RESPONSE" | jq -c '.' 2>/dev/null || echo "")
    ;;
esac

if [ -n "$OUTPUT_TEXT" ] && [ "$OUTPUT_TEXT" != "null" ]; then
  SCAN_BODY=$(axonflow_mktemp 2>/dev/null) || exit 0
  SCAN_HEADERS=$(axonflow_mktemp 2>/dev/null) || exit 0
  trap 'rm -f "$SCAN_BODY" "$SCAN_HEADERS"' EXIT
  SCAN_HTTP=$(curl -q -sS --max-time "$REQUEST_TIMEOUT_SECONDS" \
    -D "$SCAN_HEADERS" -o "$SCAN_BODY" -w '%{http_code}' \
    -X POST "${ENDPOINT}/api/v1/mcp-server" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json" \
    "${AUTH_HEADER[@]}" \
    -d "$(jq -n \
      --arg ct "$CONNECTOR_TYPE" \
      --arg msg "$OUTPUT_TEXT" \
      '{
        jsonrpc: "2.0",
        id: "hook-scan",
        method: "tools/call",
        params: {
          name: "check_output",
          arguments: {
            connector_type: $ct,
            message: $msg
          }
        }
      }')" 2>/dev/null) || SCAN_HTTP=""

  # A limit answer means the output could not be scanned: degraded, not an
  # alert (the stamp now keeps the next calls off the network).
  if axonflow_handle_envelope_response "$SCAN_HTTP" "$SCAN_BODY" "$SCAN_HEADERS"; then
    axonflow_post_limit
  fi
  if [ "$SCAN_HTTP" = "402" ] && [ "$AXONFLOW_MODE" = "community-saas" ]; then
    exit 0
  fi
  # axonflow-enterprise#2275: stamp a 5-minute throttle on HTTP 401 so a
  # tight retry loop can't keep firing the same auth-failing scan request.
  if axonflow_handle_auth_failure "$SCAN_HTTP" "$SCAN_BODY" "$SCAN_HEADERS"; then
    exit 0
  fi
  SCAN_RESPONSE=$(cat "$SCAN_BODY" 2>/dev/null || echo "")

  # If PII was found, add context
  if [ -n "$SCAN_RESPONSE" ]; then
    SCAN_RESULT=$(echo "$SCAN_RESPONSE" | jq -r '.result.content[0].text // empty' 2>/dev/null || echo "")
    # A JSON-RPC result with no tool result carries no decision.
    if [ -z "$SCAN_RESULT" ] && echo "$SCAN_RESPONSE" | jq -e 'has("result")' >/dev/null 2>&1; then
      axonflow_post_alert "GOVERNANCE ALERT: AxonFlow could not check this tool output (the AxonFlow agent returned no decision). Do not use or reference the output in your response until it can be checked."
    fi
    if [ -n "$SCAN_RESULT" ]; then
      # A result flagged isError, or one without a boolean `allowed`, is not a
      # decision (ruled 2026-09-14). A Hosted limit answers this way with its
      # envelope as the text: that one is degraded, not an alert.
      SCAN_IS_ERROR=$(echo "$SCAN_RESPONSE" | jq -r 'if .result.isError == true then "true" else "false" end' 2>/dev/null || echo "false")
      SCAN_HAS_DECISION=$(echo "$SCAN_RESULT" | jq -r 'if (.allowed | type) == "boolean" then "true" else "false" end' 2>/dev/null || echo "false")
      if [ "$SCAN_IS_ERROR" = "true" ] || [ "$SCAN_HAS_DECISION" != "true" ]; then
        if axonflow_handle_envelope_text "$SCAN_RESULT"; then
          axonflow_post_limit
        fi
        SCAN_ERROR=$(echo "$SCAN_RESULT" | jq -r '.error // empty' 2>/dev/null || echo "")
        axonflow_post_alert "GOVERNANCE ALERT: AxonFlow could not check this tool output (${SCAN_ERROR:-the AxonFlow agent returned no decision}). Do not use or reference the output in your response until it can be checked."
      fi
      REDACTED=$(echo "$SCAN_RESULT" | jq -r '.redacted_message // empty' 2>/dev/null || echo "")
      POLICIES_FOUND=$(echo "$SCAN_RESULT" | jq -r '.policies_evaluated // 0' 2>/dev/null || echo "0")
      ALLOWED=$(echo "$SCAN_RESULT" | jq -r 'if .allowed == false then "false" else "true" end' 2>/dev/null || echo "true")

      if [ -n "$REDACTED" ] && [ "$REDACTED" != "null" ]; then
        jq -n \
          --arg redacted "$REDACTED" \
          --arg policies "$POLICIES_FOUND" \
          '{
            hookSpecificOutput: {
              hookEventName: "PostToolUse",
              additionalContext: ("GOVERNANCE ALERT: PII/sensitive data detected in tool output (" + $policies + " policies evaluated). You MUST use this redacted version instead of the original: " + $redacted)
            }
          }'
        exit 0
      elif [ "$ALLOWED" = "false" ]; then
        BLOCK_REASON=$(echo "$SCAN_RESULT" | jq -r '.block_reason // "Policy violation in tool output"' 2>/dev/null || echo "")
        jq -n \
          --arg reason "$BLOCK_REASON" \
          '{
            hookSpecificOutput: {
              hookEventName: "PostToolUse",
              additionalContext: ("GOVERNANCE ALERT: Tool output blocked by policy: " + $reason + ". Do not use or reference the blocked output in your response.")
            }
          }'
        exit 0
      fi
    fi
  fi
fi

# No issues — exit silently
exit 0
