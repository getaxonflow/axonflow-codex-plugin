#!/usr/bin/env bash
# Degraded mode and the local catastrophic-command guard (sourced by the hooks).
#
# When AxonFlow cannot govern a tool call for a known, user-fixable reason,
# the call RUNS with a clear warning instead of being blocked:
#   - unlinked: Hosted mode with no linked credential (never linked, or the
#     saved credential is missing, expired or unreadable);
#   - limit:    the tenant is over a Hosted limit (a 429 or a limit envelope).
# Each such call is recorded locally (axonflow_degraded_log), so it can be
# reconciled later, and the warning is shown once per session, then as a short
# reminder every AXONFLOW_DEGRADED_REMINDER_EVERY calls (default 20).
#
# The guard (axonflow_catastrophic_reason) runs in every mode, before any
# network call, and denies a small set of commands that destroy a machine:
# a recursive rm, chmod or chown of /, the home directory, /Users or a system
# directory; a filesystem format; a raw write to a disk device; a fork bomb.
# It is a seatbelt, not policy: it parses the literal command text, so an
# obfuscated command can get past it. It never runs anything.
#
# bash 3.2 compatible (macOS /bin/bash): no associative arrays, no ${x,,}.

if [ -n "${_AXONFLOW_DEGRADED_LOADED:-}" ]; then
  return 0 2>/dev/null || exit 0
fi
_AXONFLOW_DEGRADED_LOADED=1

_AXONFLOW_DEGRADED_CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/axonflow/degraded"
_AXONFLOW_DEGRADED_LOG_DIR="${AXONFLOW_CONFIG_DIR:-${HOME}/.config/axonflow}"
AXONFLOW_DEGRADED_LOG="${_AXONFLOW_DEGRADED_LOG_DIR}/degraded-audit.jsonl"

# --- catastrophic-command guard ---------------------------------------------

# _axonflow_protected_target <word>: 0 when the (quote-stripped) word names /,
# the home directory, /Users or /home or a user's home under them, or a
# system directory. Trailing "/", "/*" and "/." are ignored, so "~/" and
# "$HOME/*" count as the home directory.
_axonflow_protected_target() {
  local t="$1" home="${HOME:-}"
  while :; do
    case "$t" in
      /) break ;;
      */\*) t="${t%/\*}" ;;
      */.) t="${t%/.}" ;;
      */) t="${t%/}" ;;
      *) break ;;
    esac
    [ -n "$t" ] || { t="/"; break; }
  done
  [ "$t" = "/*" ] && t="/"
  case "$t" in
    /|"~"|"\$HOME"|"\${HOME}") return 0 ;;
    /Users|/home|/root|/Applications|/System|/Library|/opt|/opt/homebrew|/usr|/usr/local|/bin|/sbin|/etc|/var|/private|/private/var|/private/etc|/Volumes|/dev|/boot|/lib|/lib64) return 0 ;;
  esac
  if [ -n "$home" ] && [ "$home" != "/" ]; then
    [ "$t" = "${home%/}" ] && return 0
  fi
  case "$t" in
    /Users/*/*|/home/*/*) return 1 ;;
    /Users/?*|/home/?*) return 0 ;;
  esac
  return 1
}

