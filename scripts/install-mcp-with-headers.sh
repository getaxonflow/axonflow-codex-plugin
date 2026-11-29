#!/usr/bin/env bash
# install-mcp-with-headers.sh
#
# Closes codex#47: Codex's `mcp add` CLI does not accept a `--header` flag,
# but its `~/.codex/config.toml` schema DOES support a `[mcp_servers.<n>.http_headers]`
# table (verified empirically 2026-05-05 via proxy log capture). This
# script registers AxonFlow as a codex MCP server AND patches the toml so
# every MCP-session request carries X-Axonflow-Client and the credentials
# the env vars below resolve to.
#
# Idempotent: safe to re-run. It rewrites only the header lines it owns in
# [mcp_servers.axonflow.http_headers] / [mcp_servers.axonflow.env_http_headers];
# a header you added to either table, and every other table, stays as it is.
#
# Licence tokens are retired: the plugin sends no X-License-Token. Re-running
# this installer removes the "X-License-Token" = "AXONFLOW_LICENSE_TOKEN"
# mapping an older version wrote, and only that line.
#
# Usage:
#   ./install-mcp-with-headers.sh
#
# Env vars (resolved at MCP-session time, not at install time; Codex OMITS
# an env_http_headers header entirely when its env var is unset — an
# unconfigured var never produces an empty header):
#   AXONFLOW_ENDPOINT       — defaults to http://localhost:8080
#   AXONFLOW_AUTH           — the base64 of client-id:client-secret. The per-call hooks
#                             add "Basic " to it; it is NOT mapped onto this MCP plane.
#   AXONFLOW_MCP_AUTHORIZATION — the MCP session's Authorization value, WITH its scheme:
#                             export AXONFLOW_MCP_AUTHORIZATION="Basic $AXONFLOW_AUTH"
#                             Codex sends an env_http_headers variable verbatim and adds
#                             no scheme (openai/codex rmcp-client/src/utils.rs:60 at
#                             rust-v0.132.0), so the bare AXONFLOW_AUTH would reach the
#                             platform without one and be refused wherever credentials
#                             are checked.
#   AXONFLOW_USER_TOKEN     — admin-minted per-user token (optional; sent as
#                             X-User-Token so the platform resolves a validated
#                             {identity, role} for the developer —
#                             axonflow-enterprise#2944, epic #2919). NOTE: on
#                             this MCP plane the token MUST come via the env
#                             var (managed settings / MDM) — Codex resolves
#                             env_http_headers itself, so the 0600
#                             ~/.config/axonflow/user-token.json fallback the
#                             hooks read does NOT apply here, and Codex sends
#                             the env value RAW (no local wire-safety strip).
#                             A malformed value makes the platform fail closed
#                             (401) on every MCP call — remove/fix it to
#                             recover.

set -uo pipefail

if ! command -v codex >/dev/null 2>&1; then
  echo "ERROR: codex CLI not on PATH. Install codex first." >&2
  exit 1
fi

# CODEX_HOME is the codex CLI's own config-root override — codex reads its
# config wherever it points, so the patcher below must edit the SAME file or
# the tables land in a config codex never reads.
CONFIG="${CODEX_HOME:-${HOME}/.codex}/config.toml"
mkdir -p "$(dirname "$CONFIG")" && touch "$CONFIG" || {
  echo "ERROR: cannot write $CONFIG" >&2
  exit 1
}
ENDPOINT="${AXONFLOW_ENDPOINT:-http://localhost:8080}"
PLUGIN_DIR="$(cd "$(dirname "$0")/.." && pwd)"

# Resolve plugin version for X-Axonflow-Client (static at install time)
PLUGIN_VERSION="$(jq -r '.version // "unknown"' "$PLUGIN_DIR/.codex-plugin/plugin.json" 2>/dev/null || echo unknown)"
CLIENT_HEADER="codex-plugin/${PLUGIN_VERSION}"

# Register the server and its headers by editing config.toml directly, line
# by line, touching only the keys this installer owns: `url` in
# [mcp_servers.axonflow] and the AxonFlow headers in its http_headers /
# env_http_headers tables. Codex's `mcp add` CLI has no header flag, and
# `codex mcp remove` + `codex mcp add` rewrite the whole file: they drop a
# header the user added to the axonflow tables and reorder unrelated
# tables. Editing in place keeps everything else byte-identical.
# ADR-065 capability handshake (axonflow-enterprise#3763). Computed here so
# the value written into config.toml is a real declaration or nothing at all.
#
# It is written as a STATIC http_headers entry rather than an
# env_http_headers reference, because the value is derived from
# AXONFLOW_PEP_AUDIENCE rather than being the audience itself, and nothing in
# the operator's shell would compute it for the long-lived MCP process. Codex
# omits an env_http_headers header whose variable is unset; the equivalent
# here is that the KEY IS NOT WRITTEN AT ALL when no audience is configured,
# which is what keeps an unconfigured install byte-identical.
#
# Re-run this installer after changing AXONFLOW_PEP_AUDIENCE; the declaration
# is a property of the deployment, not of the session.
# shellcheck disable=SC1091
. "${PLUGIN_DIR}/scripts/pep-handshake.sh"

