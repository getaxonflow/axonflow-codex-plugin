#!/usr/bin/env bash
# Unit test for scripts/install-mcp-with-headers.sh (axonflow-enterprise#2944):
# the LIVE MCP-plane header path. Runs the installer against a temp HOME with
# a fake `codex` shim on PATH and asserts the resulting ~/.codex/config.toml:
#   1. is valid TOML (python3 tomllib),
#   2. maps "X-User-Token" → AXONFLOW_USER_TOKEN in env_http_headers
#      (alongside Authorization → AXONFLOW_MCP_AUTHORIZATION) and maps no
#      header to the retired AXONFLOW_LICENSE_TOKEN,
#   3. pins http_headers X-Axonflow-Client to codex-plugin/<plugin.json ver>,
#   4. is idempotent (re-run leaves exactly one of each block),
#   5. makes Codex send Authorization with the Basic scheme, from config.toml
#      and from .mcp.json, and prints the export line that needs (legs 4-6),
#   6. on an upgrade, removes an existing "X-License-Token" mapping and only
#      that line: every other header in the table and every other table in
#      the file stay byte-identical, and a re-run changes nothing (legs 7-8).
#   7. handles inline-table, dotted-key and inline-server spellings, keeps
#      CRLF line endings, refuses (exit non-zero, file untouched) a BOM, a
#      read-only file, invalid UTF-8 and a missing python3, needs no codex
#      CLI, writes atomically through a symlink with a one-time backup, and
#      escapes the endpoint (legs 9-19),
#   8. refuses an existing stdio entry of the same name and a multi-line
#      string it cannot edit safely, removes a static X-License-Token, and
#      runs on python3 3.8-3.10 (no tomllib) with byte-identical results
#      (legs 20-24).
#
# Codex resolves env_http_headers itself at MCP-session time and OMITS a
# header whose env var is unset — so this mapping is byte-identical for
# unconfigured users (contract exercised live by runtime-e2e/user-token/).

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

PASS=0
FAIL=0
fail() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
pass() { echo "  PASS: $1"; PASS=$((PASS+1)); }

for bin in jq python3; do
  command -v "$bin" >/dev/null 2>&1 || { echo "SKIP: $bin not on PATH"; exit 0; }
done
python3 -c 'import tomllib' 2>/dev/null || { echo "SKIP: python3 tomllib unavailable (needs 3.11+)"; exit 0; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Fake codex shim: emulates the two subcommands the installer uses.
# `codex mcp add <name> --url <url>` writes the basic [mcp_servers.<name>]
# block the way the real CLI does; `codex mcp remove` strips it.
mkdir -p "$WORK/bin" "$WORK/home/.codex"
cat > "$WORK/bin/codex" <<'SH'
#!/usr/bin/env bash
# Emulates the real CLI's semantics closely enough for the installer:
# `mcp remove <name>` drops the base [mcp_servers.<name>] section (but —
# adversarially — NOT the child header tables the installer appends; the
# installer must strip those itself for idempotency); `mcp add <name>
# --url <url>` appends a fresh base section.
CONFIG="${CODEX_HOME:-$HOME/.codex}/config.toml"
case "$1 $2" in
  "mcp remove")
    NAME="$3"
    if [ -f "$CONFIG" ]; then
      NAME="$NAME" CONFIG="$CONFIG" python3 - <<'PY'
import os, re
path = os.environ["CONFIG"]
name = re.escape(os.environ["NAME"])
text = open(path).read()
# Remove the base section only (header + keys up to the next section header).
text = re.sub(r'\n?\[mcp_servers\.' + name + r'\][^\[]*', '', text)
open(path, "w").write(text)
PY
    fi
    exit 0
    ;;
  "mcp add")
    NAME="$3"; URL="$5"
    touch "$CONFIG"
    printf '\n[mcp_servers.%s]\nurl = "%s"\n' "$NAME" "$URL" >> "$CONFIG"
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
SH
chmod +x "$WORK/bin/codex"

PLUGIN_VERSION="$(jq -r '.version' "$ROOT/.codex-plugin/plugin.json")"

run_installer() {
  # -u CODEX_HOME: legs 1-3 exercise the $HOME default; a host CODEX_HOME
  # would redirect both the shim and the patcher elsewhere. Leg 4 sets it
  # explicitly.
  env -u CODEX_HOME PATH="$WORK/bin:$PATH" HOME="$WORK/home" \
    AXONFLOW_ENDPOINT="http://agent.test:8080" \
    bash "$ROOT/scripts/install-mcp-with-headers.sh" >/dev/null 2>&1
}

echo "== install-mcp-with-headers.sh header-mapping test (#2944) =="

run_installer || { echo "  FAIL: installer exited non-zero"; exit 1; }
CONFIG="$WORK/home/.codex/config.toml"
[ -f "$CONFIG" ] || { echo "  FAIL: $CONFIG not written"; exit 1; }

# 1) Valid TOML + the three env mappings + the pinned client header.
CHECK_OUT="$(CONFIG="$CONFIG" EXPECTED_CLIENT="codex-plugin/${PLUGIN_VERSION}" python3 - <<'PY'
import os, tomllib
with open(os.environ["CONFIG"], "rb") as f:
    data = tomllib.load(f)
srv = data["mcp_servers"]["axonflow"]
envh = srv["env_http_headers"]
assert envh["X-User-Token"] == "AXONFLOW_USER_TOKEN", envh
assert not any(k.lower() == "x-license-token" for k in envh), envh
assert "AXONFLOW_LICENSE_TOKEN" not in envh.values(), envh
assert envh["Authorization"] == "AXONFLOW_MCP_AUTHORIZATION", envh
assert srv["http_headers"]["X-Axonflow-Client"] == os.environ["EXPECTED_CLIENT"], srv["http_headers"]
assert srv["url"] == "http://agent.test:8080/api/v1/mcp-server", srv["url"]
print("ok")
PY
)" || CHECK_OUT="parse-failed"
if [ "$CHECK_OUT" = "ok" ]; then
  pass "config.toml is valid TOML with X-User-Token→AXONFLOW_USER_TOKEN + Authorization, no licence-token mapping, aligned client header"