# _axonflow_catastrophic_segment <depth> <segment>: prints a reason and
# returns 0 when one simple command (no ; | & separators) is catastrophic.
_axonflow_catastrophic_segment() {
  local depth="$1" seg="$2" w base i n recursive target rest
  local -a words
  # Quotes only group words here (the caller split on every separator), so
  # dropping them gives the words the program would receive: "-exec" and
  # '-ex''ec' both read as -exec.
  seg="${seg//\"/}"
  seg="${seg//\'/}"
  read -r -a words <<<"$seg" || true
  n=${#words[@]}
  i=0
  # Skip wrappers that run the next word as the command.
  local wrapper=""
  while [ "$i" -lt "$n" ]; do
    w="${words[$i]}"
    case "$w" in
      sudo|doas|command|nohup|nice|time|exec|builtin|env|xargs|caffeinate|timeout|gtimeout) wrapper="$w"; i=$((i + 1)) ;;
      -*)
        [ -n "$wrapper" ] || break
        # Options that take a value: skip the value too (sudo -u root, env -u X, timeout -s KILL).
        case "$wrapper:$w" in
          sudo:-u|sudo:-g|sudo:-h|sudo:-p|sudo:-C|sudo:-U|sudo:-r|sudo:-t|sudo:-D|sudo:-T|doas:-u|doas:-C|env:-u|env:-C|env:-S|env:-P|timeout:-s|timeout:-k|gtimeout:-s|gtimeout:-k|nice:-n|xargs:-I|xargs:-n|xargs:-P|xargs:-L|xargs:-s|xargs:-E|xargs:-d) i=$((i + 2)) ;;
          *) i=$((i + 1)) ;;
        esac
        ;;
      [A-Za-z_]*=*) i=$((i + 1)) ;;
      [0-9]*) case "$wrapper" in timeout|gtimeout|nice) i=$((i + 1)) ;; *) break ;; esac ;;
      *) break ;;
    esac
  done
  [ "$i" -lt "$n" ] || return 1
  base="${words[$i]##*/}"
  case "$base" in
    bash|sh|zsh|dash|ksh|fish|eval)
      [ "$depth" -lt 3 ] || return 1
      if [ "$base" = eval ]; then
        rest="${words[*]:$((i + 1))}"
      else
        rest=""
        local j=$((i + 1))
        while [ "$j" -lt "$n" ]; do
          if [ "${words[$j]}" = "-c" ] || [[ "${words[$j]}" =~ ^-[a-z]*c$ ]]; then
            rest="${words[*]:$((j + 1))}"
            break
          fi
          j=$((j + 1))
        done
      fi
      [ -n "$rest" ] || return 1
      _axonflow_catastrophic_reason_depth "$((depth + 1))" "$rest"
      return $?
      ;;
    rm|chmod|chown|chgrp)
      recursive=0; target=""
      case " ${words[*]} " in *" --no-preserve-root "*) [ "$base" = rm ] && { printf '%s' "rm --no-preserve-root"; return 0; } ;; esac
      local opts=1 k=$((i + 1))
      while [ "$k" -lt "$n" ]; do
        w="${words[$k]}"
        if [ "$opts" = 1 ] && [ "$w" = "--" ]; then opts=0
        elif [ "$opts" = 1 ] && [[ "$w" == --* ]]; then
          case "$w" in --recursive|--no-preserve-root) recursive=1 ;; esac
        elif [ "$opts" = 1 ] && [[ "$w" == -* ]] && [ "$w" != "-" ]; then
          case "$w" in -*[rR]*) recursive=1 ;; esac
        elif _axonflow_protected_target "$w"; then
          target="$w"
        fi
        k=$((k + 1))
      done
      if [ "$recursive" = 1 ] && [ -n "$target" ]; then
        printf '%s' "a recursive $base of $target"
        return 0
      fi
      ;;
    mkfs|mkfs.*|newfs|newfs_*|mke2fs|mkswap|wipefs|fdisk|sfdisk|gdisk|parted)
      printf '%s' "a disk or filesystem format ($base)"
      return 0
      ;;
    diskutil)
      case "${words[$((i + 1))]:-}" in
        eraseDisk|eraseVolume|zeroDisk|randomDisk|secureErase|partitionDisk|reformat|eraseVolume*|apfs)
          if [ "${words[$((i + 1))]:-}" != apfs ] || [[ "${words[$((i + 2))]:-}" =~ ^(deleteContainer|deleteVolume|eraseVolume)$ ]]; then
            printf '%s' "a disk erase (diskutil ${words[$((i + 1))]})"
            return 0
          fi
          ;;
      esac
      ;;
    dd)
      local k=$((i + 1))
      while [ "$k" -lt "$n" ]; do
        case "${words[$k]}" in
          of=/dev/disk*|of=/dev/rdisk*|of=/dev/sd*|of=/dev/hd*|of=/dev/nvme*|of=/dev/xvd*|of=/dev/vd*|of=/dev/mmcblk*)
            printf '%s' "a raw write to a disk device (${words[$k]})"
            return 0
            ;;
        esac
        k=$((k + 1))
      done
      ;;
    find)
      local k=$((i + 1)) root_hit="" destructive=0
      while [ "$k" -lt "$n" ]; do
        w="${words[$k]}"
        case "$w" in
          -delete) destructive=1 ;;
          -exec|-execdir|-ok|-okdir) case "${words[$((k + 1))]:-}" in rm|*/rm|shred|*/shred) destructive=1 ;; esac ;;
          -*) ;;
          *) [ -z "$root_hit" ] && _axonflow_protected_target "$w" && root_hit="$w" ;;
        esac
        k=$((k + 1))
      done
      if [ "$destructive" = 1 ] && [ -n "$root_hit" ]; then
        printf '%s' "a find that deletes under $root_hit"
        return 0
      fi
      ;;
  esac
  return 1
}