python3 - "$CONFIG" "$CLIENT_HEADER" "${AXONFLOW_PEP_HANDSHAKE:-}" "${ENDPOINT}/api/v1/mcp-server" <<'PY'
import sys, re, pathlib
config_path, client_header = sys.argv[1], sys.argv[2]
pep_handshake = sys.argv[3] if len(sys.argv) > 3 else ""
server_url = sys.argv[4]
path = pathlib.Path(config_path)
text = path.read_text()

# The server table and its two header tables, and the keys this installer
# owns inside them. A key the installer owns is rewritten on every run; any other line
# in those tables (a header the user added, a comment, a blank line) and
# every other table in the file are left byte-identical.
#
# ABSENT, not empty, for the PEP handshake: a header PRESENT with an empty
# value is MALFORMED to the platform and refuses the request; an absent one
# is the unconfigured behaviour.
BASE = "mcp_servers.axonflow"
HTTP = "mcp_servers.axonflow.http_headers"
ENV = "mcp_servers.axonflow.env_http_headers"
managed = {
    BASE: [("url", server_url)],
    HTTP: [("X-Axonflow-Client", client_header)]
          + ([("X-Axonflow-PEP-Handshake", pep_handshake)] if pep_handshake else []),
    ENV: [("Authorization", "AXONFLOW_MCP_AUTHORIZATION"),
          ("X-User-Token", "AXONFLOW_USER_TOKEN")],
}
# Keys removed from the tables and never written again. X-License-Token
# mapped AXONFLOW_LICENSE_TOKEN; the licence token is retired and the
# platform ignores it, so an install that still exports the variable must
# not keep sending it.
owned_keys = {
    BASE: {"url"},
    HTTP: {"x-axonflow-client", "x-axonflow-pep-handshake"},
    ENV: {"authorization", "x-user-token", "x-license-token"},
}

header_re = re.compile(r'^\s*\[\s*([^\[\]]+?)\s*\]\s*(#.*)?$')
array_header_re = re.compile(r'^\s*\[\[')
key_re = re.compile(r'''^\s*(?:"((?:[^"\\]|\\.)*)"|'([^']*)'|([A-Za-z0-9_-]+))\s*=''')

def table_name(raw):
    # Normalise `mcp_servers . "axonflow" . env_http_headers` to dotted form.
    parts = [p.strip().strip('"').strip("'") for p in raw.split(".")]
    return ".".join(parts)

def line_key(line):
    m = key_re.match(line)
    if not m:
        return None
    return next(g for g in m.groups() if g is not None).lower()

def render(name):
    if name == BASE:
        return "".join(f'{k} = "{v}"\n' for k, v in managed[name])
    return "".join(f'"{k}" = "{v}"\n' for k, v in managed[name])

lines = text.splitlines(keepends=True)
out = []
current = None          # name of the table the current line belongs to
seen = set()            # managed tables already emitted once
skipping = False        # inside a duplicate managed table: drop it
for line in lines:
    if array_header_re.match(line):
        current, skipping = None, False
        out.append(line)
        continue
    m = header_re.match(line)
    if m:
        name = table_name(m.group(1))
        current = name if name in managed else None
        skipping = False
        if current:
            if current in seen:
                # A second copy of a table this installer owns (an older
                # installer could leave one) makes the file invalid TOML.
                skipping = True
                continue
            seen.add(current)
            out.append(line if line.endswith("\n") else line + "\n")
            out.append(render(current))
            continue
        out.append(line)
        continue
    if skipping:
        continue
    if current and line_key(line) in owned_keys[current]:
        continue
    out.append(line)

text = "".join(out)
missing = [n for n in (BASE, HTTP, ENV) if n not in seen]
if missing:
    if text and not text.endswith("\n"):
        text += "\n"
    for name in missing:
        text += ("\n" if text else "") + f"[{name}]\n" + render(name)
path.write_text(text)
print(f"registered axonflow MCP server at {server_url} with http_headers + env_http_headers (client={client_header})")
PY

if [ -n "${AXONFLOW_AUTH:-}" ] && [ -z "${AXONFLOW_MCP_AUTHORIZATION:-}" ]; then
  echo ""
  echo "AXONFLOW_AUTH is set but AXONFLOW_MCP_AUTHORIZATION is not, so the MCP session will send no Authorization header."
  echo "Codex sends that variable exactly as set, so it carries the scheme. Before launching codex:"
  # Single quotes: print the line, never the credential.
  echo '  export AXONFLOW_MCP_AUTHORIZATION="Basic $AXONFLOW_AUTH"'
fi

echo ""
echo "AxonFlow MCP server registered. Verify with:"
echo "  codex mcp get axonflow"
echo ""
echo "Per-user identity (Enterprise): export AXONFLOW_USER_TOKEN=<admin-minted token> before launching codex."
