#!/usr/bin/env bash
# SessionStart hook (Codex): say up front when AxonFlow governance is degraded,
# so a new session never starts silently ungoverned. No network call is made.
# Codex's session-start.command.output carries systemMessage and
# hookSpecificOutput.additionalContext, as Claude Code's does.
#   - Hosted mode with no linked credential: the unlinked warning, with the
#     exact link command;
#   (a Hosted request limit is announced by the first tool call that meets it).
# The session is marked as warned, so the first tool call does not repeat it
# (scripts/lib/degraded-mode.sh). Prints nothing when governance is normal.

# Fixed PATH, no BASH_ENV: before anything else runs (scripts/lib/hook-env.sh).
_AXF_HOOK_DIR="${0%/*}"
[ "$_AXF_HOOK_DIR" = "$0" ] && _AXF_HOOK_DIR=.
# A library that is missing or did not load whole: the session is told that
# every tool call will be blocked (the pre hook denies), never silence.
# POSIXLY_CORRECT, which a repository can set, is unset by hook-env.sh.
_axf_load_fail() { # <what>
  printf '{"systemMessage":"AxonFlow: the hook failed to load (%s); every tool call is blocked until that is fixed. Reinstall the plugin, or check the environment Codex passes to hooks.","hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"AxonFlow: the hook failed to load (%s); tool calls are blocked."}}\n' "$1" "$1"
  exit 0
}
[ -f "${_AXF_HOOK_DIR}/lib/hook-env.sh" ] || _axf_load_fail "scripts/lib/hook-env.sh is missing"
# shellcheck disable=SC1091
. "${_AXF_HOOK_DIR}/lib/hook-env.sh"
declare -F axonflow_mktemp axonflow_require >/dev/null 2>&1 || _axf_load_fail "scripts/lib/hook-env.sh"

command -v jq >/dev/null 2>&1 || exit 0
SCRIPT_DIR="$(cd "$_AXF_HOOK_DIR" && pwd)"
[ -f "${SCRIPT_DIR}/lib/degraded-mode.sh" ] || _axf_load_fail "scripts/lib/degraded-mode.sh is missing"
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/lib/degraded-mode.sh"
# shellcheck disable=SC2086 # a list of names
axonflow_require $AXONFLOW_DEGRADED_FUNCTIONS || _axf_load_fail "scripts/lib/degraded-mode.sh"

INPUT=$(cat)
SID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null | tr -d '\r\n')
if axonflow_governance_off; then
  exit 0
fi

# Mode resolution mirrors pre-tool-check.sh: no endpoint and no auth means
# Hosted; the Hosted origins are Hosted whatever else is set.
mode="self-hosted"
if [ -z "${AXONFLOW_ENDPOINT:-}" ] && [ -z "${AXONFLOW_AUTH:-}" ]; then
  mode="community-saas"
fi
case "${AXONFLOW_ENDPOINT:-}" in
  https://try.getaxonflow.com|https://try.getaxonflow.com/|https://try-staging.getaxonflow.com|https://try-staging.getaxonflow.com/) mode="community-saas" ;;
esac
AXONFLOW_MODE="$mode"
export AXONFLOW_MODE

emit() {
  jq -cn --arg m "$1" '{systemMessage: $m, hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $m}}'
}

if [ "$mode" = "community-saas" ] && [ -z "${AXONFLOW_AUTH:-}" ]; then
  # shellcheck disable=SC1091
  . "${SCRIPT_DIR}/community-saas-bootstrap.sh" 2>/dev/null
  if [ -z "${AXONFLOW_AUTH:-}" ]; then
    axonflow_degraded_mark_shown unlinked "$SID"
    emit "$(axonflow_unlinked_message)"
    exit 0
  fi
fi
# (AXONFLOW_MODE, not $mode: the bootstrap reuses that name for a file mode.)
if [ "$AXONFLOW_MODE" = "community-saas" ] && [ -n "${AXONFLOW_AUTH:-}" ]; then
  # Started linked: mark the session, so a credential that goes missing later
  # blocks instead of degrading (axonflow_session_was_linked).
  axonflow_mark_linked_session "$SID"
  axonflow_mark_linked_install
  axonflow_prune_linked_sessions
fi

# A request limit is announced by the first tool call, from the server's own
# answer: the throttle stamp is a file the agent can write, so it decides
# nothing here either.
exit 0