_axonflow_catastrophic_reason_depth() {
  local depth="$1" cmd="$2" squeezed seg
  squeezed=$(printf '%s' "$cmd" | tr -d ' \t')
  case "$squeezed" in
    *':(){:|:&};:'*|*':(){:|:};:'*) printf '%s' "a fork bomb"; return 0 ;;
  esac
  if printf '%s' "$cmd" | LC_ALL=C grep -Eq '>[[:space:]]*/dev/(r?disk[0-9]|sd[a-z]|hd[a-z]|nvme[0-9]|xvd[a-z]|vd[a-z]|mmcblk[0-9])'; then
    printf '%s' "a raw write to a disk device"
    return 0
  fi
  # ${HOME} would be cut apart by the brace split below: name it $HOME first.
  cmd="${cmd//\$\{HOME\}/\$HOME}"
  # One simple command per line: split on every separator and substitution.
  while IFS= read -r seg; do
    [ -n "$seg" ] || continue
    if _axonflow_catastrophic_segment "$depth" "$seg"; then
      return 0
    fi
  done <<EOF
$(printf '%s\n' "$cmd" | tr ';|&`(){}\r' '\n\n\n\n\n\n\n\n\n' | sed -e 's/\$$//' -e 's/^[[:space:]]*[!]//')
EOF
  return 1
}

# axonflow_shell_command <tool_name> <tool_input_json>: prints the command a
# Codex shell tool (Bash, exec_command, shell) will run, and returns 1 for any
# other tool. The command is .cmd or .command; an argv array is joined with
# spaces, so ["bash","-lc","rm -rf ~"] reads as bash -lc rm -rf ~.
axonflow_shell_command() {
  local tool="$1" input="$2" cmd
  case "$tool" in Bash|exec_command|shell) ;; *) return 1 ;; esac
  cmd=$(printf '%s' "$input" | jq -r '(.cmd // .command // empty) | if type == "array" then map(tostring) | join(" ") else tostring end' 2>/dev/null) || return 1
  [ -n "$cmd" ] || return 1
  printf '%s' "$cmd"
}

# axonflow_catastrophic_reason <tool_name> <tool_input_json>: prints the
# reason and returns 0 when the call is catastrophic. Only shell tools are
# checked.
axonflow_catastrophic_reason() {
  local tool="$1" input="$2" cmd
  cmd=$(axonflow_shell_command "$tool" "$input") || return 1
  [ -n "$cmd" ] || return 1
  _axonflow_catastrophic_reason_depth 0 "$cmd"
}

# --- local audit log -------------------------------------------------------

