#!/usr/bin/env bash
# AxonFlow credential recovery — Codex plugin surface.
#
# Two sub-flows for the V1 launch (mirrors the platform endpoints shipped
# in axonflow-enterprise PR #1850):
#
#   request   – prompt for email, POST /api/v1/recover, agent emails a
#               magic link with a one-time hex token.
#   verify    – prompt for the pasted token, POST /api/v1/recover/verify,
#               agent returns { tenant_id, secret, secret_prefix,
#               expires_at, endpoint, email, note }. We persist the new
#               credentials atomically into ~/.codex/axonflow.toml.
#   status    – render current local config (used by the tier-status
#               skill and the runtime tests).
#   apply-token – retired. It installed a licence token for a paid plugin
#                 tier that no longer exists; it now explains that and
#                 writes nothing.
#
# Codex doesn't have a first-class "slash command" plugin surface yet, so
# the surface this script gets is: invoked from a skill (Codex calls
# bash scripts via exec_command), invoked manually by users from a
# terminal, and invoked programmatically by the runtime-e2e tests. All
# three paths share this one script, by design — there is one source of
# truth for "what the recovery flow does" and the runtime test exercises
# the same code the user does.
#
# Non-interactive mode for automation / runtime-e2e tests:
#   AXONFLOW_RECOVER_EMAIL=<addr>         skip the prompt for `request`
#   AXONFLOW_RECOVER_TOKEN=<hex>          skip the prompt for `verify`
#
# Endpoint resolution mirrors pre-tool-check.sh (ADR-048):
#   AXONFLOW_ENDPOINT set → that. else AXONFLOW_AUTH set → localhost. else
#   try.getaxonflow.com (community-saas; the recovery flow only makes
#   sense against an endpoint that has actually issued the user a token,
#   so community-saas is the realistic default).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=./lib/codex-config.sh
. "${SCRIPT_DIR}/lib/codex-config.sh"

# Endpoint resolution mirrors pre-tool-check.sh (ADR-048):
#   - AXONFLOW_ENDPOINT explicitly set → use it (self-hosted or remote).
#   - else AXONFLOW_AUTH set (self-hosted with creds, no explicit endpoint)
#     → default to localhost:8080.
#   - else → community-saas (try.getaxonflow.com).
ENDPOINT_DEFAULT="https://try.getaxonflow.com"
if [ -n "${AXONFLOW_ENDPOINT:-}" ]; then
  ENDPOINT="$AXONFLOW_ENDPOINT"
elif [ -n "${AXONFLOW_AUTH:-}" ]; then
  ENDPOINT="http://localhost:8080"
else
  ENDPOINT="$ENDPOINT_DEFAULT"
fi
TIMEOUT="${AXONFLOW_TIMEOUT_SECONDS:-15}"

err() {
  printf 'axonflow recover: %s\n' "$*" >&2
}

