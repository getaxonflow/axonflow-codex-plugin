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

# The installer edits config.toml itself; it needs python3 3.8 or later, not
# the codex CLI. 3.11+ parses TOML with the standard library's tomllib;
# older versions (stock macOS ships 3.9) use the vendored copy of tomli in
# scripts/lib/vendor, which is the same parser.
if ! command -v python3 >/dev/null 2>&1 \
   || ! python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
  echo "ERROR: python3 3.8 or later is required to edit ~/.codex/config.toml safely; nothing was changed." >&2
  exit 1
fi

# CODEX_HOME is the codex CLI's own config-root override — codex reads its
# config wherever it points, so the patcher below must edit the SAME file or
# the tables land in a config codex never reads.
CONFIG="${CODEX_HOME:-${HOME}/.codex}/config.toml"
mkdir -p "$(dirname "$CONFIG")" || {
  echo "ERROR: cannot create $(dirname "$CONFIG"); nothing was changed." >&2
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

# The edit is checked before anything is written: the result must parse as
# TOML, carry the managed keys and no X-License-Token, and leave everything
# outside [mcp_servers.axonflow] as it was. It is then written atomically
# (temp file in the same directory, fsync, rename), keeping the file's mode
# and following a symlink to its target, with a one-time backup of the
# previous content beside it (config.toml.axonflow-backup). Line endings are
# kept; a file with a byte-order mark, invalid UTF-8, invalid TOML or no
# write permission is refused and left untouched.
PYTHONDONTWRITEBYTECODE=1 python3 - "$CONFIG" "$CLIENT_HEADER" "${AXONFLOW_PEP_HANDSHAKE:-}" \
  "${ENDPOINT}/api/v1/mcp-server" "${PLUGIN_DIR}/scripts/lib/vendor" <<'PY'
import os, re, sys, tempfile

config_path, client_header, pep_handshake, server_url, vendor_dir = sys.argv[1:6]
try:
    import tomllib
except ModuleNotFoundError:
    sys.dont_write_bytecode = True
    sys.path.insert(0, vendor_dir)
    import tomli as tomllib  # same parser as tomllib, for python < 3.11

def die(msg, code=1):
    sys.stderr.write(f"ERROR: {msg}\n")
    sys.stderr.write(f"ERROR: {config_path} was left unchanged.\n")
    sys.exit(code)

# The server and its two header tables, and the keys this installer owns in
# each. A key the installer owns is rewritten on every run; anything else in
# the file (a header the user added, comments, blank lines, other tables)
# keeps its bytes, line endings included.
#
# X-License-Token is owned so that it is removed and never written again:
# the licence token is retired and the platform ignores it.
#
# ABSENT, not empty, for the PEP handshake: a header PRESENT with an empty
# value is MALFORMED to the platform and refuses the request.
BASE = ("mcp_servers", "axonflow")
HTTP = BASE + ("http_headers",)
ENV = BASE + ("env_http_headers",)
NODES = (BASE, HTTP, ENV)
managed = {
    BASE: [("url", server_url)],
    HTTP: [("X-Axonflow-Client", client_header)]
          + ([("X-Axonflow-PEP-Handshake", pep_handshake)] if pep_handshake else []),
    ENV: [("Authorization", "AXONFLOW_MCP_AUTHORIZATION"),
          ("X-User-Token", "AXONFLOW_USER_TOKEN")],
}
owned = {
    BASE: {"url"},
    HTTP: {"x-axonflow-client", "x-axonflow-pep-handshake", "x-license-token"},
    ENV: {"authorization", "x-user-token", "x-license-token"},
}

# ---- read ---------------------------------------------------------------
real = os.path.realpath(config_path)
exists = os.path.exists(real)
raw = b""
if exists:
    if not os.access(real, os.W_OK):
        die("config.toml is not writable; fix its permissions and re-run.")
    try:
        with open(real, "rb") as f:
            raw = f.read()
    except OSError as e:
        die(f"cannot read config.toml: {e}")
if raw.startswith(b"\xef\xbb\xbf"):
    die("config.toml starts with a UTF-8 byte-order mark, which this installer does not edit. "
        "Remove the BOM (or re-save the file as UTF-8 without BOM) and re-run.")
try:
    text = raw.decode("utf-8")
except UnicodeDecodeError as e:
    die(f"config.toml is not valid UTF-8 ({e}).")
try:
    before = tomllib.loads(text)
except tomllib.TOMLDecodeError as e:
    die(f"config.toml is not valid TOML ({e}); fix it and re-run.")

eol = "\r\n" if "\r\n" in text else "\n"

existing = before.get("mcp_servers", {}).get("axonflow") if isinstance(before.get("mcp_servers"), dict) else None
if isinstance(existing, dict) and "command" in existing:
    die("~/.codex/config.toml already has a stdio MCP server named axonflow "
        "([mcp_servers.axonflow] with command = ...). Adding an HTTP url to it would make codex refuse "
        "the whole config. Remove that entry (codex mcp remove axonflow) or rename it, then re-run.")

# ---- TOML helpers -------------------------------------------------------
def q(s):
    out = []
    for ch in s:
        o = ord(ch)
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        elif o < 0x20 or o == 0x7F:
            out.append("\\u%04X" % o)
        else:
            out.append(ch)
    return '"' + "".join(out) + '"'

BARE = re.compile(r"^[A-Za-z0-9_-]+$")

def key(k):
    return k if BARE.match(k) else q(k)

def value(v):
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, str):
        return q(v)
    if isinstance(v, int):
        return str(v)
    if isinstance(v, float):
        r = repr(v)
        return {"inf": "inf", "-inf": "-inf", "nan": "nan"}.get(r, r)
    if isinstance(v, list):
        return "[" + ", ".join(value(x) for x in v) + "]"
    if isinstance(v, dict):
        return inline(v)
    raise ValueError(f"cannot re-serialise a {type(v).__name__} value")