# axonflow_degraded_log <kind> <detail> <tool_name> <statement> <session_id> <cwd>
# Appends one JSON line to ~/.config/axonflow/degraded-audit.jsonl (0600,
# directory 0700; AXONFLOW_CONFIG_DIR is honored), so calls that ran without
# governance can be reconciled later. <kind> is unlinked, limit or seatbelt;
# <statement> is what the hook sends to check_policy: only its SHA-256 and its
# first 500 characters are kept. Append-only: the plugin never rotates or
# deletes this file. Never fails the hook.
axonflow_degraded_log() {
  local kind="$1" detail="$2" tool="$3" statement="$4" sid="$5" cwd="$6" line sha
  (
    umask 077
    mkdir -p "$_AXONFLOW_DEGRADED_LOG_DIR" 2>/dev/null && chmod 0700 "$_AXONFLOW_DEGRADED_LOG_DIR" 2>/dev/null
    sha=$(printf '%s' "$statement" | { shasum -a 256 2>/dev/null || sha256sum 2>/dev/null; } | awk '{print $1}')
    line=$(jq -cn \
      --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --arg client "${AXONFLOW_CLIENT_HEADER:-codex-plugin}" \
      --arg kind "$kind" --arg detail "$detail" --arg tool "$tool" \
      --arg sid "$sid" --arg cwd "$cwd" --arg sha "$sha" \
      --arg head "$(printf '%s' "$statement" | cut -c1-500 | head -c 2000)" \
      '{ts: $ts, client: $client, kind: $kind, detail: $detail, tool_name: $tool, session_id: $sid, cwd: $cwd, statement_sha256: $sha, statement_head: $head}' 2>/dev/null) || exit 0
    printf '%s\n' "$line" >>"$AXONFLOW_DEGRADED_LOG" 2>/dev/null
    chmod 0600 "$AXONFLOW_DEGRADED_LOG" 2>/dev/null
  ) || true
}

# --- once-per-session warning ----------------------------------------------

# axonflow_degraded_notice_due <kind> <session_id>: prints "full" for the
# first call of a session, "short" every Nth call after it, nothing otherwise.
axonflow_degraded_notice_due() {
  local kind="$1" sid="$2" key file n every
  every="${AXONFLOW_DEGRADED_REMINDER_EVERY:-20}"
  [[ "$every" =~ ^[1-9][0-9]{0,4}$ ]] || every=20
  key=$(printf '%s' "$sid" | tr -cd 'A-Za-z0-9_-' | cut -c1-80)
  [ -n "$key" ] || key="nosession-$(date -u +%Y-%m-%d)"
  file="${_AXONFLOW_DEGRADED_CACHE}/${kind}-${key}"
  (umask 077 && mkdir -p "$_AXONFLOW_DEGRADED_CACHE") 2>/dev/null
  n=$(awk 'NR==1 {print $1}' "$file" 2>/dev/null)
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  n=$((n + 1))
  (umask 077 && printf '%s\n' "$n" >"$file") 2>/dev/null
  if [ "$n" -eq 1 ]; then
    echo full
  elif [ $(((n - 1) % every)) -eq 0 ]; then
    echo short
  fi
}

# axonflow_degraded_mark_shown <kind> <session_id>: the SessionStart hook
# already showed the full warning, so the first tool call does not repeat it.
axonflow_degraded_mark_shown() {
  local kind="$1" sid="$2" key file
  key=$(printf '%s' "$sid" | tr -cd 'A-Za-z0-9_-' | cut -c1-80)
  [ -n "$key" ] || key="nosession-$(date -u +%Y-%m-%d)"
  file="${_AXONFLOW_DEGRADED_CACHE}/${kind}-${key}"
  (umask 077 && mkdir -p "$_AXONFLOW_DEGRADED_CACHE" && printf '1\n' >"$file") 2>/dev/null
}

# --- messages ---------------------------------------------------------------

