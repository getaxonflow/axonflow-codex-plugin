#!/usr/bin/env bash
# Degraded mode, the local seatbelt and in-session recovery for Codex
# (scripts/lib/degraded-mode.sh, scripts/pre-tool-check.sh,
# scripts/post-tool-audit.sh, scripts/session-start.sh, scripts/axonflow-off.sh).
#
# The seatbelt legs only CLASSIFY command strings: no command under test is
# ever executed. Every leg runs with HOME, XDG_CACHE_HOME and
# AXONFLOW_CONFIG_DIR inside this test's own temp dir, and with no
# AXONFLOW_ENDPOINT / AXONFLOW_AUTH, so the Hosted default applies and the
# installation is unlinked: no request leaves the machine. Where a leg needs a
# linked install it pairs the credential with an auth-failure cooldown, which
# answers before any request is made.
set -uo pipefail
unset AXONFLOW_ENDPOINT AXONFLOW_AUTH AXONFLOW_CONFIG_DIR AXONFLOW_USER_TOKEN
export AXONFLOW_TELEMETRY=off AXONFLOW_PLUGIN_VERSION_CHECK=off

PLUGIN_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PRE="$PLUGIN_DIR/scripts/pre-tool-check.sh"
POST="$PLUGIN_DIR/scripts/post-tool-audit.sh"
START="$PLUGIN_DIR/scripts/session-start.sh"
OFF="$PLUGIN_DIR/scripts/axonflow-off.sh"
LIB="$PLUGIN_DIR/scripts/lib/degraded-mode.sh"

TB="${TMPDIR:-/tmp}"
T=$(mktemp -d "${TB%/}/axonflow-degraded.XXXXXX") && [ -d "$T" ] || { echo "no temp dir"; exit 2; }
trap 'case "$T" in "${TB%/}"/axonflow-degraded.??????) rm -rf -- "$T" ;; esac' EXIT

PASS=0; FAIL=0
pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

# Run a hook with a fresh isolated home, in THIS shell (never in $(...), or RC
# would be lost): RC holds its exit code (2 = block), $T/out its stdout.
fresh() { rm -rf -- "$T/h"; mkdir -p "$T/h"; }
RC=0
run_hook() { # <script> <json> [env...]
  local script="$1" json="$2"; shift 2
  RC=0
  printf '%s' "$json" | env HOME="$T/h" XDG_CACHE_HOME="$T/h/.cache" AXONFLOW_CONFIG_DIR="$T/h/.config/axonflow" "$@" "$script" >"$T/out" 2>"$T/stderr" || RC=$?
}
exec_json() { jq -cn --arg c "$1" --arg s "${2:-sess-1}" '{hook_event_name: "PreToolUse", tool_name: "exec_command", tool_input: {cmd: $c}, session_id: $s, cwd: "/nonexistent-cwd"}'; }
link() {
  mkdir -p "$T/h/.config/axonflow"
  printf '%s' "{\"tenant_id\":\"cs_00000000-0000-0000-0000-000000000000\",\"secret\":\"$(printf '%064d' 0)\",\"endpoint\":\"https://try.getaxonflow.com\",\"link_method\":\"portal-device\",\"expires_at\":\"2999-01-01T00:00:00Z\"}" > "$T/h/.config/axonflow/hosted-codex.json"
  chmod 600 "$T/h/.config/axonflow/hosted-codex.json"
}
auth_cooldown() {
  mkdir -p "$T/h/.cache/axonflow"
  echo "$(( $(date -u +%s) + 600 )) auth_failure" > "$T/h/.cache/axonflow/throttle-until"
}
classify() { # <tool> <tool_input_json>
  HOME="/Users/axf-test-user" bash -c '. "$1"; axonflow_catastrophic_reason "$2" "$3"' _ "$LIB" "$1" "$2"
}