def inline(d):
    if not d:
        return "{}"
    return "{ " + ", ".join(f"{key(k)} = {value(v)}" for k, v in d.items()) + " }"

def apply(node, d):
    """Drop owned keys from d (case-insensitive) and set the managed ones.

    A managed key that is already present keeps its position, so a second
    run renders the same inline table as the first.
    """
    want = {k.lower(): (k, v) for k, v in managed[node]}
    out, done = {}, set()
    for k, v in d.items():
        lk = k.lower()
        if lk not in owned[node]:
            out[k] = v
        elif lk in want and lk not in done:
            mk, mv = want[lk]
            out[mk] = mv
            done.add(lk)
    for k, v in managed[node]:
        if k.lower() not in done:
            out[k] = v
    return out

def render(node, prefix=""):
    if node == BASE:
        return "".join(f"{prefix}{k} = {q(v)}{eol}" for k, v in managed[node])
    return "".join(f"{prefix}{q(k)} = {q(v)}{eol}" for k, v in managed[node])

# Key-path tokenizer: returns [(name, end_index)] for a dotted key starting
# at pos, and the index just past it, or None.
SEG = re.compile(r'\s*(?:"((?:[^"\\]|\\.)*)"|\'([^\']*)\'|([A-Za-z0-9_-]+))\s*')

def unescape(s):
    return tomllib.loads(f'x = "{s}"')["x"]

def keypath(line, pos):
    segs = []
    while True:
        m = SEG.match(line, pos)
        if not m:
            return None
        if m.group(1) is not None:
            name = unescape(m.group(1))
        elif m.group(2) is not None:
            name = m.group(2)
        else:
            name = m.group(3)
        end_name = m.end() - (len(m.group(0)) - len(m.group(0).rstrip()))
        segs.append((name, end_name))
        pos = m.end()
        if pos < len(line) and line[pos] == ".":
            pos += 1
            continue
        return segs, pos

HEADER = re.compile(r"^\s*\[(?!\[)")
ARRAY_HEADER = re.compile(r"^\s*\[\[")

# ---- line pass ----------------------------------------------------------
lines = text.splitlines(keepends=True)
out = []
table = ()               # current table path
form = {}                # node -> "table" | "inline" | "dotted"
skipping = False         # inside a duplicate [table] for a node: drop it
for line in lines:
    body = line.rstrip("\r\n")
    end = line[len(body):] or eol
    if ARRAY_HEADER.match(line):
        table, skipping = None, False
        out.append(line)
        continue
    if HEADER.match(line):
        kp = keypath(body, body.index("[") + 1)
        if not kp or kp[1] >= len(body) or body[kp[1]] != "]":
            die("could not parse a table header line in config.toml.")
        path = tuple(n for n, _ in kp[0])
        table, skipping = path, False
        if path in NODES:
            if form.get(path) == "table":
                skipping = True  # an older installer could leave a duplicate
                continue
            form[path] = "table"
            out.append(body + end)
            out.append(render(path))
            continue
        out.append(line)
        continue
    if skipping:
        continue
    kp = keypath(body, 0) if table is not None else None
    if not kp or kp[1] >= len(body) or body[kp[1]] != "=":
        out.append(line)
        continue
    segs, eq = kp
    full = table + tuple(n for n, _ in segs)
    rest = body[eq + 1:]
    # The whole server, or one header table, written as an inline table.
    if full in NODES and rest.lstrip().startswith("{"):
        try:
            val = tomllib.loads("v = " + rest)["v"]
        except tomllib.TOMLDecodeError as e:
            die(f"could not parse the inline table for {'.'.join(full)} ({e}).")
        if full == BASE:
            val = apply(BASE, val)
            for node in (HTTP, ENV):
                val[node[-1]] = apply(node, val.get(node[-1], {}))
                form[node] = "inline"
        else:
            val = apply(full, val)
        form[full] = "inline"
        try:
            out.append(body[:eq + 1] + " " + inline(val) + end)
        except ValueError as e:
            die(f"{e} in {'.'.join(full)}.")
        continue
    # A dotted key under a node, written from a table above it.
    # Outer nodes first, so `axonflow.env_http_headers."X" = ...` under
    # [mcp_servers] also registers the server's url beside it.
    handled = False
    for node in NODES:
        n = len(node)
        if len(full) > n and full[:n] == node and len(table) < n:
            if form.get(node) is None:
                form[node] = "dotted"
                # Same spelling of the path the user wrote, up to the node.
                idx = n - len(table) - 1
                prefix = body[:segs[idx][1]] + "."
                out.append(render(node, prefix))
            if len(full) == n + 1 and full[n].lower() in owned[node]:
                handled = True
    if handled:
        continue
    # A key the installer owns directly inside a node's own [table].
    if table in NODES and len(full) == len(table) + 1 and full[-1].lower() in owned[table]:
        continue
    out.append(line)