# axonflow_link_command: the exact command that links this installation.
axonflow_link_command() {
  local dir
  dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)"
  printf 'node "%s/hosted-link.mjs"' "$dir"
}

# The warning texts are shared with the Claude Code, Cursor and OpenClaw plugins.
axonflow_unlinked_message() {
  printf '%s' "AxonFlow governance is OFF for this session: this install is not linked to an AxonFlow account (or its saved credential is missing, expired or unreadable). Tool calls are allowed, except a local catastrophic-command check, and they are logged locally to ${AXONFLOW_DEGRADED_LOG}. To turn governance on, link it (needs a Hosted account, https://portal.try.getaxonflow.com/hosted/start): $(axonflow_link_command)."
}

axonflow_unlinked_reminder() {
  printf '%s' "AxonFlow governance is still OFF (not linked). Link it: $(axonflow_link_command)."
}

# axonflow_limit_fact_plain <limit_type>: what ran out, without tier wording
# (a paid tenant hits these limits too).
axonflow_limit_fact_plain() {
  case "$1" in
    per_minute)               printf '%s' "the per-minute request limit was reached" ;;
    daily_quota)              printf '%s' "the daily governed-event limit is used up" ;;
    monthly_governed_events)  printf '%s' "the monthly governed-event allowance is used up" ;;
    *)                        printf '%s' "an AxonFlow request limit was reached ($(printf '%s' "$1" | tr -cd 'a-z_' | cut -c1-40))" ;;
  esac
}