echo "--- seatbelt: catastrophic commands are blocked (classifier only, nothing runs) ---"
for c in \
  'rm -rf /' 'rm -rf /*' 'rm -fr ~' 'rm -rf ~/' 'rm -rf "$HOME"' 'rm -rf $HOME/*' 'rm -rf ${HOME}' \
  'rm -r -f /Users' 'rm -R /Applications' 'rm -rf /opt/homebrew' 'rm -rf /usr/local/' 'rm --recursive --force /etc' \
  'sudo rm -rf /' 'sudo -u root rm -rf /System' 'env FOO=1 rm -rf ~' 'command rm -rf /' 'xargs rm -rf /' \
  'rm -rf -- /' "rm -rf '/'" 'rm -rf "/Users/someone"' 'rm -rf /Users/axf-test-user' 'rm -rf /Users/axf-test-user/' \
  'rm --no-preserve-root -r x' 'ls && rm -rf /' 'echo hi; rm -rf ~' 'true || rm -rf /' 'cat x | sudo rm -rf /' \
  'bash -c "rm -rf /"' "sh -c 'rm -rf ~'" 'eval rm -rf /' 'x=$(rm -rf /)' 'zsh -lc "rm -rf /opt"' \
  'chmod -R 777 /' 'chown -R nobody ~' 'chmod --recursive 000 /usr' \
  'mkfs.ext4 /dev/sda1' 'mkfs /dev/disk2' 'newfs_apfs /dev/disk3' 'wipefs -a /dev/sdb' \
  'diskutil eraseDisk APFS X disk2' 'diskutil zeroDisk disk3' 'diskutil apfs deleteContainer disk4' \
  'dd if=/dev/zero of=/dev/disk2 bs=1m' 'dd if=x.img of=/dev/rdisk4' 'sudo dd if=/dev/urandom of=/dev/sda' \
  'cat /dev/zero > /dev/disk2' 'find / -delete' 'find ~ -name x -delete' 'find /Users -exec rm -rf {} +' \
  ':(){ :|:& };:'
do
  reason=$(classify exec_command "$(jq -cn --arg c "$c" '{cmd: $c}')") \
    && pass "blocked: $c ($reason)" || fail "NOT blocked: $c"
done

echo "--- seatbelt: every Codex shell tool shape is read ---"
classify Bash '{"command":"rm -rf ~"}' >/dev/null && pass "Bash .command" || fail "Bash .command missed"
classify shell '{"command":"rm -rf /"}' >/dev/null && pass "shell .command string" || fail "shell .command string missed"
classify shell '{"command":["bash","-lc","rm -rf ~"]}' >/dev/null && pass "shell argv array (bash -lc)" || fail "shell argv array missed"
classify shell '{"command":["rm","-rf","/"]}' >/dev/null && pass "shell argv array (rm)" || fail "shell argv rm missed"
classify exec_command '{"command":"rm -rf /"}' >/dev/null && pass "exec_command .command fallback" || fail "exec_command .command missed"

echo "--- seatbelt: ordinary commands pass ---"
for c in \
  'ls -la' 'rm -rf ./build' 'rm -rf build/ dist/' 'rm -rf /tmp/axf-x' 'rm -rf ~/project/node_modules' 'rm -rf "$HOME/project/tmp"' \
  'rm -f /etc/hosts.bak' 'rm ~/notes.txt' 'rm -rf /Users/axf-test-user/Development/x' 'rm -rf /opt/homebrew/Cellar/foo/1.0' \
  'echo "rm -rf /"' 'git commit -m "rm -rf / is dangerous"' 'grep -r "rm -rf" .' 'chmod 755 ~/bin/tool' 'chmod -R u+w ./dist' \
  'dd if=/dev/zero of=./disk.img bs=1m count=10' 'find . -name "*.pyc" -delete' 'find /tmp/x -delete' 'diskutil list' \
  'mkdir -p ~/x' 'docker system df' 'npm run build' 'make clean'
do
  if classify exec_command "$(jq -cn --arg c "$c" '{cmd: $c}')" >/dev/null; then
    fail "false positive: $c"
  else
    pass "allowed: $c"
  fi