else
  fail "config.toml assertions failed: $CHECK_OUT"
  echo "---- config.toml ----"; cat "$CONFIG"; echo "---------------------"
fi

# 2) Idempotency: re-running must not duplicate the header blocks.
run_installer || fail "second installer run exited non-zero"
N_ENV_BLOCKS=$(grep -c '^\[mcp_servers\.axonflow\.env_http_headers\]' "$CONFIG" || true)
N_UT_LINES=$(grep -c '"X-User-Token" = "AXONFLOW_USER_TOKEN"' "$CONFIG" || true)
if [ "$N_ENV_BLOCKS" = "1" ] && [ "$N_UT_LINES" = "1" ]; then
  pass "re-run is idempotent (1 env_http_headers block, 1 X-User-Token mapping)"
else
  fail "re-run duplicated blocks: env_http_headers=$N_ENV_BLOCKS X-User-Token lines=$N_UT_LINES"
fi
CHECK2="$(CONFIG="$CONFIG" python3 -c 'import os,tomllib; tomllib.load(open(os.environ["CONFIG"],"rb")); print("ok")' 2>&1)" || true
[ "$CHECK2" = "ok" ] && pass "config.toml still valid TOML after re-run" \
  || fail "config.toml invalid after re-run: $CHECK2"

# 3) CODEX_HOME override: the real codex CLI writes wherever CODEX_HOME
#    points — the patcher must edit the SAME file, and the $HOME default
#    must stay untouched (previously the patcher hardcoded ~/.codex and
#    edited a config codex never reads).
mkdir -p "$WORK/codex-home"
rm -f "$WORK/home/.codex/config.toml"
env PATH="$WORK/bin:$PATH" HOME="$WORK/home" CODEX_HOME="$WORK/codex-home" \
  AXONFLOW_ENDPOINT="http://agent.test:8080" \
  bash "$ROOT/scripts/install-mcp-with-headers.sh" >/dev/null 2>&1 \
  || fail "installer exited non-zero under CODEX_HOME"
CH_CONFIG="$WORK/codex-home/config.toml"
CHECK3="$(CONFIG="$CH_CONFIG" python3 -c '
import os, tomllib
data = tomllib.load(open(os.environ["CONFIG"], "rb"))
assert data["mcp_servers"]["axonflow"]["env_http_headers"]["X-User-Token"] == "AXONFLOW_USER_TOKEN"
print("ok")' 2>&1)" || true
if [ "$CHECK3" = "ok" ] && [ ! -f "$WORK/home/.codex/config.toml" ]; then
  pass "CODEX_HOME override: patcher edits \$CODEX_HOME/config.toml and leaves ~/.codex untouched"
else
  fail "CODEX_HOME override broken (check=$CHECK3, stray-home-config=$([ -f "$WORK/home/.codex/config.toml" ] && echo yes || echo no))"
fi

# 4) + 5) The Authorization header Codex actually SENDS carries the Basic
#    scheme. Codex builds MCP request headers in rmcp-client's
#    build_default_headers (openai/codex rust-v0.132.0,
#    codex-rs/rmcp-client/src/utils.rs:60): http_headers values verbatim;
#    env_http_headers values read verbatim from the named variable, and a
#    header whose variable is unset or blank is omitted. Nothing expands
#    ${...}. effective.py applies that rule to a header config and an
#    environment. The hooks add "Basic " themselves, so AXONFLOW_AUTH stays
#    bare base64 (README Step 3).
AUTH_B64="$(printf '%s' 'client-id:client-secret' | base64 | tr -d '\n')"
cat > "$WORK/effective.py" <<'PY'
import json, os, sys, tomllib
source, kind = sys.argv[1], sys.argv[2]
if kind == "toml":
    with open(source, "rb") as f:
        srv = tomllib.load(f)["mcp_servers"]["axonflow"]
else:
    with open(source) as f:
        srv = json.load(f)["mcpServers"]["axonflow"]
headers = {}
for name, value in (srv.get("http_headers") or {}).items():
    headers[name.lower()] = value
for name, var in (srv.get("env_http_headers") or {}).items():
    value = os.environ.get(var)
    if value is not None and value.strip():
        headers[name.lower()] = value
print(headers.get("authorization", "<absent>"))
PY
effective_auth() {  # <file> <toml|json> [VAR=value ...]: the Authorization Codex would send
  local file="$1" kind="$2"; shift 2
  env -i PATH="$PATH" "$@" python3 "$WORK/effective.py" "$file" "$kind"
}
shape() {  # describe a header value without printing it
  case "$1" in
    "<absent>") echo "no header" ;;
    "Basic $AUTH_B64") echo "Basic + the base64 of id:secret" ;;
    "Basic "*) echo "Basic + some other ${#1}-character value" ;;
    *) echo "a value with no scheme (${#1} characters)" ;;
  esac
}
install_with() {  # [VAR=value ...]: run the installer into a fresh HOME with this environment
  rm -rf "$WORK/auth-home"; mkdir -p "$WORK/auth-home/.codex"
  env -u CODEX_HOME -u AXONFLOW_AUTH -u AXONFLOW_MCP_AUTHORIZATION PATH="$WORK/bin:$PATH" HOME="$WORK/auth-home" \
    AXONFLOW_ENDPOINT="http://agent.test:8080" "$@" \
    bash "$ROOT/scripts/install-mcp-with-headers.sh" >"$WORK/install.out" 2>&1
}
README_ENV=(AXONFLOW_AUTH="$AUTH_B64" AXONFLOW_MCP_AUTHORIZATION="Basic $AUTH_B64")
AUTH_ONLY_ENV=(AXONFLOW_AUTH="$AUTH_B64")
AUTH_CONFIG="$WORK/auth-home/.codex/config.toml"