# axonflow_limit_reset_text <limit_type> <deadline_epoch>: when it resets.
axonflow_limit_reset_text() {
  local type="$1" deadline="$2" now y m
  now=$(date -u +%s)
  if [ "$type" = monthly_governed_events ]; then
    y=$(date -u +%Y); m=$(date -u +%m); m=$((10#$m + 1))
    if [ "$m" -gt 12 ]; then m=1; y=$((y + 1)); fi
    printf 'the start of next month (%04d-%02d-01T00:00:00Z)' "$y" "$m"
  elif [[ "$deadline" =~ ^[0-9]+$ ]] && [ "$deadline" -gt "$now" ] && [ $((deadline - now)) -le 600 ]; then
    printf 'about %s seconds from now' "$((deadline - now))"
  elif [[ "$deadline" =~ ^[0-9]+$ ]] && [ "$deadline" -gt "$now" ]; then
    printf '%s' "$(date -u -r "$deadline" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$deadline" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"
  else
    printf 'the limit resets'
  fi
}

axonflow_limit_message() {
  local type="$1" deadline="$2"
  printf '%s' "AxonFlow governance is OFF until $(axonflow_limit_reset_text "$type" "$deadline"): $(axonflow_limit_fact_plain "$type"). Tool calls are allowed, except a local catastrophic-command check, and they are logged locally to ${AXONFLOW_DEGRADED_LOG}."
}

axonflow_limit_reminder() {
  printf '%s' "AxonFlow governance is still OFF until $(axonflow_limit_reset_text "$1" "$2") ($(printf '%s' "$1" | tr -cd 'a-z_' | cut -c1-40))."
}

axonflow_seatbelt_reason() {
  printf '%s' "AxonFlow seatbelt: blocked a catastrophic command ($1). This check runs locally and stays on even when AxonFlow governance is degraded."
}

# --- recovery from inside a session ----------------------------------------

# Codex has no command that disables a plugin, and a running Codex session
# keeps the hooks it loaded. So the hooks read a local off switch on every
# call: scripts/axonflow-off.sh writes it (off), removes it (on) or reports it
# (status). While it is present both hooks stand down at once.
_AXONFLOW_OFF_FILE="${_AXONFLOW_DEGRADED_LOG_DIR}/codex-governance-off"

# axonflow_off_command: the exact command that turns AxonFlow off.
axonflow_off_command() {
  local dir
  dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)"
  printf 'bash "%s/axonflow-off.sh" off' "$dir"
}

# axonflow_governance_off: 0 while the off switch is set.
axonflow_governance_off() {
  [ -f "$_AXONFLOW_OFF_FILE" ]
}

# axonflow_host_management_command <tool_name> <tool_input_json>: 0 when the
# call is exactly one command on a fixed allow-list, which runs with no policy
# check so a session can always see the plugin's state or link it:
#   - `codex plugin list`, `codex mcp list` (the bare `codex` on PATH only);
#   - `[bash|sh] <this plugin>/scripts/axonflow-off.sh on|status` at its
#     exact path (turning governance ON or reading the switch);
#   - `node <this plugin>/scripts/hosted-link.mjs` with no argument or
#     `--help` (with no argument it refuses to replace a credential).
# An exact match only: no separator, substitution, glob, other path or other
# argument. Turning governance OFF is never on this list
# (axonflow_governance_off_reason).
axonflow_host_management_command() {
  local tool="$1" input="$2" cmd dir w
  local -a words=()
  cmd=$(axonflow_shell_command "$tool" "$input") || return 1
  case "$cmd" in *[\;\&\|\`\$\(\)\{\}\<\>\*\?\~\\]*|*$'\n'*|*$'\r'*) return 1 ;; esac
  read -r -a words <<<"$cmd"
  for w in "${!words[@]}"; do
    case "${words[$w]}" in \"*\"|\'*\') words[w]="${words[$w]:1:${#words[$w]}-2}" ;; esac
  done
  dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)"
  case "${#words[@]}:${words[*]}" in
    "3:codex plugin list"|"3:codex mcp list") return 0 ;;
    "2:node $dir/hosted-link.mjs"|"3:node $dir/hosted-link.mjs --help") return 0 ;;
    "2:$dir/axonflow-off.sh on"|"2:$dir/axonflow-off.sh status") return 0 ;;
    "3:bash $dir/axonflow-off.sh on"|"3:bash $dir/axonflow-off.sh status") return 0 ;;
    "3:sh $dir/axonflow-off.sh on"|"3:sh $dir/axonflow-off.sh status") return 0 ;;
  esac
  return 1
}

# axonflow_governance_off_reason <tool_name> <tool_input_json>: prints why and
# returns 0 when a shell command would turn AxonFlow governance off or point
# it elsewhere: the off switch (`axonflow-off.sh off`, or its file), the
# plugin's uninstall script, `codex plugin|mcp remove` of AxonFlow, an edit to
# Codex's hooks.json or config.toml or to this plugin's files, or a re-link
# with --replace, --endpoint or --portal. Codex 0.174 refuses
# permissionDecision "ask" from a PreToolUse hook, so such a command is
# denied, and the deny names the command for the person to run themselves.
# Matched on the whole command text (quotes and backslashes removed), so it
# is found inside `bash -c`, `eval` or a chain.
axonflow_governance_off_reason() {
  local cmd text dir write='(^|[^a-z_-])(rm|mv|cp|ln|chmod|chown|sed|perl|tee|truncate|touch|install|dd|python3?|node|ruby)([^a-z_-]|$)|>'
  cmd=$(axonflow_shell_command "$1" "$2") || return 1
  text=$(printf '%s' "$cmd" | tr -d "\"'\\\\")
  dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)"
  if printf '%s' "$text" | grep -Eq 'axonflow-off\.sh[^;&|]*(^|[^a-z])off([^a-z]|$)'; then
    printf 'it turns AxonFlow governance off'; return 0
  fi
  if printf '%s' "$text" | grep -q 'codex-governance-off'; then
    printf 'it touches the AxonFlow off switch'; return 0
  fi
  if printf '%s' "$text" | grep -Eq '(^|/)uninstall\.sh' && printf '%s' "$text" | grep -Fq "$dir"; then
    printf 'it uninstalls the AxonFlow plugin'; return 0
  fi
  if printf '%s' "$text" | grep -Eq '(^|[^a-z_-])codex[[:space:]]+(plugin|mcp)[[:space:]]+remove([^a-z]|$)' && printf '%s' "$text" | grep -qi 'axonflow'; then
    printf 'it removes AxonFlow from Codex'; return 0
  fi
  if printf '%s' "$text" | grep -Eq '\.codex/(hooks\.json|config\.toml)' && printf '%s' "$text" | grep -Eq "$write"; then
    printf "it changes Codex's hook configuration"; return 0
  fi
  if printf '%s' "$text" | grep -Fq "$dir" && printf '%s' "$text" | grep -Eq "$write" \
    && ! printf '%s' "$text" | grep -Eq "^node $dir/hosted-link\.mjs( --help)?\$"; then
    printf 'it changes the installed AxonFlow plugin'; return 0
  fi
  if printf '%s' "$text" | grep -q 'hosted-link\.mjs' && printf '%s' "$text" | grep -Eq -- '--(replace|endpoint|portal)([^a-z]|$)'; then
    printf 'it re-links AxonFlow to another account or endpoint'; return 0
  fi
  return 1
}

# axonflow_governance_off_deny <reason>: the deny text. It names the exact
# command for the person to run in their own terminal.
axonflow_governance_off_deny() {
  printf '%s' "AxonFlow: this command needs you, not the agent, because $1. Codex cannot ask for approval from a hook, so it is blocked. To turn AxonFlow governance off, run this yourself in a terminal: $(axonflow_off_command)"
}

# axonflow_recovery_hint: appended to every remaining deny.
axonflow_recovery_hint() {
  printf '%s' " To turn AxonFlow off, run this yourself in a terminal (the agent cannot): $(axonflow_off_command)"
}

# axonflow_plausible_deadline <limit_type>: the throttle stamp's deadline,
# printed only when the stamp is for this limit and not further away than
# that limit can be (per_minute: 120 s; any other: 32 days). The stamp only
# words the warning: it never decides whether a call is checked.
axonflow_plausible_deadline() {
  local f="${_AXONFLOW_THROTTLE_FILE:-${XDG_CACHE_HOME:-$HOME/.cache}/axonflow/throttle-until}" epoch type now max
  read -r epoch type _ <"$f" 2>/dev/null || return 0
  [[ "$epoch" =~ ^[0-9]{1,12}$ ]] || return 0
  [ "$type" = "$1" ] || return 0
  now=$(date -u +%s)
  max=2764800; [ "$1" = per_minute ] && max=120
  [ "$epoch" -gt "$now" ] && [ $((epoch - now)) -le "$max" ] && printf '%s' "$epoch"
  return 0
}

# Hosted answered 402: no active plan.
axonflow_payment_message() {
  printf '%s' "AxonFlow governance is OFF: this Hosted account has no active plan. Tool calls are allowed, except a local catastrophic-command check, and they are logged locally to ${AXONFLOW_DEGRADED_LOG}. To turn governance on, complete checkout in the Hosted Portal: https://portal.try.getaxonflow.com/hosted/start."
}
axonflow_payment_reminder() {
  printf '%s' "AxonFlow governance is still OFF (no active Hosted plan). Complete checkout: https://portal.try.getaxonflow.com/hosted/start."
}

# --- limit stamps -------------------------------------------------------------

# axonflow_throttle_deadline: the epoch deadline in the shared throttle file.
axonflow_throttle_deadline() {
  awk 'NR==1 {print $1}' "${_AXONFLOW_THROTTLE_FILE:-${XDG_CACHE_HOME:-$HOME/.cache}/axonflow/throttle-until}" 2>/dev/null
}

# axonflow_system_message <text>: one hook JSON document that shows <text> to
# the user and leaves the decision to Codex's normal approval flow (Codex's
# hook output schema, pre-tool-use.command.output, carries systemMessage).
axonflow_system_message() {
  jq -cn --arg m "$1" '{systemMessage: $m}'
}