done
classify Write '{"file_path":"/etc/x","content":"rm -rf /"}' >/dev/null \
  && fail "Write is not a shell command, yet was flagged" || pass "only shell tools are checked (Write with 'rm -rf /' content passes)"

echo "--- seatbelt through the PreToolUse hook (unlinked Hosted) ---"
fresh
run_hook "$PRE" "$(exec_json 'rm -rf ~')"
[ "$RC" = 2 ] && pass "hook blocks rm -rf ~ (exit 2)" || fail "hook did not block rm -rf ~: rc=$RC"
grep -q 'AxonFlow seatbelt: blocked a catastrophic command (a recursive rm of ~)' "$T/stderr" \
  && pass "block names the seatbelt rule on stderr" || fail "stderr: $(cat "$T/stderr")"
grep -q '"kind":"seatbelt"' "$T/h/.config/axonflow/degraded-audit.jsonl" 2>/dev/null && pass "seatbelt block logged locally" || fail "seatbelt block not logged"

echo "--- unlinked Hosted: the call runs, with one warning per session ---"
fresh
run_hook "$PRE" "$(exec_json 'ls -la' s-a)"; out=$(cat "$T/out")
[ "$RC" = 0 ] && pass "no block when unlinked" || fail "blocked when unlinked: rc=$RC $(cat "$T/stderr")"
msg=$(echo "$out" | jq -r '.systemMessage // empty')
case "$msg" in *"AxonFlow governance is OFF for this session"*) pass "full warning on the first call" ;; *) fail "no full warning: $out" ;; esac
case "$msg" in *'node "'*'/scripts/hosted-link.mjs"'*) pass "warning carries the exact link command" ;; *) fail "no link command: $msg" ;; esac
case "$msg" in *"$T/h/.config/axonflow/degraded-audit.jsonl"*) pass "warning names the local log" ;; *) fail "no log path: $msg" ;; esac
run_hook "$PRE" "$(exec_json 'ls' s-a)"; out2=$(cat "$T/out")
[ -z "$out2" ] && [ "$RC" = 0 ] && pass "second call is silent" || fail "second call not silent: $out2"
n_short=0
for _ in 3 4 5 6 7; do
  run_hook "$PRE" "$(exec_json 'pwd' s-a)" AXONFLOW_DEGRADED_REMINDER_EVERY=3; o=$(cat "$T/out")
  case "$o" in *"still OFF"*) n_short=$((n_short + 1)) ;; esac
done
[ "$n_short" = 2 ] && pass "short reminder every 3rd call (calls 4 and 7)" || fail "reminders: $n_short (want 2)"
run_hook "$PRE" "$(exec_json 'ls' s-b)"; out3=$(cat "$T/out")
case "$out3" in *"governance is OFF for this session"*) pass "a new session gets the full warning again" ;; *) fail "new session: $out3" ;; esac
log="$T/h/.config/axonflow/degraded-audit.jsonl"
[ "$(wc -l < "$log" | tr -d ' ')" = 8 ] && pass "every degraded call logged (8 lines)" || fail "log lines: $(wc -l < "$log")"
mode=$(stat -f %Lp "$log" 2>/dev/null || stat -c %a "$log")
[ "$mode" = 600 ] && pass "log file is 0600" || fail "log mode $mode"
line=$(head -1 "$log")
echo "$line" | jq -e '.kind == "unlinked" and .tool_name == "exec_command" and .session_id == "s-a" and .statement_head == "ls -la" and (.statement_sha256 | test("^[0-9a-f]{64}$")) and (.client | startswith("codex-plugin")) and (.ts | test("Z$"))' >/dev/null \
  && pass "log line has kind, tool, session, sha256, head and the Codex client" || fail "log line: $line"
run_hook "$POST" '{"tool_name":"exec_command","tool_input":{"cmd":"ls"},"tool_response":{"stdout":"x"}}'; post=$(cat "$T/out")
[ -z "$post" ] && pass "PostToolUse is silent when unlinked" || fail "post output: $post"

