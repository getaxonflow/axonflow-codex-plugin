#!/usr/bin/env bash
# Shared helper: read and write the plugin's ~/.codex/axonflow.toml.
#
# Sourced by recover.sh. Pure shell, no jq required (TOML parsing is a
# single regex on one well-formed line).
#
# The file used to carry a license_token key for a paid plugin tier. That
# tier is retired: Hosted Starter, the paid Hosted plan, is read from the
# linked account, and the plugin never sends a licence token. A leftover
# license_token line is ignored, and recover.sh drops it the next time it
# rewrites the file.

# Path to the canonical config file. Override AXONFLOW_CODEX_CONFIG for tests.
_axonflow_codex_config_path() {
  printf '%s' "${AXONFLOW_CODEX_CONFIG:-$HOME/.codex/axonflow.toml}"
}

# Read a single string-valued top-level TOML key from the config file.
# Usage: _axonflow_toml_get_string <key>
# Echoes the value (without surrounding quotes) on stdout, empty on miss.
#
# Format accepted: key = "value"   or   key = 'value'   (single line, top-level).
# Whitespace around = is tolerated. # comment lines are ignored. The value
# itself MUST NOT contain unescaped quotes — the recovery writer enforces
# this at write time so reading is safe.
_axonflow_toml_get_string() {
  local key="$1"
  local file
  file=$(_axonflow_codex_config_path)
  [ -f "$file" ] || return 0
  # Match: ^<key> = "value" or ^<key> = 'value', allowing optional leading ws
  # for tolerance with hand-edited files. Strip comments after the value.
  # Portable across BSD awk (macOS) and gawk (Linux): use sub() rather than
  # gawk's match()-with-array form which BSD awk doesn't support.
  awk -v k="$key" '
    /^[[:space:]]*#/ {next}
    /^[[:space:]]*\[.*\]/ {in_section=1; next}
    in_section {next}
    {
      line=$0
      # Try double-quoted first.
      pattern_dq="^[[:space:]]*" k "[[:space:]]*=[[:space:]]*\"[^\"]*\"[[:space:]]*$"
      if (line ~ pattern_dq) {
        sub("^[[:space:]]*" k "[[:space:]]*=[[:space:]]*\"", "", line)
        sub("\"[[:space:]]*$", "", line)
        print line; exit
      }
      # Then single-quoted.
      pattern_sq="^[[:space:]]*" k "[[:space:]]*=[[:space:]]*'\''[^'\'']*'\''[[:space:]]*$"
      if (line ~ pattern_sq) {
        sub("^[[:space:]]*" k "[[:space:]]*=[[:space:]]*'\''", "", line)
        sub("'\''[[:space:]]*$", "", line)
        print line; exit
      }
    }
  ' "$file" 2>/dev/null
}

# Persist a fresh recovery credential set into ~/.codex/axonflow.toml.
# Atomic write (temp + rename), 0600 mode, 0700 parent dir.
# Usage: axonflow_persist_recovery <tenant_id> <secret> <endpoint> <email>
# Returns 0 on success, 1 on failure (caller surfaces the error).
axonflow_persist_recovery() {
  local tenant_id="$1" secret="$2" endpoint="$3" email="$4"
  local file
  file=$(_axonflow_codex_config_path)
  local dir
  dir=$(dirname "$file")
  mkdir -p "$dir" 2>/dev/null || return 1
  chmod 0700 "$dir" 2>/dev/null || true

  # Refuse to write a value containing a double-quote — the reader assumes
  # values don't contain unescaped quotes. axonflow-billing-issued secrets
  # are URL-safe base64 + hex so this should never happen, but defending
  # the invariant prevents silent corruption.
  case "$tenant_id$secret$endpoint$email" in
    *\"*) return 1 ;;
  esac

  local tmp="${file}.tmp.$$"
  {
    printf '# AxonFlow Codex plugin config\n'
    printf '# Written by scripts/recover.sh — safe to hand-edit.\n'
    printf '# Required keys for self-hosted: tenant_id, secret, endpoint.\n'
    printf '# Optional: email (audit trail).\n'
    printf '\n'
    printf 'tenant_id = "%s"\n' "$tenant_id"
    printf 'secret = "%s"\n' "$secret"
    printf 'endpoint = "%s"\n' "$endpoint"
    printf 'email = "%s"\n' "$email"
    # A license_token line from a retired plugin tier is not carried over.
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  chmod 0600 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$file" 2>/dev/null || { rm -f "$tmp"; return 1; }
  return 0
}