install_with "${README_ENV[@]}" || fail "installer exited non-zero (the README's environment)"
cp "$WORK/install.out" "$WORK/install-readme.out"
GOT="$(effective_auth "$AUTH_CONFIG" toml "${README_ENV[@]}")"
if [ "$GOT" = "Basic $AUTH_B64" ]; then
  pass "config.toml: with the README's exports, Codex sends Authorization: Basic <base64 of id:secret>"
else
  fail "config.toml: with the README's exports, Codex sends $(shape "$GOT")"
fi
install_with "${AUTH_ONLY_ENV[@]}" || fail "installer exited non-zero (AXONFLOW_AUTH only)"
cp "$WORK/install.out" "$WORK/install-auth-only.out"
GOT="$(effective_auth "$AUTH_CONFIG" toml "${AUTH_ONLY_ENV[@]}")"
case "$GOT" in
  "<absent>"|"Basic $AUTH_B64") pass "config.toml: with AXONFLOW_AUTH alone, Codex never sends the credential without its scheme ($(shape "$GOT"))" ;;
  *) fail "config.toml: with AXONFLOW_AUTH alone, Codex sends $(shape "$GOT")" ;;
esac

GOT="$(effective_auth "$ROOT/.mcp.json" json "${README_ENV[@]}")"
if [ "$GOT" = "Basic $AUTH_B64" ]; then
  pass ".mcp.json: with the README's exports, Codex sends Authorization: Basic <base64 of id:secret>"
else
  fail ".mcp.json: with the README's exports, Codex sends $(shape "$GOT")"
fi
GOT="$(effective_auth "$ROOT/.mcp.json" json "${AUTH_ONLY_ENV[@]}")"
case "$GOT" in
  "<absent>"|"Basic $AUTH_B64") pass ".mcp.json: with AXONFLOW_AUTH alone, Codex never sends the credential without its scheme ($(shape "$GOT"))" ;;
  *) fail ".mcp.json: with AXONFLOW_AUTH alone, Codex sends $(shape "$GOT")" ;;
esac

# 6) The installer tells a user with AXONFLOW_AUTH alone how to set the MCP
#    variable, and prints the line rather than the credential.
EXPORT_LINE='export AXONFLOW_MCP_AUTHORIZATION="Basic $AXONFLOW_AUTH"'
if grep -qF "$EXPORT_LINE" "$WORK/install-auth-only.out" && ! grep -qF "$AUTH_B64" "$WORK/install-auth-only.out"; then
  pass "installer with AXONFLOW_AUTH alone prints the AXONFLOW_MCP_AUTHORIZATION export line, not the credential"
else
  fail "installer with AXONFLOW_AUTH alone did not print the export line, or printed the credential"
fi
if ! grep -qF "AXONFLOW_MCP_AUTHORIZATION" "$WORK/install-readme.out"; then
  pass "installer with both variables set prints no export hint"
else
  fail "installer printed the export hint although AXONFLOW_MCP_AUTHORIZATION was set"
fi

# 7) + 8) Upgrade from a config.toml an older installer wrote. The fixture
#    carries the retired "X-License-Token" = "AXONFLOW_LICENSE_TOKEN" mapping
#    next to a header the user added to the same table, and unrelated user
#    content around it, including ANOTHER server that has its own
#    X-License-Token header (which is not ours to touch). After install:
#    the mapping line is gone, the axonflow env table is the fixture's table
#    minus that one line, everything outside the axonflow tables is
#    byte-identical, the file is valid TOML, and a second run changes
#    nothing. Leg 8 runs the same check on a fixture with no prior mapping.
cat > "$WORK/split.py" <<'PY'
import re, sys
# Print the file with every [mcp_servers.axonflow] / [mcp_servers.axonflow.*]
# table removed (argv[2] == "outside"), or only the body lines of the
# [mcp_servers.axonflow.<argv[2]>] table (otherwise). Byte-exact: lines keep
# their own endings.
path, which = sys.argv[1], sys.argv[2]
hdr = re.compile(r'^\s*\[\s*([^\[\]]+?)\s*\]')
def ours(name):
    return name == "mcp_servers.axonflow" or name.startswith("mcp_servers.axonflow.")
cur = None
out = []
for line in open(path, newline="").read().splitlines(keepends=True):
    m = hdr.match(line)
    if m:
        cur = m.group(1)
        if which == "outside" and not ours(cur):
            out.append(line)
        continue
    if which == "outside":
        if cur is None or not ours(cur):
            out.append(line)
    elif cur == "mcp_servers.axonflow." + which:
        out.append(line)
sys.stdout.write("".join(out))
PY