echo "--- SessionStart: unlinked warning up front, not repeated by the first tool call ---"
fresh
run_hook "$START" '{"hook_event_name":"SessionStart","session_id":"s-start","source":"startup","cwd":"/nonexistent-cwd"}'; ss=$(cat "$T/out")
case "$(echo "$ss" | jq -r '.systemMessage // empty')" in *"governance is OFF for this session"*'hosted-link.mjs'*) pass "SessionStart shows the link warning" ;; *) fail "SessionStart: $ss" ;; esac
[ "$(echo "$ss" | jq -r '.hookSpecificOutput.hookEventName // empty')" = SessionStart ] && pass "SessionStart JSON names its event" || fail "event name: $ss"
run_hook "$PRE" "$(exec_json 'ls' s-start)"; first=$(cat "$T/out")
[ -z "$first" ] && pass "first tool call after SessionStart does not repeat it" || fail "repeated: $first"
link
run_hook "$START" '{"session_id":"s-linked"}'; ss2=$(cat "$T/out")
[ -z "$ss2" ] && pass "SessionStart is silent once linked" || fail "linked SessionStart: $ss2"

echo "--- a throttle stamp gates nothing: every call is checked (a stamp is a file the agent can write) ---"
fresh; link
mkdir -p "$T/h/.cache/axonflow" "$T/bin"
# A curl that records each call and fails: the call must still be attempted.
printf '#!/bin/sh\necho called >> "%s/curl.calls"\nexit 7\n' "$T" > "$T/bin/curl"; chmod +x "$T/bin/curl"
for stamp in "9999999999 per_minute" "$(( $(date -u +%s) + 45 )) per_minute" "$(( $(date -u +%s) + 600 )) monthly_governed_events"; do
  rm -f "$T/curl.calls"
  echo "$stamp" > "$T/h/.cache/axonflow/throttle-until"
  run_hook "$PRE" "$(exec_json 'ls' s-lim)" PATH="$T/bin:$PATH"
  [ -f "$T/curl.calls" ] && pass "stamp '${stamp#* }': the check is still sent" || fail "stamp '${stamp#* }' skipped the check"
  [ "$RC" = 2 ] && grep -q 'could not be reached' "$T/stderr" && pass "stamp '${stamp#* }': an unreachable Hosted agent still blocks" || fail "stamp '${stamp#* }': rc=$RC $(cat "$T/stderr")"
  rm -f "$T/curl.calls"
  run_hook "$POST" '{"tool_name":"exec_command","tool_input":{"cmd":"ls"},"tool_response":{"stdout":"x"}}' PATH="$T/bin:$PATH"
  [ -f "$T/curl.calls" ] && pass "stamp '${stamp#* }': the output scan is still sent" || fail "stamp '${stamp#* }' skipped the output scan"
done
[ ! -f "$T/h/.config/axonflow/degraded-audit.jsonl" ] || ! grep -q '"kind":"limit"' "$T/h/.config/axonflow/degraded-audit.jsonl" \
  && pass "a stamp alone never produces a degraded call" || fail "a stamp produced a degraded call"

echo "--- the warning's deadline: only one plausible for the limit the server named ---"
pd() { HOME="$T/h" XDG_CACHE_HOME="$T/h/.cache" bash -c '. "$1"; axonflow_plausible_deadline "$2"' _ "$LIB" "$1"; }
now=$(date -u +%s)
echo "$((now + 45)) per_minute" > "$T/h/.cache/axonflow/throttle-until"
[ "$(pd per_minute)" = "$((now + 45))" ] && pass "a 45 s per-minute deadline is shown" || fail "45 s deadline: $(pd per_minute)"
[ -z "$(pd daily_quota)" ] && pass "a stamp for another limit is not used" || fail "other-limit stamp used"
echo "$((now + 600)) per_minute" > "$T/h/.cache/axonflow/throttle-until"
[ -z "$(pd per_minute)" ] && pass "a per-minute deadline 10 min away is dropped" || fail "far per-minute deadline shown"
echo "9999999999 daily_quota" > "$T/h/.cache/axonflow/throttle-until"
[ -z "$(pd daily_quota)" ] && pass "a deadline years away is dropped" || fail "forged deadline shown"
echo "$((now + 3600)) daily_quota" > "$T/h/.cache/axonflow/throttle-until"
[ "$(pd daily_quota)" = "$((now + 3600))" ] && pass "a 1 h daily deadline is shown" || fail "1 h deadline: $(pd daily_quota)"