usage() {
  cat <<'EOF'
Usage: scripts/recover.sh <subcommand>

Subcommands:
  request        Send a magic link to the email bound to your tenant.
                 Set AXONFLOW_RECOVER_EMAIL=<addr> to skip the prompt.
  verify         Paste the hex token from the magic link to recover
                 credentials. Set AXONFLOW_RECOVER_TOKEN=<hex> to skip.
  status         Print current AxonFlow local config.

Endpoint:        $AXONFLOW_ENDPOINT (default: https://try.getaxonflow.com)
Config file:     ~/.codex/axonflow.toml
EOF
}

require_curl() {
  command -v curl >/dev/null 2>&1 || {
    err "curl is required."
    exit 2
  }
  command -v jq >/dev/null 2>&1 || {
    err "jq is required."
    exit 2
  }
}

cmd_request() {
  require_curl
  local email="${AXONFLOW_RECOVER_EMAIL:-}"
  if [ -z "$email" ]; then
    if [ ! -t 0 ]; then
      err "no AXONFLOW_RECOVER_EMAIL and stdin is not a TTY — cannot prompt."
      exit 2
    fi
    printf 'Email bound to your AxonFlow tenant: ' >&2
    IFS= read -r email
  fi
  if [ -z "$email" ]; then
    err "email is required."
    exit 2
  fi

  # POST /api/v1/recover always returns 202 (anti-enumeration: agent does
  # not signal whether the email is registered). The user is told to
  # check inbox regardless.
  # ADR-050 §4: identify ourselves to the agent so it can derive request scope.
  # shellcheck disable=SC1091
  local SCRIPT_DIR="${SCRIPT_DIR:-$(cd "$(dirname "$0")" && pwd)}"
  . "${SCRIPT_DIR}/client-header.sh"
  local body http_code
  body=$(curl -q -sS --max-time "$TIMEOUT" -X POST "$ENDPOINT/api/v1/recover" \
    -H "Content-Type: application/json" \
    -H "X-Axonflow-Client: ${AXONFLOW_CLIENT_HEADER}" \
    -d "$(jq -n --arg e "$email" '{email:$e}')" \
    -w '\n%{http_code}' 2>/dev/null) || {
    err "network call to $ENDPOINT/api/v1/recover failed."
    exit 1
  }
  http_code=$(printf '%s' "$body" | tail -n 1)
  if [ "$http_code" != "202" ]; then
    err "expected 202 from /api/v1/recover, got $http_code"
    printf '%s\n' "$body" | sed '$d' >&2
    exit 1
  fi
  cat <<EOF
Magic link requested for $email at $ENDPOINT.

If the email is registered, you'll receive a message with a confirmation
link. Open the link, click Confirm, and copy the hex token shown on the
confirmation page. Then run:

  scripts/recover.sh verify

to paste the token and persist new credentials in ~/.codex/axonflow.toml.

Tokens expire — verify within the window stated in the email.
EOF
}

cmd_verify() {
  require_curl
  local token="${AXONFLOW_RECOVER_TOKEN:-}"
  if [ -z "$token" ]; then
    if [ ! -t 0 ]; then
      err "no AXONFLOW_RECOVER_TOKEN and stdin is not a TTY — cannot prompt."
      exit 2
    fi
    printf 'Paste the recovery token from the magic link: ' >&2
    IFS= read -r token
  fi
  if [ -z "$token" ]; then
    err "token is required."
    exit 2
  fi
  # Defense-in-depth: tokens issued by the agent are URL-safe hex; refuse
  # an obvious paste-mistake before sending it on the wire.
  case "$token" in
    *' '*|*$'\t'*|*$'\n'*)
      err "token contains whitespace — re-paste with no surrounding chars."
      exit 2
      ;;
  esac

  # ADR-050 §4: identify ourselves to the agent so it can derive request scope.
  # shellcheck disable=SC1091
  local SCRIPT_DIR="${SCRIPT_DIR:-$(cd "$(dirname "$0")" && pwd)}"
  . "${SCRIPT_DIR}/client-header.sh"
  local body http_code
  body=$(curl -q -sS --max-time "$TIMEOUT" -X POST "$ENDPOINT/api/v1/recover/verify" \
    -H "Content-Type: application/json" \
    -H "X-Axonflow-Client: ${AXONFLOW_CLIENT_HEADER}" \
    -d "$(jq -n --arg t "$token" '{token:$t}')" \
    -w '\n%{http_code}' 2>/dev/null) || {
    err "network call to $ENDPOINT/api/v1/recover/verify failed."
    exit 1
  }
  http_code=$(printf '%s' "$body" | tail -n 1)
  local payload
  payload=$(printf '%s' "$body" | sed '$d')
  if [ "$http_code" != "200" ]; then
    err "verify failed with HTTP $http_code"
    printf '%s\n' "$payload" >&2
    exit 1
  fi

  local tenant_id secret endpoint email expires_at note
  tenant_id=$(printf '%s' "$payload" | jq -r '.tenant_id // empty')
  secret=$(printf '%s' "$payload" | jq -r '.secret // empty')
  endpoint=$(printf '%s' "$payload" | jq -r '.endpoint // empty')
  email=$(printf '%s' "$payload" | jq -r '.email // empty')
  expires_at=$(printf '%s' "$payload" | jq -r '.expires_at // empty')
  note=$(printf '%s' "$payload" | jq -r '.note // empty')

  if [ -z "$tenant_id" ] || [ -z "$secret" ]; then
    err "verify response missing tenant_id or secret"
    printf '%s\n' "$payload" >&2
    exit 1
  fi

  # If the agent didn't echo back an endpoint, fall back to the one we
  # actually called — the credentials are bound to that agent.
  [ -z "$endpoint" ] && endpoint="$ENDPOINT"

  if ! axonflow_persist_recovery "$tenant_id" "$secret" "$endpoint" "$email"; then
    err "could not write credentials to ${AXONFLOW_CODEX_CONFIG:-$HOME/.codex/axonflow.toml}"
    exit 1
  fi

  cat <<EOF
Credentials recovered and saved to ${AXONFLOW_CODEX_CONFIG:-$HOME/.codex/axonflow.toml}.

  client_id   $tenant_id  (formerly tenant_id)
  endpoint    $endpoint
  email       $email
  expires_at  ${expires_at:-(none)}

To use them: export AXONFLOW_AUTH=\$(printf '%s:%s' "$tenant_id" "$secret" | base64 | tr -d '\n')
             export AXONFLOW_ENDPOINT=$endpoint

Then re-run Codex.

${note:-}
EOF
}