upgrade_leg() { # <label> <fixture file> <expected env-table body file>
  local label="$1" fixture="$2" expected_env="$3"
  rm -rf "$WORK/up-home"; mkdir -p "$WORK/up-home/.codex"
  cp "$fixture" "$WORK/up-home/.codex/config.toml"
  local cfg="$WORK/up-home/.codex/config.toml"
  env -u CODEX_HOME PATH="$WORK/bin:$PATH" HOME="$WORK/up-home" \
    AXONFLOW_ENDPOINT="http://agent.test:8080" AXONFLOW_LICENSE_TOKEN="AXON-still-exported" \
    bash "$ROOT/scripts/install-mcp-with-headers.sh" >/dev/null 2>&1 \
    || { fail "$label: installer exited non-zero"; return; }

  if python3 "$WORK/split.py" "$cfg" env_http_headers | grep -qiE '^[[:space:]]*"?x-license-token"?[[:space:]]*='; then
    fail "$label: the X-License-Token mapping is still in [mcp_servers.axonflow.env_http_headers]"
    echo "---- config.toml ----"; cat "$cfg"; echo "---------------------"
  else
    pass "$label: the X-License-Token mapping is removed from [mcp_servers.axonflow.env_http_headers]"
  fi
  if [ "$(python3 "$WORK/split.py" "$cfg" env_http_headers)" = "$(cat "$expected_env")" ]; then
    pass "$label: the rest of that table is byte-identical, the user's own header included"
  else
    fail "$label: the env_http_headers table changed beyond the removed line"
    diff <(cat "$expected_env") <(python3 "$WORK/split.py" "$cfg" env_http_headers) | sed 's/^/      /'
  fi
  if [ "$(python3 "$WORK/split.py" "$cfg" outside)" = "$(python3 "$WORK/split.py" "$fixture" outside)" ]; then
    pass "$label: every table outside axonflow's is byte-identical (another server's X-License-Token kept)"
  else
    fail "$label: content outside the axonflow tables changed"
    diff <(python3 "$WORK/split.py" "$fixture" outside) <(python3 "$WORK/split.py" "$cfg" outside) | sed 's/^/      /'
  fi
  local check
  check="$(CONFIG="$cfg" EXPECTED_CLIENT="codex-plugin/${PLUGIN_VERSION}" python3 -c '
import os, tomllib
srv = tomllib.load(open(os.environ["CONFIG"], "rb"))["mcp_servers"]["axonflow"]
assert srv["http_headers"]["X-Axonflow-Client"] == os.environ["EXPECTED_CLIENT"], srv["http_headers"]
assert srv["env_http_headers"]["Authorization"] == "AXONFLOW_MCP_AUTHORIZATION"
assert srv["env_http_headers"]["X-User-Token"] == "AXONFLOW_USER_TOKEN"
assert srv["url"] == "http://agent.test:8080/api/v1/mcp-server"
print("ok")' 2>&1)" || true
  [ "$check" = "ok" ] && pass "$label: valid TOML with the current client header and both mappings" \
    || fail "$label: config.toml check failed: $check"

  cp "$cfg" "$WORK/after-first.toml"
  env -u CODEX_HOME PATH="$WORK/bin:$PATH" HOME="$WORK/up-home" \
    AXONFLOW_ENDPOINT="http://agent.test:8080" \
    bash "$ROOT/scripts/install-mcp-with-headers.sh" >/dev/null 2>&1 \
    || fail "$label: second installer run exited non-zero"
  if cmp -s "$cfg" "$WORK/after-first.toml"; then
    pass "$label: a second run leaves config.toml byte-identical"
  else
    fail "$label: a second run changed config.toml"
    diff "$WORK/after-first.toml" "$cfg" | sed 's/^/      /'
  fi
}

cat > "$WORK/fixture-old.toml" <<'TOML'
# My Codex settings
model = "o3"

[mcp_servers.other]
url = "https://other.example/mcp"

[mcp_servers.other.env_http_headers]
"X-License-Token" = "OTHER_SERVICE_TOKEN"
"X-Custom" = "OTHER_CUSTOM"

[mcp_servers.axonflow]
url = "http://agent.test:8080/api/v1/mcp-server"

[mcp_servers.axonflow.http_headers]
"X-Axonflow-Client" = "codex-plugin/1.10.0"

[mcp_servers.axonflow.env_http_headers]
"X-License-Token" = "AXONFLOW_LICENSE_TOKEN"
"Authorization" = "AXONFLOW_MCP_AUTHORIZATION"
"X-User-Token" = "AXONFLOW_USER_TOKEN"
"X-Team" = "MY_TEAM_HEADER"

[profiles.work]
model = "gpt-5"
TOML
cat > "$WORK/expected-env.txt" <<'TXT'
"Authorization" = "AXONFLOW_MCP_AUTHORIZATION"
"X-User-Token" = "AXONFLOW_USER_TOKEN"
"X-Team" = "MY_TEAM_HEADER"

TXT
upgrade_leg "upgrade with the old mapping" "$WORK/fixture-old.toml" "$WORK/expected-env.txt"

grep -v '"X-License-Token" = "AXONFLOW_LICENSE_TOKEN"' "$WORK/fixture-old.toml" > "$WORK/fixture-none.toml"
upgrade_leg "install with no prior mapping" "$WORK/fixture-none.toml" "$WORK/expected-env.txt"

# 9) - 11) Other TOML spellings of the same server. TOML lets the header
#    tables be written as inline tables, as dotted keys, or the whole server
#    as one inline table under [mcp_servers]. The installer must handle each
#    one: the mapping goes, the user's own header stays, the result is valid
#    TOML whose content outside the axonflow server is unchanged, and a
#    second run is a no-op. When the codex CLI is on PATH, `codex mcp list`
#    must also accept the result (a duplicate table makes it fail).
cat > "$WORK/semantic.py" <<'PY'
import sys, tomllib
# argv: <before> <after> <expected url>. Checks the AFTER file's axonflow
# server and that everything outside it parses to the same data as BEFORE.
before, after, url = sys.argv[1], sys.argv[2], sys.argv[3]
b = tomllib.load(open(before, "rb"))
a = tomllib.load(open(after, "rb"))
srv = a["mcp_servers"]["axonflow"]
env = srv.get("env_http_headers", {})
http = srv.get("http_headers", {})
assert srv["url"] == url, ("url", srv.get("url"))
assert not any(k.lower() == "x-license-token" for k in env), ("env", env)
assert "AXONFLOW_LICENSE_TOKEN" not in env.values(), ("env", env)
assert env.get("X-Team") == "MY_TEAM_HEADER", ("user header lost", env)
assert env.get("Authorization") == "AXONFLOW_MCP_AUTHORIZATION", env
assert env.get("X-User-Token") == "AXONFLOW_USER_TOKEN", env
assert http.get("X-Axonflow-Client", "").startswith("codex-plugin/"), http
for d in (a, b):
    d.get("mcp_servers", {}).pop("axonflow", None)