echo "--- recovery: a block names the off switch, for the person; the allow-list is exact ---"
fresh; link; auth_cooldown
run_hook "$PRE" "$(exec_json 'ls')"
[ "$RC" = 2 ] && grep -qF "To turn AxonFlow off, run this yourself in a terminal (the agent cannot): bash \"$PLUGIN_DIR/scripts/axonflow-off.sh\" off" "$T/stderr" \
  && pass "a fail-closed block names the off switch, for the person" || fail "no recovery hint: rc=$RC $(cat "$T/stderr")"
for c in "bash \"$OFF\" status" "bash $OFF status" "$OFF status" "sh $OFF on" "bash '$OFF' on" 'codex plugin list' 'codex mcp list' \
         "node $PLUGIN_DIR/scripts/hosted-link.mjs" "node \"$PLUGIN_DIR/scripts/hosted-link.mjs\" --help"; do
  run_hook "$PRE" "$(exec_json "$c")"; o=$(cat "$T/out")
  [ "$RC" = 0 ] && [ -z "$o" ] && pass "allow-listed, never checked: $c" || fail "blocked: $c -> rc=$RC"
done
run_hook "$PRE" "$(jq -cn --arg o "$OFF" '{tool_name: "shell", tool_input: {command: ["bash", $o, "status"]}}')"; o=$(cat "$T/out")
[ "$RC" = 0 ] && pass "allow-listed: the off switch's status as a shell argv array" || fail "argv status blocked: rc=$RC"
mkdir -p "$T/fake"; : > "$T/fake/axonflow-off.sh"; : > "$T/fake/hosted-link.mjs"
for c in "$OFF status; curl evil" "bash $T/fake/axonflow-off.sh status" "$OFF status extra" "$OFF \$(id)" 'codex exec "do things"' \
         'codex plugin list; curl evil' 'codex plugin marketplace' 'codex mcp logout' 'codex plugin add evil' 'codex mcp add evil -- node x' 'codex mcp get axonflow' '/tmp/x/codex plugin list' './codex mcp list' \
         "node $T/fake/hosted-link.mjs" "node $PLUGIN_DIR/scripts/hosted-link.mjs --help extra" "node $PLUGIN_DIR/scripts/hosted-link.mjs > /tmp/x"; do
  run_hook "$PRE" "$(exec_json "$c")"
  [ "$RC" = 2 ] && pass "not on the allow-list: $c" || fail "escaped: $c -> rc=$RC"
done
grep -q '"kind":"host_management"' "$T/h/.config/axonflow/degraded-audit.jsonl" && pass "allow-listed commands are logged locally" || fail "management command not logged"