# The paid plugin tier this installed a token for is retired. Hosted
# Starter, the paid Hosted plan, is bought in the AxonFlow customer portal
# and applies to the linked account, so there is nothing to install here.
cmd_apply_token() {
  err "apply-token is retired: AxonFlow no longer issues licence tokens for the plugin, and the plugin does not send one."
  err "Hosted Starter is bought in the AxonFlow customer portal and applies to your linked Hosted account. Plans: ${AXONFLOW_UPGRADE_URL:-https://getaxonflow.com/pricing/}"
  exit 2
}

cmd_status() {
  local file="${AXONFLOW_CODEX_CONFIG:-$HOME/.codex/axonflow.toml}"
  local cfg_present="no"
  [ -f "$file" ] && cfg_present="yes"

  # Surface the linked client ID, falling back to the legacy registration
  # file for existing installations. Both formats retain `tenant_id` on disk.
  local tenant_file="${AXONFLOW_CONFIG_DIR:-$HOME/.config/axonflow}/hosted-codex.json"
  [ -e "$tenant_file" ] || tenant_file="${AXONFLOW_CONFIG_DIR:-$HOME/.config/axonflow}/try-registration.json"
  local client_id="(not linked yet — open the verified Hosted Portal and run scripts/hosted-link.mjs)"
  if [ -f "$tenant_file" ] && command -v jq >/dev/null 2>&1; then
    local found
    found=$(jq -r '.tenant_id // empty' "$tenant_file" 2>/dev/null || true)
    if [ -n "$found" ]; then
      client_id="$found"
    fi
  fi

  local upgrade_url="${AXONFLOW_UPGRADE_URL:-https://getaxonflow.com/pricing/}"

  # The plan (Free or Hosted Starter) belongs to the linked Hosted account
  # and is resolved by the platform; nothing on this machine decides it, so
  # the local status does not guess. axonflow_get_tenant_id returns the
  # server's answer.
  cat <<EOF
AxonFlow Codex plugin — status

  endpoint           ${AXONFLOW_ENDPOINT:-${ENDPOINT_DEFAULT}}
  client_id          $client_id  (formerly tenant_id)
  config file        $file (present=$cfg_present)
  plan               set by your Hosted account (Free or Hosted Starter); ask the axonflow_get_tenant_id tool for the server's answer
  plans              $upgrade_url

EOF

  # A licence token from the retired plugin tier grants nothing and is never
  # sent. Say so once here, without printing any part of it.
  local legacy_token=""
  if [ -n "${AXONFLOW_LICENSE_TOKEN:-}" ]; then
    legacy_token="AXONFLOW_LICENSE_TOKEN is set"
  elif [ -n "$(_axonflow_toml_get_string "license_token" 2>/dev/null || true)" ]; then
    legacy_token="$file has a license_token line"
  fi
  if [ -n "$legacy_token" ]; then
    cat <<EOF
Note: $legacy_token. Licence tokens are retired and this plugin no longer
sends one; you can remove it. Re-run scripts/install-mcp-with-headers.sh once
so ~/.codex/config.toml stops mapping it too.

EOF
  fi

  cat <<EOF
Hosted Starter is the paid Hosted plan. Buy or manage it in the AxonFlow
customer portal; it applies to the linked account, so there is nothing to
install in the plugin. Compare plans at $upgrade_url.

Recover lost credentials with:
  scripts/recover.sh request   # email magic link
  scripts/recover.sh verify    # paste token, persist new creds
EOF
}

main() {
  local sub="${1:-}"
  case "$sub" in
    request)      cmd_request ;;
    verify)       cmd_verify ;;
    apply-token)  cmd_apply_token ;;
    status)       cmd_status ;;
    -h|--help|help|"") usage ;;
    *)
      err "unknown subcommand: $sub"
      usage
      exit 2
      ;;
  esac
}

main "$@"
