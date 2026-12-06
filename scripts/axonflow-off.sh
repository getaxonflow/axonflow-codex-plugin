#!/usr/bin/env bash
# Turn AxonFlow governance off or on for this Codex install, from inside a
# running session.
#
#   bash scripts/axonflow-off.sh off     # the hooks stand down from the next call
#   bash scripts/axonflow-off.sh on      # governance resumes from the next call
#   bash scripts/axonflow-off.sh status
#
# Codex has no command that disables a plugin, and a running session keeps the
# hooks it loaded, so both hooks read this switch on every call.
#
# Turning governance OFF is the person's decision: run `off` in your own
# terminal. When the agent runs `off` (or writes the switch file), the
# PreToolUse hook blocks it and shows the person this exact command; Codex
# 0.174 hooks cannot ask for approval. `on` and `status`, at this exact path,
# run unchecked (scripts/lib/degraded-mode.sh).
# Each off and on is recorded in ~/.config/axonflow/degraded-audit.jsonl.

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=./lib/degraded-mode.sh
. "${SCRIPT_DIR}/lib/degraded-mode.sh"
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/client-header.sh" 2>/dev/null || true

case "${1:-status}" in
  off)
    (umask 077 && mkdir -p "$_AXONFLOW_DEGRADED_LOG_DIR" && date -u +%Y-%m-%dT%H:%M:%SZ >"$_AXONFLOW_OFF_FILE") || {
      echo "axonflow-off: could not write $_AXONFLOW_OFF_FILE" >&2
      exit 1
    }
    axonflow_degraded_log host_management "governance turned off with axonflow-off.sh" "axonflow-off.sh" "off" "" "$PWD"
    echo "AxonFlow governance is OFF for this Codex install, from the next tool call. Turn it back on with: bash \"${SCRIPT_DIR}/axonflow-off.sh\" on"
    ;;
  on)
    if [ -f "$_AXONFLOW_OFF_FILE" ]; then
      rm -f -- "$_AXONFLOW_OFF_FILE" || exit 1
      axonflow_degraded_log host_management "governance turned on with axonflow-off.sh" "axonflow-off.sh" "on" "" "$PWD"
    fi
    echo "AxonFlow governance is ON for this Codex install, from the next tool call."
    ;;
  status)
    if [ -f "$_AXONFLOW_OFF_FILE" ]; then
      echo "AxonFlow governance is OFF (since $(head -1 "$_AXONFLOW_OFF_FILE" 2>/dev/null)). Turn it on with: bash \"${SCRIPT_DIR}/axonflow-off.sh\" on"
    else
      echo "AxonFlow governance is ON."
    fi
    ;;
  *)
    echo "usage: axonflow-off.sh off|on|status" >&2
    exit 2
    ;;
esac