assert a == b, ("content outside the axonflow server changed", a, b)
print("ok")
PY

form_leg() { # <label> <fixture>
  local label="$1" fixture="$2" home="$WORK/form-home" rc
  rm -rf "$home"; mkdir -p "$home/.codex"
  cp "$fixture" "$home/.codex/config.toml"
  env -u CODEX_HOME PATH="$WORK/bin:$PATH" HOME="$home" AXONFLOW_ENDPOINT="http://agent.test:8080" \
    bash "$ROOT/scripts/install-mcp-with-headers.sh" >"$WORK/form.out" 2>&1
  rc=$?
  if [ "$rc" != "0" ]; then
    fail "$label: installer exited $rc: $(tail -2 "$WORK/form.out")"
    return
  fi
  local check
  check="$(python3 "$WORK/semantic.py" "$fixture" "$home/.codex/config.toml" "http://agent.test:8080/api/v1/mcp-server" 2>&1)" || true
  if [ "$check" = "ok" ]; then
    pass "$label: valid TOML, mapping gone, user header kept, nothing outside the server changed"
  else
    fail "$label: $check"
    echo "---- config.toml ----"; cat "$home/.codex/config.toml"; echo "---------------------"
  fi
  cp "$home/.codex/config.toml" "$WORK/form-first.toml"
  env -u CODEX_HOME PATH="$WORK/bin:$PATH" HOME="$home" AXONFLOW_ENDPOINT="http://agent.test:8080" \
    bash "$ROOT/scripts/install-mcp-with-headers.sh" >/dev/null 2>&1
  cmp -s "$home/.codex/config.toml" "$WORK/form-first.toml" \
    && pass "$label: a second run leaves config.toml byte-identical" \
    || fail "$label: a second run changed config.toml"
  if [ -n "$REAL_CODEX" ]; then
    if CODEX_HOME="$home/.codex" "$REAL_CODEX" mcp list >"$WORK/codex-list.out" 2>&1; then
      pass "$label: the real codex CLI accepts the result (codex mcp list)"
    else
      fail "$label: codex mcp list refused the result: $(head -3 "$WORK/codex-list.out")"
    fi
  fi
}
REAL_CODEX=""
for d in $(printf '%s' "$PATH" | tr ':' ' '); do
  [ "$d" = "$WORK/bin" ] && continue
  if [ -x "$d/codex" ]; then REAL_CODEX="$d/codex"; break; fi
done
[ -n "$REAL_CODEX" ] || echo "  NOTE: no real codex CLI on PATH; the codex mcp list checks are skipped"

cat > "$WORK/fixture-inline.toml" <<'TOML'
model = "o3"

[mcp_servers.other]
url = "https://other.example/mcp"
env_http_headers = { "X-License-Token" = "OTHER_SERVICE_TOKEN" }

[mcp_servers.axonflow]
url = "http://old.example/api/v1/mcp-server"
http_headers = { "X-Axonflow-Client" = "codex-plugin/1.10.0" }
env_http_headers = { "X-License-Token" = "AXONFLOW_LICENSE_TOKEN", "Authorization" = "AXONFLOW_MCP_AUTHORIZATION", "X-User-Token" = "AXONFLOW_USER_TOKEN", "X-Team" = "MY_TEAM_HEADER" }

[profiles.work]
model = "gpt-5"
TOML
form_leg "inline header tables" "$WORK/fixture-inline.toml"

cat > "$WORK/fixture-dotted.toml" <<'TOML'
model = "o3"

[mcp_servers.axonflow]
url = "http://old.example/api/v1/mcp-server"
http_headers."X-Axonflow-Client" = "codex-plugin/1.10.0"
env_http_headers."X-License-Token" = "AXONFLOW_LICENSE_TOKEN"
env_http_headers."Authorization" = "AXONFLOW_MCP_AUTHORIZATION"
env_http_headers."X-User-Token" = "AXONFLOW_USER_TOKEN"
env_http_headers."X-Team" = "MY_TEAM_HEADER"

[profiles.work]
model = "gpt-5"
TOML
form_leg "dotted header keys" "$WORK/fixture-dotted.toml"

cat > "$WORK/fixture-server-inline.toml" <<'TOML'
model = "o3"

[mcp_servers]
other = { url = "https://other.example/mcp" }
axonflow = { url = "http://old.example/api/v1/mcp-server", http_headers = { "X-Axonflow-Client" = "codex-plugin/1.10.0" }, env_http_headers = { "X-License-Token" = "AXONFLOW_LICENSE_TOKEN", "Authorization" = "AXONFLOW_MCP_AUTHORIZATION", "X-User-Token" = "AXONFLOW_USER_TOKEN", "X-Team" = "MY_TEAM_HEADER" } }

[profiles.work]
model = "gpt-5"
TOML
form_leg "whole server as an inline table" "$WORK/fixture-server-inline.toml"

# 12) CRLF line endings are kept: every line still ends in CRLF, the mapping
#     line is gone, and the bytes outside the axonflow tables are unchanged.
python3 -c 'import sys; d=open(sys.argv[1],"rb").read().replace(b"\r\n",b"\n").replace(b"\n",b"\r\n"); open(sys.argv[2],"wb").write(d)' \
  "$WORK/fixture-old.toml" "$WORK/fixture-crlf.toml"
rm -rf "$WORK/crlf-home"; mkdir -p "$WORK/crlf-home/.codex"
cp "$WORK/fixture-crlf.toml" "$WORK/crlf-home/.codex/config.toml"
env -u CODEX_HOME PATH="$WORK/bin:$PATH" HOME="$WORK/crlf-home" AXONFLOW_ENDPOINT="http://agent.test:8080" \
  bash "$ROOT/scripts/install-mcp-with-headers.sh" >/dev/null 2>&1 || fail "CRLF: installer exited non-zero"