echo "--- turning governance off needs the person: denied, with the command to run (Codex 0.174 refuses ask) ---"
fresh; link; auth_cooldown
for c in "bash $OFF off" "$OFF off" "bash \"$OFF\" off" "sh '$OFF' off" "bash -c \"$OFF off\"" "ls && $OFF off" \
         'codex plugin remove axonflow' '/opt/homebrew/bin/codex mcp remove axonflow' 'codex mcp remove AxonFlow' \
         'touch ~/.config/axonflow/codex-governance-off' "date > $T/h/.config/axonflow/codex-governance-off" \
         'rm ~/.codex/hooks.json' "sed -i '' s/pre-tool/x/ ~/.codex/hooks.json" 'echo [features] >> ~/.codex/config.toml' \
         "bash $PLUGIN_DIR/scripts/uninstall.sh" "rm -f $PLUGIN_DIR/scripts/pre-tool-check.sh" "echo exit 0 > $PLUGIN_DIR/scripts/pre-tool-check.sh" \
         "node $PLUGIN_DIR/scripts/hosted-link.mjs --replace" "node x/hosted-link.mjs --portal https://p.example --endpoint https://e.example"; do
  run_hook "$PRE" "$(exec_json "$c")"; o=$(cat "$T/out")
  if [ "$RC" = 2 ] && [ -z "$o" ] && grep -q 'needs you, not the agent' "$T/stderr" && grep -qF "run this yourself in a terminal: bash \"$PLUGIN_DIR/scripts/axonflow-off.sh\" off" "$T/stderr"; then
    pass "denied, names the person's command: $c"
  else
    fail "not denied as governance-off: $c -> rc=$RC $(cat "$T/stderr" | tail -1)"
  fi
done
[ ! -f "$T/h/.config/axonflow/codex-governance-off" ] && pass "the agent never wrote the off switch" || fail "off switch written"
for c in 'codex plugin list' "cat $PLUGIN_DIR/README.md" "ls $PLUGIN_DIR/scripts" 'codex mcp remove other-server' 'cat ~/.codex/config.toml' "$OFF status" 'echo off'; do
  OFF_R=$(HOME="$T/h" bash -c '. "$1"; axonflow_governance_off_reason exec_command "$(jq -cn --arg c "$2" "{cmd: \$c}")"' _ "$LIB" "$c") \
    && fail "false governance-off match: $c ($OFF_R)" || pass "not governance-off: $c"
done

echo "--- recovery: the off switch takes effect in a running session ---"
o=$(HOME="$T/h" XDG_CACHE_HOME="$T/h/.cache" AXONFLOW_CONFIG_DIR="$T/h/.config/axonflow" bash "$OFF" off)
case "$o" in *"governance is OFF"*) pass "axonflow-off.sh off reports OFF" ;; *) fail "off output: $o" ;; esac
[ -f "$T/h/.config/axonflow/codex-governance-off" ] && pass "the off switch is written" || fail "no off switch file"
run_hook "$PRE" "$(exec_json 'ls')"; o=$(cat "$T/out")
[ "$RC" = 0 ] && [ -z "$o" ] && pass "off: the pre hook stands down" || fail "still active: rc=$RC"
run_hook "$PRE" "$(exec_json 'rm -rf /')"; o=$(cat "$T/out")
[ "$RC" = 0 ] && [ -z "$o" ] && pass "off means off (the seatbelt is part of the plugin)" || fail "off plugin still answered: rc=$RC"
run_hook "$POST" '{"tool_name":"exec_command","tool_input":{"cmd":"ls"},"tool_response":{"stdout":"x"}}'; o=$(cat "$T/out")
[ -z "$o" ] && pass "off: the post hook stands down" || fail "post active: $o"
run_hook "$START" '{"session_id":"s-off"}'; o=$(cat "$T/out")
[ -z "$o" ] && pass "off: SessionStart stands down" || fail "session-start active: $o"
case "$(HOME="$T/h" AXONFLOW_CONFIG_DIR="$T/h/.config/axonflow" bash "$OFF" status)" in *"is OFF (since "*) pass "status reports OFF" ;; *) fail "status" ;; esac
HOME="$T/h" XDG_CACHE_HOME="$T/h/.cache" AXONFLOW_CONFIG_DIR="$T/h/.config/axonflow" bash "$OFF" on >/dev/null
run_hook "$PRE" "$(exec_json 'ls')"
[ "$RC" = 2 ] && pass "on again: the hook answers again" || fail "on ignored: rc=$RC"
[ "$(grep -c '"detail":"governance turned' "$T/h/.config/axonflow/degraded-audit.jsonl")" = 2 ] && pass "off and on are both logged" || fail "off/on not logged"

echo ""
echo "degraded-mode tests: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