new = "".join(out)
missing = [n for n in NODES if n not in form]
if missing:
    if new and not new.endswith(("\n", "\r")):
        new += eol
    for node in missing:
        new += (eol if new else "") + "[" + ".".join(key(k) for k in node) + "]" + eol + render(node)

# ---- verify before writing ----------------------------------------------
try:
    after = tomllib.loads(new)
except tomllib.TOMLDecodeError as e:
    die(f"the edited config.toml would not be valid TOML ({e}); nothing was written. "
        "Please report this with the [mcp_servers.axonflow] part of your config.")
srv = after.get("mcp_servers", {}).get("axonflow", {})
envh, httph = srv.get("env_http_headers", {}), srv.get("http_headers", {})
problems = []
if srv.get("url") != server_url:
    problems.append("url")
if any(k.lower() == "x-license-token" for k in envh) or any(k.lower() == "x-license-token" for k in httph):
    problems.append("X-License-Token still mapped")
for node, d in ((HTTP, httph), (ENV, envh)):
    for k, v in managed[node]:
        if d.get(k) != v:
            problems.append(k)
# The axonflow server itself must come out exactly as intended: the old
# entry with the owned keys replaced and nothing else touched. This is what
# catches a line the editor misread, e.g. a key-like line inside a
# multi-line string.
expected = dict(existing) if isinstance(existing, dict) else {}
expected = apply(BASE, expected)
for node in (HTTP, ENV):
    expected[node[-1]] = apply(node, expected.get(node[-1], {}) if isinstance(expected.get(node[-1]), dict) else {})
if srv != expected:
    problems.append("[mcp_servers.axonflow] would not come out as intended")
b2, a2 = dict(before), dict(after)
for d in (b2, a2):
    if isinstance(d.get("mcp_servers"), dict):
        d["mcp_servers"] = {k: v for k, v in d["mcp_servers"].items() if k != "axonflow"}
        if not d["mcp_servers"]:
            d.pop("mcp_servers")
if a2 != b2:
    problems.append("content outside [mcp_servers.axonflow] would change")
if problems:
    die("the edited config.toml failed its own check (" + ", ".join(problems) + "); nothing was written.")

if new == text:
    print(f"axonflow MCP server already registered at {server_url} (client={client_header}); config.toml unchanged")
    sys.exit(0)

# ---- write atomically ---------------------------------------------------
d = os.path.dirname(real) or "."
mode = (os.stat(real).st_mode & 0o7777) if exists else 0o600
try:
    if exists:
        backup = real + ".axonflow-backup"
        if not os.path.exists(backup):
            fd = os.open(backup, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
            with os.fdopen(fd, "wb") as f:
                f.write(raw)
                f.flush()
                os.fsync(f.fileno())
    fd, tmp = tempfile.mkstemp(prefix=".config.toml.", suffix=".tmp", dir=d)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(new.encode("utf-8"))
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, real)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    dfd = os.open(d, os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)
except OSError as e:
    die(f"could not write config.toml ({e}).")
print(f"registered axonflow MCP server at {server_url} with http_headers + env_http_headers (client={client_header})")
PY
PATCH_RC=$?
if [ "$PATCH_RC" -ne 0 ]; then
  echo "ERROR: the AxonFlow MCP server was NOT registered (exit $PATCH_RC)." >&2
  exit "$PATCH_RC"
fi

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