CRLF_CFG="$WORK/crlf-home/.codex/config.toml"
if python3 -c 'import sys; d=open(sys.argv[1],"rb").read(); sys.exit(0 if d.count(b"\n")==d.count(b"\r\n") and d.count(b"\n")>0 else 1)' "$CRLF_CFG"; then
  pass "CRLF: every line of the result still ends in CRLF"
else
  fail "CRLF: the result has bare LF line endings"
fi
if [ "$(python3 "$WORK/split.py" "$CRLF_CFG" outside | od -c)" = "$(python3 "$WORK/split.py" "$WORK/fixture-crlf.toml" outside | od -c)" ] \
   && ! grep -qi 'x-license-token" = "AXONFLOW_LICENSE_TOKEN' "$CRLF_CFG"; then
  pass "CRLF: mapping removed, bytes outside the axonflow tables unchanged"
else
  fail "CRLF: mapping still there or bytes outside the axonflow tables changed"
fi

# 13) - 16) Files the installer must refuse, leaving them byte-identical and
#     exiting non-zero without claiming success.
refuse_leg() { # <label> <prepare-fn> [extra env ...]
  local label="$1" prep="$2"; shift 2
  local home="$WORK/refuse-home" rc
  rm -rf "$home"; mkdir -p "$home/.codex"
  "$prep" "$home/.codex/config.toml"
  rm -f "$WORK/refuse-before"; cp -p "$home/.codex/config.toml" "$WORK/refuse-before"
  env -u CODEX_HOME PATH="$WORK/bin:$PATH" HOME="$home" AXONFLOW_ENDPOINT="http://agent.test:8080" "$@" \
    bash "$ROOT/scripts/install-mcp-with-headers.sh" >"$WORK/refuse.out" 2>&1
  rc=$?
  if [ "$rc" != "0" ] && cmp -s "$home/.codex/config.toml" "$WORK/refuse-before" \
     && ! grep -q 'MCP server registered' "$WORK/refuse.out"; then
    pass "$label: refused (exit $rc), file untouched, no success message: $(grep -m1 ERROR "$WORK/refuse.out")"
  else
    fail "$label: exit $rc, file $(cmp -s "$home/.codex/config.toml" "$WORK/refuse-before" && echo untouched || echo CHANGED), output: $(tr '\n' ' ' < "$WORK/refuse.out" | head -c 300)"
  fi
  chmod -R u+w "$home" 2>/dev/null
}
prep_bom() { printf '\xef\xbb\xbf' > "$1"; cat "$WORK/fixture-old.toml" >> "$1"; }
prep_readonly() { cp "$WORK/fixture-old.toml" "$1"; chmod 0444 "$1"; }
prep_badutf8() { cp "$WORK/fixture-old.toml" "$1"; printf '# caf\xe9\n' >> "$1"; }
refuse_leg "UTF-8 BOM" prep_bom
refuse_leg "read-only config.toml" prep_readonly
refuse_leg "invalid UTF-8" prep_badutf8

# A PATH that has everything the installer needs except python3 (and except
# codex, which the installer must no longer require).
mkdir -p "$WORK/nopy"
for d in /usr/bin /bin; do
  for f in "$d"/*; do
    b="$(basename "$f")"
    case "$b" in python3*|python|codex) continue ;; esac
    [ -e "$WORK/nopy/$b" ] || ln -s "$f" "$WORK/nopy/$b"
  done
done
ln -sf "$(command -v jq)" "$WORK/nopy/jq"
# The fake codex stays reachable here, so this leg tests python3 alone.
ln -sf "$WORK/bin/codex" "$WORK/nopy/codex"
rm -rf "$WORK/nopy-home"; mkdir -p "$WORK/nopy-home/.codex"; cp "$WORK/fixture-old.toml" "$WORK/nopy-home/.codex/config.toml"
env -i HOME="$WORK/nopy-home" PATH="$WORK/nopy" AXONFLOW_ENDPOINT="http://agent.test:8080" \
  /bin/bash "$ROOT/scripts/install-mcp-with-headers.sh" >"$WORK/nopy.out" 2>&1
NOPY_RC=$?
if [ "$NOPY_RC" != "0" ] && cmp -s "$WORK/nopy-home/.codex/config.toml" "$WORK/fixture-old.toml" \
   && ! grep -q 'MCP server registered' "$WORK/nopy.out"; then
  pass "no python3 on PATH: refused (exit $NOPY_RC), file untouched: $(grep -m1 ERROR "$WORK/nopy.out")"
else
  fail "no python3 on PATH: exit $NOPY_RC, output: $(tr '\n' ' ' < "$WORK/nopy.out" | head -c 300)"
fi

# 17) No codex CLI on PATH: the installer only edits config.toml, so it must
#     not require one.
mkdir -p "$WORK/nocodex"
for f in "$WORK/nopy"/*; do
  [ "$(basename "$f")" = codex ] && continue
  ln -s "$(readlink "$f")" "$WORK/nocodex/$(basename "$f")" 2>/dev/null
done
ln -sf "$(command -v python3)" "$WORK/nocodex/python3"
rm -rf "$WORK/nocodex-home"; mkdir -p "$WORK/nocodex-home/.codex"
env -i HOME="$WORK/nocodex-home" PATH="$WORK/nocodex" AXONFLOW_ENDPOINT="http://agent.test:8080" \
  /bin/bash "$ROOT/scripts/install-mcp-with-headers.sh" >"$WORK/nocodex.out" 2>&1 \
  && grep -q 'X-Axonflow-Client' "$WORK/nocodex-home/.codex/config.toml" 2>/dev/null \
  && pass "no codex CLI on PATH: installs anyway" \
  || fail "no codex CLI on PATH: $(tr '\n' ' ' < "$WORK/nocodex.out" | head -c 300)"

# 18) A symlinked config.toml stays a symlink, its target keeps its mode, the
#     write leaves no temp file behind, and a one-time backup of the previous
#     content is kept.
rm -rf "$WORK/link-home"; mkdir -p "$WORK/link-home/.codex" "$WORK/link-real"
cp "$WORK/fixture-old.toml" "$WORK/link-real/config.toml"; chmod 0640 "$WORK/link-real/config.toml"
ln -s "$WORK/link-real/config.toml" "$WORK/link-home/.codex/config.toml"
env -u CODEX_HOME PATH="$WORK/bin:$PATH" HOME="$WORK/link-home" AXONFLOW_ENDPOINT="http://agent.test:8080" \
  bash "$ROOT/scripts/install-mcp-with-headers.sh" >/dev/null 2>&1 || fail "symlink: installer exited non-zero"
LINK_MODE="$(stat -f '%Lp' "$WORK/link-real/config.toml" 2>/dev/null || stat -c '%a' "$WORK/link-real/config.toml")"
BACKUPS="$(ls "$WORK/link-real" | grep -c 'axonflow-backup' || true)"
STRAY="$(ls -a "$WORK/link-real" "$WORK/link-home/.codex" | grep -c '\.tmp' || true)"
if [ -L "$WORK/link-home/.codex/config.toml" ] && [ "$LINK_MODE" = "640" ] && [ "$BACKUPS" = "1" ] && [ "$STRAY" = "0" ] \
   && cmp -s "$WORK/link-real/$(ls "$WORK/link-real" | grep axonflow-backup)" "$WORK/fixture-old.toml" \
   && ! grep -q 'AXONFLOW_LICENSE_TOKEN' "$WORK/link-real/config.toml"; then
  pass "symlink: still a symlink, target mode 640, one backup of the old content, no temp file left"
else
  fail "symlink: link=$([ -L "$WORK/link-home/.codex/config.toml" ] && echo yes || echo no) mode=$LINK_MODE backups=$BACKUPS stray=$STRAY"
fi
env -u CODEX_HOME PATH="$WORK/bin:$PATH" HOME="$WORK/link-home" AXONFLOW_ENDPOINT="http://other.test:9090" \
  bash "$ROOT/scripts/install-mcp-with-headers.sh" >/dev/null 2>&1
[ "$(ls "$WORK/link-real" | grep -c 'axonflow-backup')" = "1" ] \
  && pass "symlink: a later run that changes the file keeps the single original backup" \
  || fail "symlink: a later run created another backup"

# 19) The endpoint is escaped into TOML, never pasted raw.
rm -rf "$WORK/esc-home"; mkdir -p "$WORK/esc-home/.codex"
ESC_EP='http://agent.test:8080/x"y\z'
env -u CODEX_HOME PATH="$WORK/bin:$PATH" HOME="$WORK/esc-home" AXONFLOW_ENDPOINT="$ESC_EP" \
  bash "$ROOT/scripts/install-mcp-with-headers.sh" >/dev/null 2>&1
GOT_URL="$(python3 -c 'import sys,tomllib; print(tomllib.load(open(sys.argv[1],"rb"))["mcp_servers"]["axonflow"]["url"])' "$WORK/esc-home/.codex/config.toml" 2>&1)"
[ "$GOT_URL" = "${ESC_EP}/api/v1/mcp-server" ] \
  && pass "endpoint with a quote and a backslash is escaped (url reads back exactly)" \
  || fail "endpoint escaping: got '$GOT_URL'"

# 20) An existing stdio server under the same name (`command = ...`) is not
#     ours to turn into an HTTP one: adding `url` makes codex refuse the
#     whole config. The installer refuses, changes nothing, and says why.
cat > "$WORK/fixture-stdio.toml" <<'TOML'
model = "o3"

[mcp_servers.axonflow]
command = "npx"
args = ["-y", "some-axonflow-bridge"]
TOML
prep_stdio() { cp "$WORK/fixture-stdio.toml" "$1"; }
refuse_leg "existing stdio [mcp_servers.axonflow] entry" prep_stdio
if grep -qi 'stdio' "$WORK/refuse.out"; then
  pass "existing stdio entry: the refusal names the stdio entry"
else
  fail "existing stdio entry: the refusal does not explain itself: $(tr '\n' ' ' < "$WORK/refuse.out" | head -c 300)"
fi
if [ -n "$REAL_CODEX" ]; then
  rm -rf "$WORK/stdio-home"; mkdir -p "$WORK/stdio-home/.codex"
  cp "$WORK/fixture-stdio.toml" "$WORK/stdio-home/.codex/config.toml"
  env -u CODEX_HOME PATH="$WORK/bin:$PATH" HOME="$WORK/stdio-home" AXONFLOW_ENDPOINT="http://agent.test:8080" \
    bash "$ROOT/scripts/install-mcp-with-headers.sh" >/dev/null 2>&1
  if CODEX_HOME="$WORK/stdio-home/.codex" "$REAL_CODEX" mcp list >"$WORK/codex-list.out" 2>&1; then
    pass "existing stdio entry: the real codex CLI still loads the config afterwards"
  else
    fail "existing stdio entry: codex mcp list now fails: $(head -3 "$WORK/codex-list.out")"
  fi
fi

# 21) A multi-line string inside the axonflow tables whose body has a line
#     that looks like a key the installer owns. The line editor cannot tell
#     it from a real key, so the installer must refuse rather than edit the
#     string's text.
cat > "$WORK/fixture-mlstring.toml" <<'TOML'
[mcp_servers.axonflow]
url = "http://old.example/api/v1/mcp-server"
note = """
url = "this line is part of the note"
"""

[mcp_servers.axonflow.env_http_headers]
"X-Team" = "MY_TEAM_HEADER"
TOML
prep_mlstring() { cp "$WORK/fixture-mlstring.toml" "$1"; }
refuse_leg "multi-line string with an owned-key-looking line" prep_mlstring

# 22) X-License-Token written into the STATIC http_headers table is removed
#     too, not refused forever.
cat > "$WORK/fixture-static-lic.toml" <<'TOML'
[mcp_servers.axonflow]
url = "http://old.example/api/v1/mcp-server"

[mcp_servers.axonflow.http_headers]
"X-Axonflow-Client" = "codex-plugin/1.10.0"
"X-License-Token" = "AXON-static-value"

[mcp_servers.axonflow.env_http_headers]
"X-Team" = "MY_TEAM_HEADER"
TOML
rm -rf "$WORK/static-home"; mkdir -p "$WORK/static-home/.codex"
cp "$WORK/fixture-static-lic.toml" "$WORK/static-home/.codex/config.toml"
env -u CODEX_HOME PATH="$WORK/bin:$PATH" HOME="$WORK/static-home" AXONFLOW_ENDPOINT="http://agent.test:8080" \
  bash "$ROOT/scripts/install-mcp-with-headers.sh" >"$WORK/static.out" 2>&1
STATIC_RC=$?
if [ "$STATIC_RC" = "0" ] && ! grep -qi 'x-license-token' "$WORK/static-home/.codex/config.toml"; then
  pass "a static http_headers X-License-Token is removed"
else
  fail "static http_headers X-License-Token: exit $STATIC_RC, $(tr '\n' ' ' < "$WORK/static.out" | head -c 200)"
fi

# 23) The whole server as an inline table that has no header tables yet:
#     the first run adds them, a second run changes nothing.
cat > "$WORK/fixture-server-inline-bare.toml" <<'TOML'
[mcp_servers]
axonflow = { url = "http://old.example/api/v1/mcp-server", env_http_headers = { "X-Team" = "MY_TEAM_HEADER" } }
TOML
form_leg "inline server without header tables" "$WORK/fixture-server-inline-bare.toml"

# 24) python3 3.8-3.10 (stock macOS ships 3.9) has no tomllib: the installer
#     falls back to its vendored TOML parser and must produce byte-identical
#     results to a 3.11+ run on every fixture above.
OLD_PY=""
for cand in /usr/bin/python3 python3.9 python3.10 python3.8; do
  p="$(command -v "$cand" 2>/dev/null)" || continue
  if "$p" -c 'import sys; sys.exit(0 if (3, 8) <= sys.version_info < (3, 11) else 1)' 2>/dev/null; then
    OLD_PY="$p"; break
  fi
done
if [ -z "$OLD_PY" ]; then
  echo "  NOTE: no python3 3.8-3.10 found; the no-tomllib legs are skipped"
else
  mkdir -p "$WORK/oldpy"
  ln -sf "$OLD_PY" "$WORK/oldpy/python3"
  OLD_VER="$("$OLD_PY" -c 'import sys; print("%d.%d.%d" % sys.version_info[:3])')"
  for fx in fixture-old fixture-none fixture-inline fixture-dotted fixture-server-inline fixture-server-inline-bare fixture-crlf fixture-static-lic; do
    for which in new old; do
      rm -rf "$WORK/py-$which"; mkdir -p "$WORK/py-$which/.codex"
      cp "$WORK/$fx.toml" "$WORK/py-$which/.codex/config.toml"
      if [ "$which" = old ]; then P="$WORK/oldpy:$WORK/bin:$PATH"; else P="$WORK/bin:$PATH"; fi
      env -u CODEX_HOME PATH="$P" HOME="$WORK/py-$which" AXONFLOW_ENDPOINT="http://agent.test:8080" \
        bash "$ROOT/scripts/install-mcp-with-headers.sh" >"$WORK/py-$which.out" 2>&1
      echo $? > "$WORK/py-$which.rc"
    done
    if [ "$(cat "$WORK/py-old.rc")" = "0" ] && [ "$(cat "$WORK/py-new.rc")" = "0" ] \
       && cmp -s "$WORK/py-old/.codex/config.toml" "$WORK/py-new/.codex/config.toml"; then
      pass "python $OLD_VER (no tomllib): $fx installs, byte-identical to a tomllib run"
    else
      fail "python $OLD_VER (no tomllib): $fx rc=$(cat "$WORK/py-old.rc")/$(cat "$WORK/py-new.rc"), $(tr '\n' ' ' < "$WORK/py-old.out" | head -c 200)"
    fi
  done
  for fx in fixture-stdio fixture-mlstring; do
    rm -rf "$WORK/py-old"; mkdir -p "$WORK/py-old/.codex"
    cp "$WORK/$fx.toml" "$WORK/py-old/.codex/config.toml"
    env -u CODEX_HOME PATH="$WORK/oldpy:$WORK/bin:$PATH" HOME="$WORK/py-old" AXONFLOW_ENDPOINT="http://agent.test:8080" \
      bash "$ROOT/scripts/install-mcp-with-headers.sh" >/dev/null 2>&1
    PRC=$?
    if [ "$PRC" != "0" ] && cmp -s "$WORK/py-old/.codex/config.toml" "$WORK/$fx.toml"; then
      pass "python $OLD_VER (no tomllib): $fx is refused and left untouched"
    else
      fail "python $OLD_VER (no tomllib): $fx rc=$PRC or file changed"
    fi
  done
  if ! find "$ROOT/scripts" -name __pycache__ | grep -q .; then
    pass "python $OLD_VER: the vendored parser leaves no __pycache__ in the plugin"
  else
    fail "python $OLD_VER: __pycache__ written under scripts/"
  fi
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
