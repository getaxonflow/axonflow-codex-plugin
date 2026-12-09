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

# bash 3.2 rewrites a string once per match in ${x//pat/rep}, so on a long
# string with many matches it is quadratic (4000 matches took 3 seconds):
# these two are linear.
#
# _axonflow_split_join_v <string> <chars> <joiner>: sets _AXF_SJ to the
# string with every one of <chars> replaced by <joiner> (empty: deleted), and
# _AXF_SJN to how many there were.
_axonflow_split_join_v() {
  local IFS="$2" f="$-" a
  set -f
  # shellcheck disable=SC2206 # split on <chars> on purpose, globbing off
  a=($1x)
  case "$f" in *f*) ;; *) set +f ;; esac
  IFS="$3"; _AXF_SJ="${a[*]}"; _AXF_SJ="${_AXF_SJ%x}"; _AXF_SJN=$((${#a[@]} - 1))
}
# _axonflow_lit_sub_v <string> <from> <to>: sets _AXF_LS to the string with
# every <from> (literal text) replaced by <to>.
_axonflow_lit_sub_v() {
  case "$1" in *"$2"*) ;; *) _AXF_LS="$1"; return 0 ;; esac
  # bash 5.2 reads & and \ in a replacement (patsub_replacement), and 3.2
  # keeps quotes put around one: such a replacement goes to awk.
  case "$3" in *[\&\\]*) ;; *) if [ "${#1}" -le 1024 ]; then _AXF_LS="${1//"$2"/$3}"; return 0; fi ;; esac
  _axonflow_re_escape "$2"
  _AXF_LS=$(printf '%s' "$1" | AXF_F="$_AXF_RE" AXF_T="$3" LC_ALL=C awk 'BEGIN { RS = "\001"; ORS = ""; t = ENVIRON["AXF_T"]; gsub(/&/, "\\\\&", t) } { gsub(ENVIRON["AXF_F"], t); print }')
}
# _axonflow_out_of_time: 0 once the checks have run AXONFLOW_CHECK_MAX_SECONDS
# since the hook started them (_AXF_CHECK_T0); the hook then asks.
_axonflow_out_of_time() {
  case "${_AXF_CHECK_T0:-}" in ''|*[!0-9]*) return 1 ;; esac
  [ $((SECONDS - _AXF_CHECK_T0)) -ge "$AXONFLOW_CHECK_MAX_SECONDS" ]
}

# _axonflow_firmlink_v <path>: sets _AXF_FL to the path with "//" and "/./"
# collapsed and the /System/Volumes/Data prefix dropped (on macOS it names
# the same files: /System/Volumes/Data/Users/x is /Users/x). No subshell:
# it runs once per word. _axonflow_firmlink prints the same.
_axonflow_firmlink_v() {
  local t="$1"
  while :; do
    case "$t" in
      *//*) t="${t%%//*}/${t#*//}" ;;
      */./*) t="${t%%/./*}/${t#*/./}" ;;
      *) break ;;
    esac
  done
  case "$t" in
    /[Ss][Yy][Ss][Tt][Ee][Mm]/[Vv][Oo][Ll][Uu][Mm][Ee][Ss]/[Dd][Aa][Tt][Aa]|/[Ss][Yy][Ss][Tt][Ee][Mm]/[Vv][Oo][Ll][Uu][Mm][Ee][Ss]/[Dd][Aa][Tt][Aa]/*|/[Ss][Yy][Ss][Tt][Ee][Mm]/[Vv][Oo][Ll][Uu][Mm][Ee][Ss]/[Dd][Aa][Tt][Aa]\$*)
      # (also before a variable: /System/Volumes/Data$HOME)
      t="${t:20}"; [ -n "$t" ] || t=/ ;;
  esac
  _AXF_FL="$t"
}
_axonflow_firmlink() { _axonflow_firmlink_v "$1"; printf '%s' "$_AXF_FL"; }

# _axonflow_glob_only <name>: 0 when one path component is a pattern made
# only of wildcards (* ?), bracket classes and dots, with at least one
# wildcard or class: .[!.]*, .??*, ..?*, ?*, [a-z]*, [[:alpha:]]*. Such a
# pattern names a directory's entries, not one entry, so it counts as the
# directory's contents, like * and .* (#172). A literal letter, digit or
# other character outside a class (*.pyc, .[!.]*.log, [.]cache) names
# specific entries and does not count. No subshell.
_axonflow_glob_only() {
  local LC_ALL=C re='^([.*?]|\[[!^]?]?(\[:[a-z]+:]|[^]])*])+$'
  case "$1" in *[\*\?\[]*) ;; *) return 1 ;; esac
  [[ "$1" =~ $re ]]
}

# _axonflow_protected_target <word>: 0 when the (quote-stripped) word names /,
# the home directory, /Users or /home or a user's home under them, or a
# system directory. Trailing "/", "/*" and "/." are ignored, and so is a last
# part made only of wildcards, classes and dots (_axonflow_glob_only), so
# "~/", "$HOME/*" and "~/.[!.]*" count as the home directory. A path from ~
# or $HOME is resolved by text first, so ~/x/../* is ~/*. No subshell.
_axonflow_protected_target() {
  local t="$1" home="${HOME:-}" pre rest part out up=0 sp=0 oifs
  local -a parts kept
  _axonflow_firmlink_v "$t"; t="$_AXF_FL"
  # A path from / that climbs with ".." can name anything: protected.
  case "$t" in
    /*/..|/*/../*) return 0 ;;
  esac
  case "$t" in
    "~"/*|"\$HOME"/*|"\${HOME}"/*)
      case "$t" in */..|*/../*)
        pre="${t%%/*}"; rest="${t#*/}"
        # Longer than any path the system takes (PATH_MAX is 1024 on macOS):
        # protected, not resolved part by part.
        [ "${#rest}" -le 4096 ] || return 0
        # Split once and keep a stack: cutting the path one part at a time
        # is quadratic in bash.
        IFS=/ read -r -a parts <<<"$rest"
        for part in "${parts[@]+"${parts[@]}"}"; do
          case "$part" in
            ''|.) ;;
            ..) if [ "$sp" -gt 0 ]; then sp=$((sp - 1)); else up=1; fi ;;
            *) kept[$sp]="$part"; sp=$((sp + 1)) ;;
          esac
        done
        oifs="$IFS"; IFS=/; out="${kept[*]:0:$sp}"; IFS="$oifs"
        # Above ~ (~/../x) can name anything: protected.
        [ "$up" = 1 ] && return 0
        t="$pre${out:+/$out}"
        case "$1" in */) t="$t/" ;; esac
        ;;
      esac
      ;;
  esac
  while :; do
    case "$t" in
      /) break ;;
      */\*) t="${t%/\*}" ;;
      */.\*) t="${t%/.\*}" ;;
      */.) t="${t%/.}" ;;
      */) t="${t%/}" ;;
      */*) _axonflow_glob_only "${t##*/}" || break; t="${t%/*}" ;;
      *) break ;;
    esac
    [ -n "$t" ] || { t="/"; break; }
  done
  [ "$t" = "/*" ] && t="/"
  # shellcheck disable=SC2088 # the literal text ~/*
  case "$t" in
    /|"~"|"\$HOME"|"\${HOME}"|"~/*") return 0 ;;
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

# _axonflow_in_cwd_protected <word>: 0 when a relative word (., .., ../..,
# *, ./*, $PWD, ${PWD}/x ...) names a protected directory from the directory
# the command is known to run in (_AXONFLOW_CWD, absolute: set by a cd
# earlier in the command). Sets _AXF_NP to that path. 1 when the directory is
# not known, or the word is not relative (_axonflow_protected_target reads
# those). No subshell.
_axonflow_in_cwd_protected() {
  local w="$1"
  [ -n "${_AXONFLOW_CWD:-}" ] || return 1
  # shellcheck disable=SC2016 # literal $PWD is matched
  case "$w" in
    '$PWD'|'${PWD}') w="." ;;
    '$PWD/'*) w="./${w#\$PWD/}" ;;
    '${PWD}/'*) w="./${w#\$\{PWD\}/}" ;;
    ''|/*|'~'*|'$'*|-*|__AXF_SUB__*) return 1 ;;
  esac
  _axonflow_norm_path_v "$w" "$_AXONFLOW_CWD" || return 1
  _axonflow_protected_target "$_AXF_NP"
}

# _axonflow_start_cwd_v <dir>: the directory the call runs in, from the hook
# input's cwd, as the start for _AXONFLOW_CWD. Only a plain absolute path is
# taken: at most 4096 bytes, printable ASCII, no glob character. Anything
# else (empty, relative, a line break, a name the no-jq reader decodes as
# "?") leaves the directory unknown, the same with jq and without.
_axonflow_start_cwd_v() {
  local d="$1" LC_ALL=C
  case "$d" in /*) ;; *) return 0 ;; esac
  [ "${#d}" -le 4096 ] || return 0
  case "$d" in *[!\ -~]*|*[\*\?\[]*) return 0 ;; esac
  if _axonflow_norm_path_v "$d"; then
    _AXONFLOW_CWD="$_AXF_NP"; _AXONFLOW_CWD_SHOWN="$_AXF_NP"
    [ -z "${HOME:-}" ] || [ "$_AXF_NP" != "${HOME%/}" ] || _AXONFLOW_CWD_SHOWN="~"
  fi
}

# _axonflow_cd_v <arg>: follows `cd <arg>` (a bare cd goes home): sets
# _AXONFLOW_CWD to the absolute directory, and _AXONFLOW_CWD_SHOWN to it as
# written (~, /Users, ~/x) for the reason. A directory that cannot be known
# (cd -, a variable, a relative path from an unknown directory, an option)
# clears both.
_axonflow_cd_v() {
  local dir="$1"
  # shellcheck disable=SC2016 # literal $PWD and $HOME are matched
  case "$dir" in
    ''|'~') dir="~" ;;
    '$PWD'|'${PWD}') return 0 ;;
    -*|__AXF_SUB__*) _AXONFLOW_CWD=""; _AXONFLOW_CWD_SHOWN=""; return 0 ;;
    '$HOME'|'$HOME/'*|'${HOME}'|'${HOME}/'*) ;;
    '$'*) _AXONFLOW_CWD=""; _AXONFLOW_CWD_SHOWN=""; return 0 ;;
  esac
  if [ -n "${HOME:-}" ] && _axonflow_norm_path_v "$dir" "${_AXONFLOW_CWD:-}"; then
    case "$dir" in /*|'~'*|'$'*) _AXONFLOW_CWD_SHOWN="$dir" ;; *) _AXONFLOW_CWD_SHOWN="$_AXF_NP" ;; esac
    _AXONFLOW_CWD="$_AXF_NP"
  else
    _AXONFLOW_CWD=""; _AXONFLOW_CWD_SHOWN=""
  fi
}

# _axonflow_catastrophic_segment <depth> <segment>: prints a reason and
# returns 0 when one simple command (no ; | & separators) is catastrophic.
_axonflow_catastrophic_segment() {
  local depth="$1" seg="$2" w base i n recursive target rest
  local -a words
  # Quotes only group words here (the caller split on every separator), so
  # dropping them gives the words the program would receive: "-exec" and
  # '-ex''ec' both read as -exec.
  # $'-rf' and $'\055rf' are -rf: decoded before the quotes are dropped.
  case "$seg" in *"\$'"*) seg=$(printf '%s' "$seg" | _axonflow_ansic_decode) ;; esac
  _axonflow_split_join_v "$seg" "\"'" ''; seg="$_AXF_SJ"
  # Redirections are not arguments: `rm -rf ~>/dev/null` removes ~.
  case "$seg" in
    *[\<\>]*) seg=$(printf '%s' "$seg" | LC_ALL=C sed -E 's/[0-9]*(&>>|&>|>>|>\||>&|<&|<>|>|<)[[:space:]]*[^[:space:]]*/ /g') ;;
  esac
  read -r -a words <<<"$seg" || true
  n=${#words[@]}
  # \rm and rm run the same program (the backslash only skips an alias).
  for i in "${!words[@]}"; do case "${words[$i]}" in \\*) words[$i]="${words[$i]:1}" ;; esac; done
  # The same words in lower case, for the command names: a case-insensitive
  # file system runs /bin/RM and SUDO as rm and sudo.
  [ "$n" -gt 0 ] || return 1
  local -a lwords
  case "${words[*]}" in
    *[[:upper:]]*) read -r -a lwords <<<"$(printf '%s' "${words[*]}" | tr '[:upper:]' '[:lower:]')" || true ;;
    *) lwords=("${words[@]}") ;;
  esac
  i=0
  # Skip wrappers that run the next word as the command.
  local wrapper=""
  while [ "$i" -lt "$n" ]; do
    w="${lwords[$i]:-}"
    case "$w" in
      sudo|doas|command|nohup|nice|time|exec|builtin|env|xargs|caffeinate|timeout|gtimeout|coproc|watch|busybox|arch|setsid|stdbuf) wrapper="$w"; i=$((i + 1)) ;;
      # Shell keywords that start a command list run the next word too.
      if|then|do|else|elif|while|until|!) i=$((i + 1)) ;;
      -*)
        [ -n "$wrapper" ] || break
        # Options that take a value: skip the value too (sudo -u root, env -u X, timeout -s KILL).
        case "$wrapper:${words[$i]}" in
          sudo:-u|sudo:-g|sudo:-h|sudo:-p|sudo:-C|sudo:-U|sudo:-r|sudo:-t|sudo:-D|sudo:-T|doas:-u|doas:-C|env:-u|env:-C|env:-S|env:-P|timeout:-s|timeout:-k|gtimeout:-s|gtimeout:-k|nice:-n|watch:-n|xargs:-I|xargs:-n|xargs:-P|xargs:-L|xargs:-s|xargs:-E|xargs:-d|stdbuf:-o|stdbuf:-e|stdbuf:-i|arch:-arch|arch:-e) i=$((i + 2)) ;;
          *) i=$((i + 1)) ;;
        esac
        ;;
      [A-Za-z_]*=*) i=$((i + 1)) ;;
      [0-9]*) case "$wrapper" in timeout|gtimeout|nice) i=$((i + 1)) ;; *) break ;; esac ;;
      *) break ;;
    esac
  done
  [ "$i" -lt "$n" ] || return 1
  # r\m runs rm: backslashes inside the command word are quoting only.
  _axonflow_split_join_v "${lwords[$i]}" "\\" ''; _axonflow_base_v "$_AXF_SJ"; base="$_AXF_BASE"
  # A command word built at run time ($(echo rm), $X, ${RM:-rm}) may be rm.
  case "${words[$i]}" in __AXF_SUB__*|\$*) base="rm" ;; esac
  case "$base" in
    bash|sh|ash|zsh|dash|ksh|mksh|rbash|csh|tcsh|fish|su|eval)
      # Nested deeper than the checks read: asked, never allowed.
      if [ "$depth" -ge 3 ]; then printf '%s' "$AXONFLOW_SLOW_RULE"; return 0; fi
      if [ "$base" = eval ]; then
        rest="${words[*]:$((i + 1))}"
      else
        rest=""
        local j=$((i + 1))
        while [ "$j" -lt "$n" ]; do
          if [ "${words[$j]}" = "-c" ] || [[ "${words[$j]}" =~ ^-[a-z]*c$ ]]; then
            # bash -c -- 'cmd': "--" ends the options, the command follows it.
            if [ "${words[$((j + 1))]:-}" = "--" ]; then j=$((j + 1)); fi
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
      local opts=1 k=$((i + 1)) operand=0
      while [ "$k" -lt "$n" ]; do
        w="${words[$k]}"
        if [ "$opts" = 1 ] && [ "$w" = "--" ]; then opts=0
        elif [ "$opts" = 1 ] && [[ "$w" == --* ]]; then
          case "$w" in --recursive|--no-preserve-root) recursive=1 ;; esac
        elif [ "$opts" = 1 ] && [[ "$w" == -* ]] && [ "$w" != "-" ]; then
          case "$w" in -*[rR]*) recursive=1 ;; esac
        else
          operand=$((operand + 1))
          if _axonflow_protected_target "$w"; then
            # Taking ownership of Homebrew's prefix is its documented fix, not damage.
            case "$base:${w%/}" in chown:/usr/local|chgrp:/usr/local|chown:/opt/homebrew|chgrp:/opt/homebrew) ;; *) target="$w" ;; esac
          elif { [ "$base" = rm ] || [ "$operand" -gt 1 ]; } && _axonflow_in_cwd_protected "$w"; then
            # After a cd, a relative target (., .., *, $PWD) is read from
            # that directory. chmod/chown/chgrp's first operand is the mode
            # or owner, not a path.
            case "$base:${_AXF_NP%/}" in chown:/usr/local|chgrp:/usr/local|chown:/opt/homebrew|chgrp:/opt/homebrew) ;; *) target="$w (in $_AXONFLOW_CWD_SHOWN)" ;; esac
          fi
        fi
        k=$((k + 1))
      done
      if [ "$recursive" = 1 ] && [ -n "$target" ]; then
        printf '%s' "a recursive $base of $target"
        return 0
      fi
      # `echo ~ | xargs rm -rf`: the targets arrive on stdin.
      if [ "$recursive" = 1 ] && [ "$wrapper" = xargs ] && [ -n "${_AXONFLOW_PIPE_SEG:-}" ]; then
        target=$(_axonflow_lists_protected "$_AXONFLOW_PIPE_SEG")
        if [ -n "$target" ]; then
          printf '%s' "a recursive $base of $target (through xargs)"
          return 0
        fi
      fi
      ;;
    rsync)
      # rsync --delete into a protected directory empties it.
      local k=$((i + 1)) del=0 last=""
      while [ "$k" -lt "$n" ]; do
        case "${words[$k]}" in --delete*|--del) del=1 ;; -*) ;; *) last="${words[$k]}" ;; esac
        k=$((k + 1))
      done
      if [ "$del" = 1 ] && [ -n "$last" ] && _axonflow_protected_target "$last"; then
        printf '%s' "an rsync --delete into $last"
        return 0
      fi
      if [ "$del" = 1 ] && [ -n "$last" ] && _axonflow_in_cwd_protected "$last"; then
        printf '%s' "an rsync --delete into $last (in $_AXONFLOW_CWD_SHOWN)"
        return 0
      fi
      ;;
    mkfs|mkfs.*|newfs|newfs_*|mke2fs|mkswap|wipefs|fdisk|sfdisk|gdisk|parted)
      printf '%s' "a disk or filesystem format ($base)"
      return 0
      ;;
    diskutil)
      # diskutil verbs are case-insensitive (erasedisk works like eraseDisk).
      local verb sub
      verb=$(printf '%s' "${words[$((i + 1))]:-}" | tr '[:upper:]' '[:lower:]')
      sub=$(printf '%s' "${words[$((i + 2))]:-}" | tr '[:upper:]' '[:lower:]')
      case "$verb" in
        erasedisk|erasevolume|zerodisk|randomdisk|secureerase|partitiondisk|reformat|erasevolume*|apfs)
          if [ "$verb" != apfs ] || [[ "$sub" =~ ^(deletecontainer|deletevolume|erasevolume)$ ]]; then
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
          of=/dev/disk*|of=/dev/rdisk*|of=/dev/sd*|of=/dev/hd*|of=/dev/nvme*|of=/dev/xvd*|of=/dev/vd*|of=/dev/mmcblk*|of=/dev/mapper/*|of=/dev/dm-*)
            printf '%s' "a raw write to a disk device (${words[$k]})"
            return 0
            ;;
        esac
        k=$((k + 1))
      done
      ;;
    find)
      local k=$((i + 1)) root_hit="" destructive=0 filtered=0
      while [ "$k" -lt "$n" ]; do
        w="${words[$k]}"
        case "$w" in
          -name|-iname|-path|-ipath|-wholename|-iwholename|-regex|-iregex) k=$((k + 1)) ;;
          -delete) destructive=1 ;;
          -exec|-execdir|-ok|-okdir) case "${words[$((k + 1))]:-}" in rm|*/rm|shred|*/shred) destructive=1 ;; esac ;;
          -*) ;;
          *)
            if [ -z "$root_hit" ]; then
              if _axonflow_protected_target "$w"; then root_hit="$w"
              elif _axonflow_in_cwd_protected "$w"; then root_hit="$w (in $_AXONFLOW_CWD_SHOWN)"; fi
            fi
            ;;
        esac
        k=$((k + 1))
      done
      _axonflow_find_filtered "${words[@]:$((i + 1))}" && filtered=1
      if [ "$destructive" = 1 ] && [ -n "$root_hit" ] && [ "$filtered" = 0 ]; then
        printf '%s' "a find that deletes under $root_hit"
        return 0
      fi
      ;;
  esac
  return 1
}

# _axonflow_find_anchored <test> <pattern>: 0 when a find name or path test
# narrows the walk to specific entries: a fully literal name (.DS_Store,
# __pycache__), or a pattern whose literal part after its last wildcard is an
# extension (*.pyc, *.log) or a whole path component (*/node_modules). A
# shorter tail (*e, *x, *~, *-linked) matches too much to count, and so does
# a pattern of wildcards and classes only (*, .*, ?*, [a-z]*, */*). A -regex
# counts only as ".*" plus such a tail (.*\.pyc, .*/node_modules).
_axonflow_find_anchored() {
  local t="$1" p="$2" tail
  [ -n "$p" ] || return 1
  case "$t" in
    -regex|-iregex)
      [[ "$p" =~ ^\.\*(\\\.|/)[A-Za-z0-9_~-]+((\\\.|/)[A-Za-z0-9_~-]+)*\$?$ ]]
      return
      ;;
  esac
  if [[ "$p" =~ ^.*[]*?[](.*)$ ]]; then
    tail="${BASH_REMATCH[1]}"
    [[ "$tail" =~ ^[./][A-Za-z0-9_-] ]]
    return
  fi
  [[ "$p" =~ [A-Za-z0-9_~-] ]]
}

# _axonflow_find_filtered <find arguments...>: 0 when the find has an
# anchored name or path test and no negation or alternative (-not, !, -o,
# -or), which could widen it to everything else.
_axonflow_find_filtered() {
  local w anchored=1 k=1
  local -a a=("$@")
  for w in "${a[@]}"; do
    case "$w" in -not|'!'|'\!'|-o|-or) return 1 ;; esac
  done
  k=0
  while [ "$k" -lt "${#a[@]}" ]; do
    case "${a[$k]}" in
      -name|-iname|-path|-ipath|-wholename|-iwholename|-regex|-iregex)
        _axonflow_find_anchored "${a[$k]}" "${a[$((k + 1))]:-}" && anchored=0
        k=$((k + 1))
        ;;
    esac
    k=$((k + 1))
  done
  return $anchored
}

# _axonflow_lists_protected <segment>: prints the first protected path that
# echo, printf or ls prints, or that an unfiltered find walks.
_axonflow_lists_protected() {
  local seg="$1" w b k
  local -a words
  _axonflow_split_join_v "$seg" "\"'" ''; seg="$_AXF_SJ"
  read -r -a words <<<"$seg" || true
  [ "${#words[@]}" -gt 0 ] || return 0
  _axonflow_base_v "${words[0]}"; b="$_AXF_BASE"
  case "$b" in
    echo|printf|ls|find)
      if [ "$b" = find ]; then
        _axonflow_find_filtered "${words[@]:1}" && return 0
      fi
      local nop=0
      for ((k = 1; k < ${#words[@]}; k++)); do
        w="${words[$k]}"
        case "$w" in -*) continue ;; esac
        nop=$((nop + 1))
        if _axonflow_protected_target "$w"; then printf '%s' "$w"; return 0; fi
        # After a cd, a relative operand (., *, $PWD) lists that directory.
        if _axonflow_in_cwd_protected "$w"; then printf '%s' "$w (in $_AXONFLOW_CWD_SHOWN)"; return 0; fi
      done
      # A bare ls lists the directory it runs in.
      if [ "$b" = ls ] && [ "$nop" = 0 ] && _axonflow_in_cwd_protected .; then printf '%s' ". (in $_AXONFLOW_CWD_SHOWN)"; return 0; fi
      ;;
  esac
  return 0
}

# _axonflow_brace_expand <command>: each word's brace lists expanded the way
# the shell will, word by word: ~/{tmp,cache} is ~/tmp ~/cache, ~/{,x}
# includes ~/ itself, two lists combine (axo{n,}flo{w,}), lists nest
# ({{~,a},b}), and a sequence {x..y} reads as *. ${...} is left alone. A
# word that would expand to more than 64 words, or that is longer than 512
# characters, is read as a glob (each outermost list as *) plus its pieces,
# a superset the checks still see. A command with more than
# AXONFLOW_BRACE_MAX_GROUPS lists is not expanded: its braces and commas read
# as spaces, and the callers ask (_axonflow_brace_over). A word whose expansion would leave a quote open is
# left as written. Every pass is linear in the word (a stack pass finds the
# matching braces), so a deep or long word cannot stall the hook.
_axonflow_brace_expand() {
  case "$1" in *'{'*'}'*) ;; *) printf '%s' "$1"; return 0 ;; esac
  # Too many lists: every brace and comma reads as a space, which keeps
  # every piece as a word (a superset the seatbelt still reads); the
  # callers ask.
  if _axonflow_brace_over "$1"; then printf '%s' "$1" | LC_ALL=C tr '{},' '   '; return 0; fi
  printf '%s' "$1" | LC_ALL=C awk '
    BEGIN { RS = "\001" }
    # match_braces(w): M[i] = the position of the } closing the { at i, or 0.
    function match_braces(w,   n, i, c, sp) {
      n = split(w, WC, ""); sp = 0
      for (i = 1; i <= n; i++) {
        c = WC[i]
        if (c == "{") { sp++; S[sp] = i; M[i] = 0 }
        else if (c == "}" && sp > 0) { M[S[sp]] = i; sp-- }
      }
    }
    function oddq(x,   t) { t = x; return (gsub(/"/, "", t) % 2) || (gsub(/\047/, "", t) % 2) }
    # emit_over(w): the word as a glob, each outermost closed list (but
    # ${...}) as *, then its pieces; printed as it goes.
    function emit_over(w,   n, i, c, start, p) {
      match_braces(w); n = length(w); start = 1; i = 1
      while (i <= n) {
        c = WC[i]
        if (c == "{" && M[i] > 0) {
          if (i > 1 && WC[i - 1] == "$") { i = M[i] + 1; continue }
          printf "%s*", substr(w, start, i - start); i = M[i] + 1; start = i; continue
        }
        i++
      }
      printf "%s", substr(w, start)
      p = w; gsub(/[{},]/, " ", p); printf " %s", p
    }
    # expandword(w): the expansion, or "" with OVER set when it is too big.
    function expandword(w,   qn, h, n, cur, from, i, j, body, k, d, c, na, alt, pre, post, out, found) {
      h = 1; qn = 1; Q[1] = w; QF[1] = 1; n = 0; out = ""; OVER = 0
      while (h <= qn) {
        cur = Q[h]; from = QF[h]; h++
        found = 0
        match_braces(cur)
        for (i = from; i <= length(cur); i++) {
          if (substr(cur, i, 1) != "{") continue
          j = M[i]; if (j == 0) break
          if (i > 1 && substr(cur, i - 1, 1) == "$") { i = j; continue }
          body = substr(cur, i + 1, j - i - 1)
          na = 0; d = 0; alt = ""
          for (k = 1; k <= length(body); k++) {
            c = substr(body, k, 1)
            if (c == "{") d++
            if (c == "}") d--
            if (c == "," && d == 0) { na++; A[na] = alt; alt = "" } else alt = alt c
          }
          pre = substr(cur, 1, i - 1); post = substr(cur, j + 1)
          if (na == 0) {
            if (body ~ /^[^{}]*\.\.[^{}]*$/) { qn++; Q[qn] = pre "*" post; QF[qn] = i + 1; found = 1; break }
            continue
          }
          na++; A[na] = alt
          for (k = 1; k <= na; k++) { qn++; Q[qn] = pre A[k] post; QF[qn] = i }
          found = 1
          if (qn - h > 256) OVER = 1
          break
        }
        if (OVER) return ""
        if (!found) { n++; out = out (n > 1 ? " " : "") cur; if (n > 64) { OVER = 1; return "" } }
      }
      if (oddq(out) && !oddq(w)) return w
      return out
    }
    function emit(w,   e) {
      if (index(w, "{") == 0) { printf "%s", w; return }
      if (length(w) > 512) { emit_over(w); return }
      e = expandword(w)
      if (OVER) emit_over(w); else printf "%s", e
    }
    { t = $0 }
    END {
      n = split(t, CH, ""); ws = 1
      for (p = 1; p <= n; p++) {
        c = CH[p]
        if (index(" \t\n;|&()<>`", c) > 0) { emit(substr(t, ws, p - ws)); printf "%s", c; ws = p + 1 }
      }
      emit(substr(t, ws))
    }'
}
# _axonflow_base_v <word>: sets _AXF_BASE to the word after its last /, as
# ${w##*/} does. bash 3.2 tries every split point of a ${w##pat} or ${w#pat}
# removal, quadratic on a long word, so only the last 256 characters are
# read: a name longer than 255 cannot name a file (NAME_MAX), and a longer
# last part reads as its own tail, which names no program either.
_axonflow_base_v() {
  _AXF_BASE="$1"
  [ "${#_AXF_BASE}" -le 256 ] || _AXF_BASE="${_AXF_BASE: -256}"
  case "$_AXF_BASE" in */*) _AXF_BASE="${_AXF_BASE##*/}" ;; esac
}

# _axonflow_brace_over <command>: 0 when the command has more brace lists
# than AXONFLOW_BRACE_MAX_GROUPS (counted as "{"), too many to expand. A
# here-doc body that is data (_axonflow_drop_data_heredocs) does not count.
_axonflow_brace_over() {
  local d
  case "$1" in *'{'*) ;; *) return 1 ;; esac
  _axonflow_split_join_v "$1" '{' ''
  [ "$_AXF_SJN" -gt "$AXONFLOW_BRACE_MAX_GROUPS" ] || return 1
  case "$1" in *'<<'*) ;; *) return 0 ;; esac
  d=$(printf '%s\n' "$1" | _axonflow_drop_data_heredocs)
  _axonflow_split_join_v "$d" '{' ''
  [ "$_AXF_SJN" -gt "$AXONFLOW_BRACE_MAX_GROUPS" ]
}

# _axonflow_drop_data_heredocs: stdin to stdout, without the here-doc
# bodies (and their closing delimiters) that are data only: see the comment
# in the program. Used by the seatbelt and by the config check's text checks.
_axonflow_drop_data_heredocs() {
  LC_ALL=C awk '
  # Here-doc bodies are data only when nothing can run them: the delimiter
  # is fully quoted (<<'"'"'EOF'"'"' or <<"EOF": no expansion inside), and no shell,
  # interpreter or wrapper word appears in the command outside the bodies
  # (bash <<EOF, cat <<EOF | sh, sudo/env/exec bash, sh -c "$(cat <<EOF)",
  # cat <<EOF > x.sh && bash x.sh), with quotes and backslashes dropped and
  # case ignored ("bash", b\ash, /bin/BA'"''"'SH). Any other body is scanned as
  # commands. Only a << outside quotes and comments opens a here-doc (a
  # $( ) inside double quotes is code again), so `# <<X` and `echo "<<X"` open
  # nothing. When the scan cannot be sure (a quote or $( left open, a here-doc
  # never closed, a << it cannot read), no line is exempt. Line
  # continuations are joined later.
  { L[NR] = $0; if (index($0, "<<") > 0) hd = 1 }
  # cat(A, lo, hi): A[lo..hi] joined, halves first: appending in a loop
  # copies the string each time, quadratic over many lines.
  function cat(A, lo, hi,   m) {
    if (lo > hi) return ""
    if (lo == hi) return A[lo]
    m = int((lo + hi) / 2); return cat(A, lo, m) cat(A, m + 1, hi)
  }
  function push(t) { sp++; Q[sp] = ""; T[sp] = t; P[sp] = 0; BR[sp] = 0; SQ[sp] = 0 }
  # pop(): leave a $( ), backtick or (( )) level. A here-doc opened inside
  # one that closes on the same line (echo "$(cat <<X)") is not a here-doc
  # the scan can follow: unsure.
  function pop() { sp--; if (HL > sp) unsure = 1 }
  function term(c) { return (c == "" || index(" \t;|&<>()", c) > 0) }
  # cmdglob(l): 1 when a command word in the line has a glob character
  # (/bin/[s]h, ba?h), other than the test command [ or [[.
  function cmdglob(l,   w) {
    while (match(l, /(^|[;&|(])[ \t]*[^ \t;&|()<>=]*[*?[][^ \t;&|()<>]*/)) {
      w = substr(l, RSTART, RLENGTH); l = substr(l, RSTART + RLENGTH)
      sub(/^[;&|( \t]+/, "", w)
      if (w != "[" && w != "[[") return 1
    }
    return 0
  }
  # scan(s): quote, $( ) and comment state across lines; queues the
  # here-docs this line opens. Returns 1 when the line ends in a backslash
  # outside single quotes (the command continues on the next line).
  function scan(s,   i, n, c, nx, q, rest, off, d, qt, st, pv) {
    n = split(s, SC, ""); HL = 0
    for (i = 1; i <= n; i++) {
      c = SC[i]; nx = SC[i + 1]; q = Q[sp]
      if (q == "\047") { if (c == "\047") Q[sp] = ""; continue }
      if (c == "\\") { if (i == n) return 1; i++; continue }
      if (q == "A") { if (c == "\047") Q[sp] = ""; continue }
      if (q == "\"") {
        if (c == "\"") Q[sp] = ""
        else if (c == "$" && nx == "(" && SC[i + 2] == "(") { push("M"); i += 2 }
        else if (c == "$" && nx == "(") { push("$"); i++ }
        else if (c == "$" && nx == "{") { BR[sp]++; i++ }
        else if (c == "}" && BR[sp] > 0) BR[sp]--
        else if (c == "`") { if (T[sp] == "`") pop(); else push("`") }
        continue
      }
      pv = (i > 1 ? SC[i - 1] : "")
      if (c == "#" && (pv == "" || index(" \t;|&()", pv) > 0)) return 0
      if (c == "\047" || c == "\"") { Q[sp] = c; continue }
      if (c == "$" && nx == "\047") { Q[sp] = "A"; i++; continue }
      # $(( )), (( )) and $[ ]: arithmetic, where << is a shift.
      if (c == "$" && nx == "(" && SC[i + 2] == "(") { push("M"); i += 2; continue }
      if (c == "$" && nx == "(") { push("$"); i++; continue }
      if (c == "(" && nx == "(") { push("M"); i++; continue }
      if (c == "$" && nx == "{") { BR[sp]++; i++; continue }
      if (c == "}" && BR[sp] > 0) { BR[sp]--; continue }
      if (c == "$" && nx == "[") { SQ[sp]++; i++; continue }
      if (c == "]" && SQ[sp] > 0) { SQ[sp]--; continue }
      if (c == "`") { if (T[sp] == "`") pop(); else push("`"); continue }
      if (c == "(") { P[sp]++; continue }
      if (c == ")") {
        if (P[sp] > 0) P[sp]--
        else if (sp > 0 && T[sp] == "M" && nx == ")") { pop(); i++ }
        else if (sp > 0 && T[sp] == "$") pop()
        continue
      }
      if (c == "<" && nx == "<") {
        if (SC[i + 2] == "<") { i += 2; continue }
        # A here-doc opens only at the top of a command: not inside ${ },
        # arithmetic or a ( ); inside a $( ) or backtick only when that
        # stays open past the line (x=$(cat <<EOF ... EOF\n)).
        # In arithmetic, << and a number is a shift ($((1<<2))).
        if ((T[sp] == "M" || SQ[sp] > 0) && match(substr(s, i + 2, 64), /^[ \t]*[0-9]/)) { i++; continue }
        if (BR[sp] > 0 || SQ[sp] > 0 || P[sp] > 0 || T[sp] == "M") { unsure = 1; return 0 }
        if (sp > 0 && (HL == 0 || sp < HL)) HL = sp
        rest = substr(s, i + 2, 512); off = 2; st = 0
        if (substr(rest, 1, 1) == "-") { st = 1; rest = substr(rest, 2); off++ }
        match(rest, /^[ \t]*/); off += RLENGTH; rest = substr(rest, RLENGTH + 1)
        d = ""; qt = 0
        if (match(rest, /^\047[A-Za-z_][A-Za-z0-9_]*\047/) || match(rest, /^"[A-Za-z_][A-Za-z0-9_]*"/)) {
          d = substr(rest, 2, RLENGTH - 2); qt = 1
        } else if (match(rest, /^[A-Za-z_][A-Za-z0-9_]*/)) {
          d = substr(rest, 1, RLENGTH)
        }
        if (d == "" || !term(substr(rest, RLENGTH + 1, 1))) { unsure = 1; return 0 }
        np++; PD[np] = d; PQ[np] = qt; PS[np] = st
        i += off + RLENGTH - 1
        continue
      }
    }
    return 0
  }
  END {
    if (!hd) { for (i = 1; i <= NR; i++) print L[i]; exit }
    sp = 0; Q[0] = ""; T[0] = ""; P[0] = 0; BR[0] = 0; SQ[0] = 0; np = 0; unsure = 0; cont = 0
    for (i = 1; i <= NR; i++) {
      cont = scan(L[i])
      if (cont || np == 0) continue
      # The bodies follow this line, in the order the here-docs were opened.
      for (k = 1; k <= np; k++) {
        found = 0
        while (i < NR) {
          i++; t = L[i]; if (PS[k]) sub(/^\t+/, "", t)
          body[i] = 1; qd[i] = PQ[k]; bid[i] = nb + k
          # An unquoted body runs only its $( ), backticks and the lines a
          # trailing backslash joins: without them it is data too.
          if (!PQ[k] && t != PD[k] && L[i] ~ /\$\(|`|\\$/) runs[nb + k] = 1
          if (t == PD[k]) { delim[i] = 1; found = 1; break }
          # A line that starts with the delimiter but is not it (EOF) inside
          # $( ), EOF; ..., EOF followed by a space) may end the here-doc for
          # some shell: unsure, so every line is read as code.
          if (index(t, PD[k]) == 1) unsure = 1
        }
        if (!found) unsure = 1
      }
      nb += np; np = 0
    }
    if (sp != 0 || Q[0] != "" || cont) unsure = 1
    if (unsure) { for (i = 1; i <= NR; i++) print L[i]; exit }
    no = 0; varcmd = 0
    for (i = 1; i <= NR; i++) if (!body[i]) {
      O[++no] = " " L[i] " "
      # A command word that is a variable or a glob ($SHELL, "$X", /bin/[s]h)
      # can be a shell.
      if (L[i] ~ /(^|[;&|(])[ \t]*"?\$[A-Za-z_{(]/ || cmdglob(L[i])) varcmd = 1
    }
    outside = cat(O, 1, no)
    # An ANSI-C word with an escape ($'"'"'\x62ash'"'"') can spell any program.
    ansic = (outside ~ /\$\047[^\047]*\\/)
    outside = tolower(outside); gsub(/["\047\\]/, "", outside)
    gsub(/[;&|()`$<>\t]/, " ", outside)
    shellword = ansic || varcmd || (outside ~ /(^|[ \/])(sh|ash|bash|zsh|dash|ksh|mksh|rbash|csh|tcsh|fish|busybox|arch|setsid|stdbuf|eval|source|\.|exec|xargs|read|mapfile|readarray|sudo|doas|su|env|nohup|command|time|watch|parallel|coproc|script|at)( |$)/)
    for (i = 1; i <= NR; i++) {
      if (body[i] && (delim[i] || (!shellword && (qd[i] || !runs[bid[i]])))) continue
      print L[i]
    }
  }'
}

# ${HOME} with any parameter operator names the home directory for the
# checks: :- := :? :+ - = ? + % %% # ## / // ^ ^^ , ,, @P @E @L ..., an index
# ([0], [@]) and the :offset substring (${HOME:0}), zsh's :h :a ... modifiers
# included; so does an unbraced zsh modifier ($HOME:h). sed -E, "!" as the
# delimiter because "/" and "@" are operators.
# shellcheck disable=SC2016 # sed writes a literal $HOME
_AXF_HOME_PARAM_SED='s!\$\{HOME(:[^}]*|[-?+=%#/^,@[][^}]*)?\}!$HOME!g;s!\$HOME:[A-Za-z]+!$HOME!g'
# $(pwd), `pwd` (with -L or -P) and ~+ name the directory the shell is in:
# written as $PWD for the seatbelt, which reads $PWD from a cd it followed.
# shellcheck disable=SC2016 # sed writes a literal $PWD
_AXF_PWD_SED='s!\$\([[:blank:]]*pwd([[:blank:]]+-[LP])?[[:blank:]]*\)!$PWD!g;s!`[[:blank:]]*pwd([[:blank:]]+-[LP])?[[:blank:]]*`!$PWD!g;s!(^|[[:blank:];&|(=])~\+(/|[[:blank:];&|)]|$)!\1$PWD\2!g'

# _axonflow_fork_bomb: stdin is a command. Prints B when it defines a
# function (f(){ ...; }, f() ( ... ), function f { ...; }) whose body runs
# the function at least twice with a | or & in it, and then calls it: a fork
# bomb under any name. f() { echo hi; }; f, f(){ f; f; }; f and a definition
# never called are not. Prints S when the command defines more than 512
# functions, or nests them so that the bodies read pass 4 times its length:
# more than it reads in time (the caller asks). Quotes are not
# read: a bomb in an echo string counts, as the caller's `:(){` check does.
# Linear: the command is split into characters once, and each word is cut
# out with one substr.
_axonflow_fork_bomb() {
  LC_ALL=C awk 'BEGIN { RS = "\001" }
  { s = (NR > 1 ? s "\001" : "") $0 }
  END {
    # Quotes and backslashes only group: "f", \047f\047 and \f run f. Inside a
    # body, $FUNCNAME (${FUNCNAME}, ${FUNCNAME[0]}) runs the function itself.
    gsub(/[\042\047\\]/, "", s); gsub(/\$\{FUNCNAME(\[0\])?\}/, "$FUNCNAME", s)
    n = split(s, C, ""); D = " \t\n\r;&|(){}!"; L = " \t\n\r;&|(!{"; R = " \t\n\r;&|)}"
    # The last place each word stands as a command word: after start or one
    # of L, before the end or one of R.
    ws = 0
    for (i = 1; i <= n + 1; i++) {
      c = (i <= n ? C[i] : "")
      if (i > n || index(D, c) > 0) {
        if (ws > 0) {
          pc = (ws > 1 ? C[ws - 1] : "")
          if ((pc == "" || index(L, pc) > 0) && (c == "" || index(R, c) > 0)) LAST[substr(s, ws, i - ws)] = ws
          ws = 0
        }
      } else if (ws == 0) ws = i
    }
    heads = 0; work = 0
    for (i = 1; i <= n; i++) {
      name = ""; k = 0
      if (C[i] == "(") {
        # name() or name ()
        j = i + 1; while (j <= n && (C[j] == " " || C[j] == "\t")) j++
        if (j > n || C[j] != ")") continue
        e = i - 1; while (e >= 1 && (C[e] == " " || C[e] == "\t")) e--
        b = e; while (b >= 1 && index(D, C[b]) == 0) b--
        if (b == e) continue
        if (b >= 1 && index(" \t\n\r;&|(", C[b]) == 0) continue
        name = substr(s, b + 1, e - b); k = j + 1
      } else if (C[i] == "f" && (i == 1 || index(D, C[i - 1]) > 0) && substr(s, i, 9) ~ /^function[ \t]$/) {
        # function name [()]
        j = i + 9; while (j <= n && (C[j] == " " || C[j] == "\t")) j++
        b = j; while (j <= n && index(D, C[j]) == 0) j++
        if (j == b) continue
        name = substr(s, b, j - b)
        k = j; while (k <= n && (C[k] == " " || C[k] == "\t")) k++
        if (k <= n && C[k] == "(") {
          m = k + 1; while (m <= n && (C[m] == " " || C[m] == "\t")) m++
          if (m <= n && C[m] == ")") k = m + 1
        }
      } else continue
      if (name !~ /^[A-Za-z_.:][A-Za-z0-9_.:-]*$/) continue
      while (k <= n && (C[k] == " " || C[k] == "\t" || C[k] == "\n")) k++
      if (k > n || (C[k] != "{" && C[k] != "(")) continue
      if (++heads > 512) { printf "S"; exit }
      op = C[k]; cl = (op == "{" ? "}" : ")")
      # The body, balanced on its own kind of bracket; the self-calls in it.
      d = 1; pipe = 0; calls = 0; ws = 0; nl = length(name)
      for (m = k + 1; m <= n; m++) {
        if (++work > 4 * n + 4096) { printf "S"; exit }
        c = C[m]
        if (index(D, c) > 0) {
          if (ws > 0) {
            pc = C[ws - 1]
            if (index(L, pc) > 0 && index(R, c) > 0 && ((m - ws == nl && substr(s, ws, nl) == name) || (m - ws == 9 && substr(s, ws, 9) == "$FUNCNAME"))) calls++
            ws = 0
          }
          # A pipe or a background &; || and && run one after the other,
          # and &> >& <& are redirections.
          if (c == "|" && C[m - 1] != "|" && C[m + 1] != "|") pipe = 1
          if (c == "&" && C[m - 1] != "&" && C[m + 1] != "&" && C[m - 1] != ">" && C[m - 1] != "<" && C[m + 1] != ">") pipe = 1
          if (c == op) d++
          else if (c == cl && --d == 0) break
        } else if (ws == 0) ws = m
      }
      if (m > n) continue
      if (pipe && calls >= 2 && (name in LAST) && LAST[name] > m) { printf "B"; exit }
    }
  }'
}

# The words that make a segment worth reading in the seatbelt: a program it
# denies, a shell, or a wrapper that runs one (see _axonflow_catastrophic_segment).
_AXF_SEATBELT_WORDS='[[:space:]/!(]((sudo|doas|command|nohup|nice|time|exec|builtin|env|xargs|caffeinate|timeout|gtimeout|coproc|watch|busybox|arch|setsid|stdbuf|rm|chmod|chown|chgrp|rsync|dd|find|diskutil|bash|sh|ash|zsh|dash|ksh|mksh|rbash|csh|tcsh|fish|su|eval|mkswap|wipefs|fdisk|sfdisk|gdisk|parted|mke2fs)[[:space:]]|(mkfs|newfs))'
_axonflow_catastrophic_reason_depth() {
  local depth="$1" cmd="$2" squeezed seg first arg k fb
  # The directory a cd earlier in the command went to (_axonflow_cd_v): a
  # nested shell starts in its caller's, and its own cd does not leak back.
  local _AXONFLOW_CWD="${_AXONFLOW_CWD:-}" _AXONFLOW_CWD_SHOWN="${_AXONFLOW_CWD_SHOWN:-}"
  [ "$depth" != 0 ] || { _AXONFLOW_CWD=""; _AXONFLOW_CWD_SHOWN=""; _axonflow_start_cwd_v "${3:-}"; }
  # Past the config check's size budget, the hook asks (AXONFLOW_SLOW_RULE).
  if [ "${#cmd}" -gt "$AXONFLOW_CHECK_MAX_BYTES" ]; then printf '%s' "$AXONFLOW_SLOW_RULE"; return 0; fi
  # $IFS and ${IFS} split words like a space (rm${IFS}-rf${IFS}~).
  _axonflow_lit_sub_v "$cmd" "\${IFS}" ' '; _axonflow_lit_sub_v "$_AXF_LS" "\$IFS" ' '; cmd="$_AXF_LS"
  squeezed=$(printf '%s' "$cmd" | tr -d ' \t')
  case "$squeezed" in
    *':(){:|:&};:'*|*':(){:|:};:'*) printf '%s' "a fork bomb"; return 0 ;;
  esac
  # A fork bomb under any name (f(){ f|f& };f, function f { f|f& }; f).
  case "$cmd" in
    *[\|\&]*)
      if [[ "$cmd" == *function* || "$cmd" =~ \([[:blank:]]*\) ]]; then
        fb=$(printf '%s' "$cmd" | _axonflow_fork_bomb)
        case "$fb" in
          B) printf '%s' "a fork bomb"; return 0 ;;
          S) printf '%s' "$AXONFLOW_SLOW_RULE"; return 0 ;;
        esac
      fi
      ;;
  esac
  if printf '%s' "$cmd" | LC_ALL=C grep -Eq '>[|]?[[:space:]]*/dev/(r?disk[0-9]|sd[a-z]|hd[a-z]|nvme[0-9]|xvd[a-z]|vd[a-z]|mmcblk[0-9]|mapper/|dm-)'; then
    printf '%s' "a raw write to a disk device"
    return 0
  fi
  # ${HOME}, ${HOME:?}, ${HOME:-x}, ${HOME%/}, ${HOME:0} ... all name the home
  # directory: write them as $HOME before the split below cuts the braces apart.
  cmd=$(printf '%s' "$cmd" | sed -E -e "$_AXF_HOME_PARAM_SED" -e "$_AXF_PWD_SED")
  # At the very end, a backslash escapes nothing and the shell drops it
  # (rm -rf ~\ runs rm -rf ~): drop one when the run at the end is odd.
  # (${cmd##*[!\\]} is quadratic in bash 3.2 on a long run: one awk pass.)
  case "$cmd" in
    *\\)
      if [ "$(printf '%s' "$cmd" | LC_ALL=C awk 'BEGIN { RS = "\001" } { s = (NR > 1 ? s "\001" : "") $0 }
        END { n = split(s, C, ""); k = 0; while (k < n && C[n - k] == "\\") k++; printf "%d", k % 2 }')" = 1 ]; then
        cmd="${cmd%\\}"
      fi
      ;;
  esac
  # Expand brace lists the way the shell will (~/{tmp,cache} is ~/tmp
  # ~/cache; ~/{,x} includes ~/ itself), so a { } list is not read as a group.
  local bover=0
  _axonflow_brace_over "$cmd" && bover=1
  # Here-doc bodies that are data are dropped on the command as written,
  # before brace expansion: bash reads a delimiter literally (<<'A{B,C}' ends
  # at a line A{B,C}, never at AB), and a delimiter that is not a plain name
  # leaves the whole command to be read as code.
  cmd=$(printf '%s\n' "$cmd" | _axonflow_drop_data_heredocs)
  cmd=$(_axonflow_brace_expand "$cmd")
  # One simple command per line (see the awk below). So
  # `git commit -m "x; rm -rf ~"` stays one command, and a here-doc body is
  # not read as commands.
  _AXONFLOW_PIPE_SEG=""
  local lw uq
  while IFS= read -r seg; do
    [ -n "$seg" ] || continue
    if _axonflow_out_of_time; then printf '%s' "$AXONFLOW_SLOW_RULE"; return 0; fi
    _axonflow_split_join_v "$seg" "\"'" ''; uq="$_AXF_SJ"
    # Only a segment that names a destructive program, a shell, a wrapper or
    # a command built at run time ($X, $(...), a backslash) is read word by
    # word (a long here-doc body is hundreds of ordinary lines).
    if [[ "$seg" == *[\$\\]* || "$seg" == *__AXF_SUB__* ]] || _axonflow_ci_match " $uq " "$_AXF_SEATBELT_WORDS"; then
      if _axonflow_catastrophic_segment "$depth" "$seg"; then
        return 0
      fi
    fi
    # Remember a lister (echo ~, ls /, an unfiltered find ~): what it prints
    # is read (_axonflow_lists_protected) only if the next command is
    # `... | xargs rm -rf`.
    read -r first arg _ <<<"$uq"
    _axonflow_base_v "$first"; lw="$_AXF_BASE"
    case "$lw" in
      [Ee][Cc][Hh][Oo]|[Pp][Rr][Ii][Nn][Tt][Ff]|[Ll][Ss]|[Ff][Ii][Nn][Dd]) _AXONFLOW_PIPE_SEG="$seg" ;;
      *) _AXONFLOW_PIPE_SEG="" ;;
    esac
    # Follow cd (a bare cd goes home) for a later relative target: rm -rf .., $PWD, *.
    case "$first" in \\*) first="${first:1}" ;; esac
    case "$first" in
      cd|pushd)
        # Options are not the directory: cd -P ~, cd -- ~ (cd - is).
        case "$arg" in
          -?*)
            local -a cw; local ci=1
            read -r -a cw <<<"$uq"
            while [ "$ci" -lt "${#cw[@]}" ]; do
              case "${cw[$ci]}" in --) ci=$((ci + 1)); break ;; -[LPe@]*) ci=$((ci + 1)) ;; *) break ;; esac
            done
            arg="${cw[$ci]:-}"
            ;;
        esac
        _axonflow_cd_v "$arg"
        ;;
      popd) _AXONFLOW_CWD=""; _AXONFLOW_CWD_SHOWN="" ;;
    esac
  done <<EOF
$(printf '%s\n' "$cmd" | LC_ALL=C awk '
  BEGIN { RS = "\001" }
  { line = (NR > 1 ? line "\001" : "") $0 }
  # The text of each open substitution is a list of pieces (PS), printed at
  # the end: appending to one string copies it, quadratic on a long command.
  function ap(d, x) { PS[U[d], ++PN[U[d]]] = x }
  function pu(u,   k) { for (k = 1; k <= PN[u]; k++) printf "%s", PS[u, k] }
  function pop() { ap(d, "\n"); EX[++ne] = U[d]; d--; ap(d, "__AXF_SUB__") }
  END {
    sub(/\n$/, "", line)
    # One simple command per output line. A $( ) or backtick substitution is
    # its own command (it runs) and stands in its outer command as one word,
    # so `echo "$(date) rm -rf /"` and `rm -rf $(true) ~` read as written.
    # Outside quotes ; | & ( ) { } and newlines split; inside double quotes
    # only a substitution does; inside single quotes nothing does.
    n = split(line, LC, ""); d = 0; q[0] = ""; nu = 0; U[0] = 0; ne = 0; typ[0] = ""; par[0] = 0
    for (i = 1; i <= n; i++) {
      c = LC[i]; cq = q[d]
      if (c == "\\" && cq != "\047") {
        nx = LC[i + 1]
        # A line continuation joins (r\<newline>m is rm).
        if (nx == "\n") { i++; continue }
        ap(d, c nx); i++; continue
      }
      if (cq == "\047") { if (c == "\047") q[d] = ""; ap(d, c); continue }
      # $'"'"'...'"'"' (ANSI-C): a backslash escapes the next character, so \'"'"' does
      # not close it (the backslash case above already copied escapes).
      if (cq == "A") { if (c == "\047") q[d] = ""; ap(d, c); continue }
      if (c == "$" && LC[i + 1] == "\047") { q[d] = "A"; ap(d, "$\047"); i++; continue }
      # ${...} stays one word, but what is inside is code: a $( ) or backtick
      # in it (${x:-$(rm -rf ~)}) is its own command.
      if (c == "$" && LC[i + 1] == "{") { bd[d]++; ap(d, "${"); i++; continue }
      if (c == "}" && bd[d] > 0) { bd[d]--; ap(d, "}"); continue }
      if ((c == "$" && LC[i + 1] == "(") || (c == "`" && typ[d] != "`")) {
        if (c == "$") i++
        d++; q[d] = ""; U[d] = ++nu; par[d] = 0; bd[d] = 0; typ[d] = (c == "`" ? "`" : "$"); continue
      }
      if (c == "`" && typ[d] == "`" && cq == "") {
        pop(); continue
      }
      if (cq == "\"") { if (c == "\"") q[d] = ""; ap(d, c); continue }
      if (c == "\047" || c == "\"") { q[d] = c; ap(d, c); continue }
      if (c == "{" && LC[i + 1] == "}") { ap(d, "{}"); i++; continue }
      if (c == "(") { par[d]++; ap(d, "\n"); continue }
      if (c == ")") {
        if (par[d] > 0) { par[d]--; ap(d, "\n"); continue }
        if (d > 0 && typ[d] == "$") { pop(); continue }
        ap(d, "\n"); continue
      }
      if (index(";|&{}\r\n", c) > 0) { ap(d, "\n"); continue }
      ap(d, c)
    }
    open = 0
    for (k = 0; k <= d; k++) if (q[k] != "") open = 1
    if (d > 0) open = 1
    while (d > 0) { ap(d, "\n"); EX[++ne] = U[d]; d-- }
    pu(0); printf "\n"; for (k = 1; k <= ne; k++) pu(EX[k])
    # A quote left open, or a shell, interpreter or wrapper word anywhere
    # (bash <<< "...", sh -c "...", source <(echo ...), ... | sh): the quoted
    # text may run too, so it is also read with every quote dropped and split
    # on every separator, and a leading echo or printf (whose output a shell
    # would run) is dropped.
    t = tolower(line); gsub(/["\047\\]/, "", t); gsub(/[;&|()`$<>{}\t\r\n]/, " ", t)
    sw = ((" " t " ") ~ /[ \/](sh|ash|bash|zsh|dash|ksh|mksh|rbash|csh|tcsh|fish|busybox|arch|setsid|stdbuf|eval|source|\.|exec|xargs|sudo|doas|su|env|nohup|command|time|watch|parallel|coproc|script|at) /) || (line ~ /\$\047[^\047]*\\/)
    if (open || sw) {
      fb = line; gsub(/["\047\\]/, "", fb); gsub(/[;&|(){}<>`\r]/, "\n", fb)
      m = split(fb, F, "\n")
      for (k = 1; k <= m; k++) {
        x = F[k]; sub(/^[ \t]+/, "", x)
        sub(/^(echo|printf)([ \t]+-[A-Za-z]+)*[ \t]+/, "", x)
        if (x != "") print x
      }
    }
  }' | sed -e 's/^[[:space:]]*[!]//')
EOF
  # Too many brace lists to expand: nothing above denied, so ask.
  if [ "$bover" = 1 ]; then printf '%s' "$AXONFLOW_SLOW_RULE"; return 0; fi
  return 1
}

# _axonflow_argv_unwrap_v <argv...>: sets _AXF_CMD to the command text an
# argv array runs. A shell given its script by -c ([bash, opts..., -lc,
# script], argv[0] by base name: bash, sh, ash, zsh, dash, ksh, mksh, rbash,
# csh, tcsh or fish) runs that script, so the script alone is checked: the
# wrapping shell is not a shell word that turns a quoted here-doc's data
# into code. Every other shape (an option that is not understood, -o with
# -c in one word, words after the script, which the script reads as $0,
# $1 ...) is joined with spaces, as before: ["bash","-lc","rm -rf ~"] then
# reads as bash -lc rm -rf ~.
_axonflow_argv_unwrap_v() {
  local n=$# i=2 x j
  _AXF_CMD=""
  # One join ("$*" with a space), not a string grown word by word: that
  # was quadratic in bash 3.2 (20000 words took 3 s).
  local IFS=' '
  _AXF_CMD="$*"
  [ "$n" -ge 3 ] || return 0
  case "${1##*/}" in bash|sh|ash|zsh|dash|ksh|mksh|rbash|csh|tcsh|fish) ;; *) return 0 ;; esac
  while [ "$i" -lt "$n" ]; do
    x="${!i}"
    case "$x" in
      --rcfile|--init-file) i=$((i + 2)); continue ;;
      --) return 0 ;;
      --[A-Za-z]*) i=$((i + 1)); continue ;;
    esac
    [[ "$x" =~ ^[-+][A-Za-z]+$ ]] || return 0
    case "$x" in
      -*c*)
        case "$x" in *[oO]*) return 0 ;; esac
        j=$((i + 1))
        [ "$j" -eq "$n" ] && _AXF_CMD="${!j}"
        return 0
        ;;
      *c*) return 0 ;;
      *[oO]*) i=$((i + 2)) ;;
      *) i=$((i + 1)) ;;
    esac
  done
  return 0
}

# axonflow_shell_command <tool_name> <tool_input_json>: prints the command a
# Codex shell tool (Bash, exec_command, shell) will run, and returns 1 for any
# other tool. The command is .cmd or .command; an argv array is read by
# _axonflow_argv_unwrap_v (a shell's -c script alone, else the words joined).
axonflow_shell_command() {
  local tool="$1" input="$2" cmd
  case "$tool" in Bash|exec_command|shell) ;; *) return 1 ;; esac
  # jq's @sh quotes every element ('...' with '\'' inside), so the set below
  # only ever assigns words.
  cmd=$(printf '%s' "$input" | jq -r '(.cmd // .command // empty) | if type == "array" then "A " + (map(tostring) | @sh) else "S " + tostring end' 2>/dev/null) || return 1
  case "$cmd" in
    "A "*) eval "set -- ${cmd#A }"; _axonflow_argv_unwrap_v "$@"; cmd="$_AXF_CMD" ;;
    "S "*) cmd="${cmd#S }" ;;
    *) return 1 ;;
  esac
  [ -n "$cmd" ] || return 1
  printf '%s' "$cmd"
}

# axonflow_catastrophic_reason <tool_name> <tool_input_json> [dir]: prints
# the reason and returns 0 when the call is catastrophic. Only shell tools are
# checked. dir is the directory the call runs in (the hook reads it with
# AXONFLOW_JQ_CALL_DIR); relative targets are read from it.
axonflow_catastrophic_reason() {
  local tool="$1" input="$2" cmd
  cmd=$(axonflow_shell_command "$tool" "$input") || return 1
  [ -n "$cmd" ] || return 1
  _axonflow_catastrophic_reason_depth 0 "$cmd" "${3:-}"
}

# The directory a shell call runs in, as jq reads it from the hook input: the
# tool's workdir when it has one (joined to the top-level cwd when relative),
# else the top-level cwd. A cwd or workdir that is not a string, is empty or
# holds anything but printable ASCII (a line break, a NUL, a non-ASCII
# letter) gives no directory; a workdir that cannot be used never falls back
# to cwd. _axonflow_nojq_command_v reads the same, without jq.
AXONFLOW_JQ_CALL_DIR='def ok: type == "string" and . != "" and (explode | all(. >= 32 and . <= 126));
  (if (.cwd | ok) then .cwd else "" end) as $c
  | if (.tool_input | type) == "object" and (.tool_input | has("workdir")) then
      .tool_input.workdir as $w
      | if ($w | ok) then (if ($w | startswith("/")) then $w elif $c != "" then $c + "/" + $w else "" end) else "" end
    else $c end' 

# Printed by axonflow_catastrophic_reason_nojq for a shell call whose command
# it cannot read: the hook denies it as the person's to run (never allows).
AXONFLOW_UNREADABLE_RULE=__AXF_UNREADABLE__

# _axonflow_nojq_command_v <hook_input_json>: the command of a shell call,
# read without jq, into _AXF_CMD. Returns 0 when read, 1 when the call is not
# a shell tool's, 3 when the input or the command is over the size cap
# (_axonflow_size_over), 2 when it is (or its tool cannot be told) and the
# command cannot be read exactly as jq would read it:
#   - a control character other than tab, LF or CR anywhere, a raw one
#     inside the command or the tool's name, or a backslash outside a string;
#   - a key with a backslash (an escape could spell "cmd" or "tool_name");
#   - "tool_name" not exactly once as a key (a decoy nested in tool_input,
#     two documents), or its value not a plain string;
#   - "cmd" and "command" together not exactly once as a key, at any depth,
#     or the value not a string or an array of strings with only \" and \\
#     escapes;
#   - "cwd" more than once at the top level, or "workdir" more than once in
#     tool_input.
# It also reads the directory the call runs in into _AXF_DIR, as
# AXONFLOW_JQ_CALL_DIR does with jq: tool_input's workdir (joined to the
# top-level cwd when relative), else the cwd. A value that is not a string,
# is empty, runs past 4096 bytes or holds anything but printable ASCII
# (raw or as a \u escape) gives no directory, as with jq; \u0020-\u007e are
# decoded.
# One awk pass with RS = '"': each string, and each gap between strings, is
# one record, and every step is linear in its record, so the whole read is
# linear in the input. (In bash 3.2, ${x//...} and a substring per escape
# were quadratic: 20000 line breaks, or 8000 \", took tens of seconds, past
# the hook's timeout.) An array goes through _axonflow_argv_unwrap_v.
_axonflow_nojq_command_v() {
  local input="$1" out rc
  _AXF_CMD=""; _AXF_DIR=""
  # The size cap before any pass over the input.
  [ "${#input}" -le $((AXONFLOW_CHECK_MAX_CMD_BYTES + 4096)) ] || return 3
  out=$(printf '%s' "$input" | LC_ALL=C awk '
    BEGIN { RS = "\""; cc = 0 }
    { R[NR] = $0; t = $0; gsub(/[\t\r\n]/, "", t); if (t ~ /[[:cntrl:]]/) cc = 1 }
    function odd(s) { gsub(/\\\\/, "", s); return substr(s, length(s)) == "\\" }
    # Prints string k (records SA[k]..SB[k]) decoded as jq decodes it, and
    # shell-quoted: \" \\ \/ \n \t \r \b \f (so a line break reaches the
    # seatbelt as one). It exits 2 on any other escape (\u: it is never
    # guessed) or a raw tab or line break, which JSON does not allow.
    function emit(k,    r, p) {
      printf "\047"
      for (r = SA[k]; r <= SB[k]; r++) {
        p = R[r]
        if (p ~ /[\t\r\n]/) exit 2
        gsub(/\\\\/, "\001", p)
        if (r < SB[k]) p = substr(p, 1, length(p) - 1) "\""
        gsub(/\\n/, "\n", p); gsub(/\\t/, "\t", p); gsub(/\\r/, "\r", p)
        gsub(/\\\//, "/", p); gsub(/\\b/, "\010", p); gsub(/\\f/, "\014", p)
        if (index(p, "\\")) exit 2
        gsub(/\001/, "\\", p)
        gsub(/\047/, "\047\\\047\047", p)
        printf "%s", p
      }
      printf "\047"
    }
    # Brackets opened minus closed in the text between strings.
    function br(g,    o) { o = g; return gsub(/[{[]/, "", o) - gsub(/[]}]/, "", g) }
    # String k decoded as a directory: as jq decodes it, or DX when jq would
    # give a name the seatbelt does not take (\u outside printable ASCII, a
    # line break, past 4096 bytes). Exits 2 on an escape jq refuses.
    function ddec(k,    r, p, out, n, i, parts, h, v) {
      out = ""
      for (r = SA[k]; r <= SB[k]; r++) {
        p = R[r]
        if (p ~ /[\t\r\n]/) exit 2
        if (r < SB[k]) p = substr(p, 1, length(p) - 1) "\""
        out = out p
        # The cap is on the decoded name: keep up to 6 x 4096 + 6 raw bytes
        # (one escape is at most 6), decode, then drop past 4096.
        if (length(out) > 24582) return DX
      }
      gsub(/\\\\/, "\001", out)
      n = split(out, parts, /\\u/)
      out = parts[1]
      for (i = 2; i <= n; i++) {
        h = substr(parts[i], 1, 4)
        if (h !~ /^[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]$/) exit 2
        v = (index("0123456789abcdef", tolower(substr(h, 1, 1))) - 1) * 4096 + (index("0123456789abcdef", tolower(substr(h, 2, 1))) - 1) * 256 + (index("0123456789abcdef", tolower(substr(h, 3, 1))) - 1) * 16 + (index("0123456789abcdef", tolower(substr(h, 4, 1))) - 1)
        if (v < 32 || v > 126) return DX
        out = out sprintf("%c", v == 92 ? 1 : v) substr(parts[i], 5)
      }
      gsub(/\\n/, "\n", out); gsub(/\\t/, "\t", out); gsub(/\\r/, "\r", out)
      gsub(/\\\//, "/", out); gsub(/\\b/, "\010", out); gsub(/\\f/, "\014", out)
      if (index(out, "\\")) exit 2
      gsub(/\001/, "\\", out)
      if (out == "" || out ~ /[^ -~]/ || length(out) > 4096) return DX
      return out
    }
    # The directory value of key k: decoded, or DX when it is not a string.
    function dval(k,    g) {
      g = substr(G[k], index(G[k], ":") + 1)
      if (g !~ /^[ \t\r\n]*$/ || k + 1 > ns || G[k + 1] !~ /^[ \t\r\n]*[,}]/) return DX
      return ddec(k + 1)
    }
    END {
      DX = "\002"
      if (cc || index(R[1], "\\")) exit 2
      # Strings k = 1..ns, records SA[k]..SB[k]; G[k] is the gap after one.
      ns = 0; i = 2
      while (i <= NR) {
        a = i
        while (i <= NR && odd(R[i])) i++
        if (i > NR) exit 2
        ns++; SA[ns] = a; SB[ns] = i; i++
        G[ns] = (i <= NR) ? R[i] : ""
        if (index(G[ns], "\\")) exit 2
        i++
      }
      nt = 0; nc = 0; nw = 0; nd = 0; ni = 0
      # d: the depth of string k (1 = a top-level key); P2: the key whose
      # object holds the depth-2 keys (the keys of tool_input).
      d = br(R[1])
      for (k = 1; k <= ns; k++) {
        if (G[k] ~ /^[ \t\r\n]*:/) {
          if (SA[k] != SB[k] || index(R[SA[k]], "\\")) exit 2
          key = R[SA[k]]
          if (key == "tool_name") { nt++; tk = k }
          if (key == "cmd" || key == "command") { nc++; ck = k }
          if (key == "cwd" && d == 1) { nw++; wk = k }
          if (key == "workdir" && d == 2 && P2 == "tool_input") { nd++; dk = k }
          if (key == "tool_input" && d == 1) ni++
          if (d == 1 && G[k] ~ /^[ \t\r\n]*:[ \t\r\n]*[{]/) P2 = key
        }
        d += br(G[k])
      }
      if (nt != 1) exit 2
      g = substr(G[tk], index(G[tk], ":") + 1)
      if (g !~ /^[ \t\r\n]*$/ || tk + 1 > ns || SA[tk + 1] != SB[tk + 1]) exit 2
      tool = R[SA[tk + 1]]
      if (index(tool, "\\") || tool ~ /[\t\r\n]/) exit 2
      if (tool != "Bash" && tool != "exec_command" && tool != "shell") exit 1
      if (nc != 1) exit 2
      # jq takes the last of a duplicate key; this reader cannot tell which, so
      # a second top-level cwd or tool_input, or a second workdir, is unreadable.
      if (nw > 1 || nd > 1 || ni > 1) exit 2
      cv = nw ? dval(wk) : DX
      if (nd) {
        wv = dval(dk)
        if (wv == DX) dir = ""
        else if (substr(wv, 1, 1) == "/") dir = wv
        else if (cv != DX) dir = cv "/" wv
        else dir = ""
      } else dir = (cv == DX) ? "" : cv
      gsub(/\047/, "\047\\\047\047", dir)
      printf "\047%s\047\n", dir
      g = substr(G[ck], index(G[ck], ":") + 1)
      if (g ~ /^[ \t\r\n]*$/) {
        if (ck + 1 > ns || G[ck + 1] !~ /^[ \t\r\n]*[,}]/) exit 2
        printf "S "; emit(ck + 1); exit 0
      }
      if (g !~ /^[ \t\r\n]*\[[ \t\r\n]*$/) exit 2
      printf "A"
      for (k = ck + 1; k <= ns; k++) {
        printf " "; emit(k)
        if (G[k] ~ /^[ \t\r\n]*\]/) exit 0
        if (G[k] !~ /^[ \t\r\n]*,[ \t\r\n]*$/) exit 2
      }
      exit 2
    }')
  rc=$?
  case "$rc" in 0) ;; 1) return 1 ;; *) return 2 ;; esac
  # The first line is the directory, shell-quoted (it holds no line break).
  eval "_AXF_DIR=${out%%$'\n'*}"; out="${out#*$'\n'}"
  case "$out" in
    "S "*) eval "_AXF_CMD=${out#S }" ;;
    "A "*) eval "set -- ${out#A }"; _axonflow_argv_unwrap_v "$@" ;;
    *) return 2 ;;
  esac
  [ -n "$_AXF_CMD" ] || return 2
  _axonflow_size_over "$_AXF_CMD" >/dev/null && return 3
  return 0
}

# axonflow_catastrophic_reason_nojq <hook_input_json>: the same check when jq
# is missing. Prints the reason and returns 0 when the call is catastrophic,
# or prints AXONFLOW_UNREADABLE_RULE when it is a shell call whose command
# cannot be read (_axonflow_nojq_command_v), or AXONFLOW_OVERSIZE_RULE when
# it is over the size cap: never an allow. Returns 1 when
# the command was read and is not catastrophic, or the call is not a shell's.
axonflow_catastrophic_reason_nojq() {
  local rc
  _axonflow_nojq_command_v "$1"; rc=$?
  case "$rc" in
    0) _axonflow_catastrophic_reason_depth 0 "$_AXF_CMD" "$_AXF_DIR" ;;
    2) printf '%s' "$AXONFLOW_UNREADABLE_RULE"; return 0 ;;
    3) printf '%s' "$AXONFLOW_OVERSIZE_RULE"; return 0 ;;
    *) return 1 ;;
  esac
}

# --- local audit log -------------------------------------------------------

# _axonflow_redact: stdin to stdout with likely secrets replaced.
_axonflow_redact() {
  local in
  in=$(cat)
  # mysql -pSECRET: the password is glued to -p (only for the mysql family,
  # where -p takes one; find -print and gcc -pthread do not).
  case "$in" in
    *mysql*|*mariadb*) in=$(printf '%s' "$in" | LC_ALL=C sed -E 's/(^|[[:space:]])-p[^[:space:]]+/\1-p[REDACTED]/g') ;;
  esac
  printf '%s' "$in" | LC_ALL=C sed -E \
    -e 's/-----BEGIN [A-Z ]*PRIVATE KEY-----.*/[REDACTED private key]/' \
    -e 's/(AKIA|ASIA)[0-9A-Z]{16}/[REDACTED]/g' \
    -e 's/(sk-|sk_live_|rk_live_|ghp_|gho_|ghs_|github_pat_|xox[abpr]-|glpat-|npm_)[A-Za-z0-9_-]{8,}/[REDACTED]/g' \
    -e 's/eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}/[REDACTED]/g' \
    -e 's#([A-Za-z][A-Za-z0-9+.-]*://[^/:@[:space:]]+):[^@/[:space:]]+@#\1:[REDACTED]@#g' \
    -e 's/(^|[[:space:]])(-u|--user)[[:space:]]+([^:[:space:]]+):[^[:space:]]+/\1\2 \3:[REDACTED]/g' \
    -e 's/(--password|--passwd|--pass|_authToken|_auth|_password)([[:space:]=]+)[^[:space:]]+/\1\2[REDACTED]/g' \
    -e 's/([Bb]earer|[Bb]asic)[[:space:]]+[A-Za-z0-9._~+\/=-]{8,}/\1 [REDACTED]/g' \
    -e 's/([Pp][Aa][Ss][Ss]([Ww][Oo][Rr][Dd]|[Ww][Dd])?|[Ss][Ee][Cc][Rr][Ee][Tt]|[Tt][Oo][Kk][Ee][Nn]|[Aa][Pp][Ii][-_]?[Kk][Ee][Yy])([^=:[:space:]]{0,20}["'"'"']?[[:space:]]*[=:][[:space:]]*)["'"'"']?[^[:space:]"'"'"']+/\1\3[REDACTED]/g'
}

# axonflow_degraded_log <kind> <detail> <tool_name> <statement> <session_id> <cwd>
# Appends one JSON line to ~/.config/axonflow/degraded-audit.jsonl (0600,
# directory 0700; AXONFLOW_CONFIG_DIR is honored), so calls that ran without
# governance can be reconciled later. <kind> is unlinked, limit, seatbelt,
# host_management, read_only or auth_failure (the shared vocabulary of every
# AxonFlow plugin; read_only is a read-only tool a fail-closed deny let run,
# auth_failure a self-hosted call that ran after a rejected credential);
# <statement> is what the hook sends to check_policy: only its SHA-256 and its
# first 500 characters are kept, with likely secrets (keys, tokens, passwords,
# private keys) replaced by [REDACTED]. Append-only; at 5 MB the file moves to
# degraded-audit.jsonl.1 (replacing the previous one), so it stays bounded.
# A symlinked log is never written through. Never fails the hook.
axonflow_degraded_log() {
  local kind="$1" detail="$2" tool="$3" statement="$4" sid="$5" cwd="$6" line sha head size
  (
    umask 077
    if [ ! -d "$_AXONFLOW_DEGRADED_LOG_DIR" ]; then
      # Only a directory this plugin creates is chmod-ed.
      mkdir -p "$_AXONFLOW_DEGRADED_LOG_DIR" 2>/dev/null && chmod 0700 "$_AXONFLOW_DEGRADED_LOG_DIR" 2>/dev/null
    fi
    [ -L "$AXONFLOW_DEGRADED_LOG" ] && exit 0
    size=$({ wc -c <"$AXONFLOW_DEGRADED_LOG"; } 2>/dev/null | tr -d ' ')
    if [[ "$size" =~ ^[0-9]+$ ]] && [ "$size" -gt 5242880 ]; then
      # A symlink at .1 is removed (the link, never its target), so rotation
      # cannot be blocked and never writes through it.
      [ -L "$AXONFLOW_DEGRADED_LOG.1" ] && rm -f -- "$AXONFLOW_DEGRADED_LOG.1" 2>/dev/null
      [ -e "$AXONFLOW_DEGRADED_LOG.1" ] && [ ! -f "$AXONFLOW_DEGRADED_LOG.1" ] || mv -f "$AXONFLOW_DEGRADED_LOG" "$AXONFLOW_DEGRADED_LOG.1" 2>/dev/null
    fi
    sha=$(printf '%s' "$statement" | { shasum -a 256 2>/dev/null || sha256sum 2>/dev/null; } | awk '{print $1}')
    head=$(printf '%s' "$statement" | cut -c1-500 | head -c 2000 | _axonflow_redact)
    line=$(jq -cn \
      --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --arg client "${AXONFLOW_CLIENT_HEADER:-codex-plugin}" \
      --arg kind "$kind" --arg detail "$detail" --arg tool "$tool" \
      --arg sid "$sid" --arg cwd "$cwd" --arg sha "$sha" \
      --arg head "$head" \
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
  dir="$(cd "${BASH_SOURCE[0]%/*}/.." 2>/dev/null && pwd)"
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

# axonflow_limit_resume_text <limit_type> <deadline_epoch>: when governance
# resumes. The plan's period reset from the envelope when the upgrade-prompt
# handler validated one (AXONFLOW_LIMIT_RESUMES_AT), the stamp's deadline
# otherwise.
axonflow_limit_resume_text() {
  if [ -n "${AXONFLOW_LIMIT_RESUMES_AT:-}" ]; then
    printf '%s' "$AXONFLOW_LIMIT_RESUMES_AT"
  else
    axonflow_limit_reset_text "$1" "$2"
  fi
}

# The limit warning names the Hosted plan when the server's envelope did
# (AXONFLOW_LIMIT_PLAN, sanitised by scripts/upgrade-prompt.sh); without it (an
# older server) the earlier wording is kept.
axonflow_limit_message() {
  local type="$1" deadline="$2"
  if [ -n "${AXONFLOW_LIMIT_PLAN:-}" ]; then
    printf '%s' "AxonFlow: your ${AXONFLOW_LIMIT_PLAN} plan reached its limit ($(axonflow_limit_fact_plain "$type")). AxonFlow is not governing calls until $(axonflow_limit_resume_text "$type" "$deadline") or an upgrade: ${AXONFLOW_LIMIT_UPGRADE_LINK:-https://getaxonflow.com/saas-pricing/}. Tool calls are allowed, except a local catastrophic-command check, and they are logged locally to ${AXONFLOW_DEGRADED_LOG}."
    return 0
  fi
  printf '%s' "AxonFlow governance is OFF until $(axonflow_limit_reset_text "$type" "$deadline"): $(axonflow_limit_fact_plain "$type"). Tool calls are allowed, except a local catastrophic-command check, and they are logged locally to ${AXONFLOW_DEGRADED_LOG}."
}

axonflow_limit_reminder() {
  if [ -n "${AXONFLOW_LIMIT_PLAN:-}" ]; then
    printf '%s' "AxonFlow governance is still OFF until $(axonflow_limit_resume_text "$1" "$2") or an upgrade (your ${AXONFLOW_LIMIT_PLAN} plan reached its limit)."
    return 0
  fi
  printf '%s' "AxonFlow governance is still OFF until $(axonflow_limit_reset_text "$1" "$2") ($(printf '%s' "$1" | tr -cd 'a-z_' | cut -c1-40))."
}

# axonflow_seatbelt_off: 0 while the person has switched the seatbelt off by
# creating ~/.config/axonflow/seatbelt-off (a regular file, not a symlink).
# There is no environment switch: a repository can set the hooks'
# environment. The file is a protected path, so the agent cannot create it;
# every call made while it exists is logged locally.
AXONFLOW_SEATBELT_OFF_FILE="${HOME}/.config/axonflow/seatbelt-off"
axonflow_seatbelt_off() {
  [ -f "$AXONFLOW_SEATBELT_OFF_FILE" ] && [ ! -L "$AXONFLOW_SEATBELT_OFF_FILE" ]
}

axonflow_seatbelt_reason() {
  printf '%s' "AxonFlow seatbelt: blocked a catastrophic command ($1). This check runs locally and stays on even when AxonFlow governance is degraded. If you, not the agent, need to run it: create ~/.config/axonflow/seatbelt-off yourself in a terminal, run it, then delete that file."
}

# axonflow_oversize_message <why>: the deny for a command over the size cap
# (_axonflow_size_over). It does not repeat the command.
axonflow_oversize_message() {
  printf '%s' "AxonFlow: this command needs you, not the agent, because it is too large to check ($1). Codex cannot ask for approval from a hook, so it is blocked. If you want it done, run it yourself in a terminal."
}

# axonflow_nojq_unreadable_message: the deny for a shell call whose command
# the hook cannot read without jq (axonflow_catastrophic_reason_nojq): the
# person's to run, never allowed unchecked.
axonflow_nojq_unreadable_message() {
  printf '%s' "AxonFlow: this command needs you, not the agent, because AxonFlow cannot read it without jq, so its local safety check cannot run. Codex cannot ask for approval from a hook, so it is blocked. Install jq, or run it yourself in a terminal."
}

# axonflow_unparsable_message: the deny for hook input jq cannot parse.
axonflow_unparsable_message() {
  printf '%s' "AxonFlow: this command needs you, not the agent, because AxonFlow could not read the call (its hook input is not one valid JSON object), so its checks cannot run. Codex cannot ask for approval from a hook, so it is blocked. Run it yourself in a terminal."
}

# Shown once per session when a self-hosted hook runs without jq or curl
# (#110): the call is allowed after the local floor, never silently.
AXONFLOW_DEPS_MISSING_MESSAGE="AxonFlow: jq/curl missing, governance degraded to the local safety floor; install them"

# axonflow_deps_missing_notice <hook_input_json>: prints the warning as
# {"systemMessage": ...} on the first such call of a session (and logs it
# locally when jq is there to write the log); nothing when a governance-off
# deny is pending. Needs neither jq nor curl.
axonflow_deps_missing_notice() {
  local sid missing=""
  [ -n "${_AXONFLOW_OFF_PENDING:-}" ] && return 0
  command -v jq >/dev/null 2>&1 || missing="jq"
  command -v curl >/dev/null 2>&1 || missing="${missing:+$missing and }curl"
  sid=$(printf '%s' "$1" | tr '\r\n' '  ' | sed -n -E 's/.*"session_id"[[:space:]]*:[[:space:]]*"([^"\\]*)".*/\1/p' | head -1)
  [ "$(axonflow_degraded_notice_due deps-missing "$sid")" = full ] || return 0
  axonflow_degraded_log deps_missing "$missing missing: allowed after the local floor, not sent to AxonFlow" "${TOOL_NAME:-}" "" "$sid" "${HOOK_CWD:-}"
  printf '{"systemMessage":"%s"}\n' "$AXONFLOW_DEPS_MISSING_MESSAGE"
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
  dir="$(cd "${BASH_SOURCE[0]%/*}/.." 2>/dev/null && pwd)"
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
  # Every command on the list is short. The word loop below is quadratic in
  # bash 3.2 (1 MB of short words took 38 s, past the hook's timeout), so a
  # longer command is never on the list and is never split.
  [ "${#cmd}" -le 4096 ] || return 1
  case "$cmd" in *[\;\&\|\`\$\(\)\{\}\<\>\*\?\~\\]*|*$'\n'*|*$'\r'*) return 1 ;; esac
  read -r -a words <<<"$cmd"
  for w in "${!words[@]}"; do
    case "${words[$w]}" in \"*\"|\'*\') words[w]="${words[$w]:1:${#words[$w]}-2}" ;; esac
  done
  dir="$(cd "${BASH_SOURCE[0]%/*}/.." 2>/dev/null && pwd)"
  case "${#words[@]}:${words[*]}" in
    "3:codex plugin list"|"3:codex mcp list") return 0 ;;
    "2:node $dir/hosted-link.mjs"|"3:node $dir/hosted-link.mjs --help") return 0 ;;
    "2:$dir/axonflow-off.sh on"|"2:$dir/axonflow-off.sh status") return 0 ;;
    "3:bash $dir/axonflow-off.sh on"|"3:bash $dir/axonflow-off.sh status") return 0 ;;
    "3:sh $dir/axonflow-off.sh on"|"3:sh $dir/axonflow-off.sh status") return 0 ;;
  esac
  return 1
}

# axonflow_normalize_paths <text>: <text> with the home directory spelled
# out (`~/`, `$HOME`, `${HOME}`) and every path's `//`, `/./` and `x/../`
# collapsed, so a governance path is matched however it is written.
axonflow_normalize_paths() {
  local t="$1" prev n=0
  t="${t//\$\{HOME\}/$HOME}"
  t="${t//\$HOME/$HOME}"
  t=$(printf '%s' "$t" | sed -E "s#(^|[[:space:]=:'\"])~/#\\1${HOME//#/\\#}/#g")
  while :; do
    prev="$t"
    t=$(printf '%s' "$t" | sed -E -e 's#//+#/#g' -e 's#/\./#/#g' -e 's#/\.$#/#' -e 's#/[^/[:space:]]+/\.\./#/#' -e 's#/[^/[:space:]]+/\.\.([[:space:]]|$)#/\1#')
    [ "$t" = "$prev" ] && break
    # One ".." per pass: bounded (axonflow_governance_off_reason denies a
    # command with more than AXONFLOW_DOTDOT_MAX of them before this runs).
    n=$((n + 1)); [ "$n" -lt 64 ] || break
  done
  printf '%s' "$t"
}

# _axonflow_config_dir: AxonFlow's config directory (credentials, the local
# log, the linked-session markers), normalized.
_axonflow_config_dir() {
  axonflow_normalize_paths "${_AXONFLOW_DEGRADED_LOG_DIR%/}"
}

# _axonflow_touches_config <path text>: 0 when the (normalized) text names
# AxonFlow's config directory (or the directory itself). Reading, moving,
# chmod-ing or editing anything there (a credential, its expires_at or
# endpoint, a linked-session marker) can turn a linked install into an
# unlinked one, so it is the person's to do.
# _axonflow_names_dir_with_write <text> <dir>: 0 when <text> names <dir>
# itself (not a path below it) and holds a write verb.
# _axonflow_lc <text>: the text in lower case. macOS file names are case
# insensitive, so ~/.CONFIG/AxonFlow names ~/.config/axonflow: every
# protected-path match compares lower-cased text with lower-cased paths.
_axonflow_lc() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

_axonflow_names_dir_with_write() {
  local t="$1" d="$2" h
  h=$(_axonflow_lc "$HOME")
  [ -n "$d" ] && [ "$d" != / ] && [ "$d" != "$h" ] || return 1
  case "$t" in *"$d"|*"$d"/|*"$d"[[:space:]\;\&\|\)\<\>\`\'\"]*|*"$d"/[[:space:]\;\&\|\)\<\>\`\'\"]*) ;; *) return 1 ;; esac
  # The verb is looked for with the home directory written as ~ again: a
  # home such as /Users/cp is not a write.
  [ -n "$h" ] && [ "$h" != / ] && t="${t//"$h"/\~}"
  printf '%s' "$t" | grep -Eq '(^|[^A-Za-z0-9_.-])(mv|rm|rmdir|cp|ln|chmod|chown|chflags|tar|rsync|unlink|trash|install)([^A-Za-z0-9_.-]|$)'
}

_axonflow_touches_config() {
  local t c ca d
  t=$(_axonflow_lc "$(axonflow_normalize_paths "$1")")
  c=$(_axonflow_lc "$(_axonflow_config_dir)")
  [ -n "$c" ] && [ "$c" != / ] || return 1
  case "$t" in *"$c"/*|*"$c"|*"$c"[[:space:]\;\&\|\)\<\>\`\'\"]*) return 0 ;; esac
  # The cache directory's axonflow folder (the second copy of the linked
  # markers and the throttle stamp), and anything in it.
  ca=$(_axonflow_lc "$(axonflow_normalize_paths "${XDG_CACHE_HOME:-$HOME/.cache}/axonflow")")
  case "$t" in *"$ca"/*|*"$ca"|*"$ca"[[:space:]\;\&\|\)\<\>\`\'\"]*) return 0 ;; esac
  # The default spellings too, wherever the variables above point
  # (the install-linked marks are written there as well).
  for d in "$HOME/.config/axonflow" "$HOME/.cache/axonflow"; do
    d=$(_axonflow_lc "$(axonflow_normalize_paths "$d")")
    case "$t" in *"$d"/*|*"$d"|*"$d"[[:space:]\;\&\|\)\<\>\`\'\"]*) return 0 ;; esac
  done
  # The folders above them (~/.config, ~/.cache), named themselves with a
  # write verb: moving or removing one takes the credential or the markers
  # with it.
  for d in "${c%/*}" "${ca%/*}"; do
    _axonflow_names_dir_with_write "$t" "$d" && return 0
  done
  # A bare, relative `axonflow` path segment in a command that names a
  # .config or .cache directory (cd ~/.config; mv axonflow x).
  case "$t" in *.config*|*.cache*)
    printf '%s' "$t" | grep -Eq '(^|[[:space:]=:;&|(<>`'"'"'"])axonflow(/|$|[[:space:];&|)<>`'"'"'"])' && return 0 ;;
  esac
  printf '%s' "$t" | grep -Eq '(^|[^a-z0-9_])axonflow_config_dir([^a-z0-9_]|$)' && return 0
  # The files by name, so a relative path (cd ~/.config; ... axonflow/...)
  # is caught too.
  printf '%s' "$t" | grep -Eq '(^|[^a-z0-9_.-])(axonflow/)?(hosted-[a-z-]+\.json|try-registration\.json|user-token\.json|linked-sessions|install-linked|seatbelt-off|trusted-env|throttle-until)([^a-z0-9_.-]|$)'
}

# --- protected paths, read as the shell reads them (#136 237510a) ----------
# The helpers below are axonflow-claude-plugin #136's (merged head 237510a),
# verbatim: the path, command and segment readers, and the time and size
# budgets (_axonflow_out_of_time, _axonflow_brace_over, _axonflow_base_v and
# _axonflow_drop_data_heredocs sit in the guard section). The ones that name
# files are this host's: _axonflow_pcache, _axonflow_protected_hit_v,
# _axonflow_near_protected, _axonflow_host_plugin_paths,
# _axonflow_config_paths, _axonflow_glob_word_hit and _axonflow_protected_shell
# (#136's axonflow_touches_protected_config, read through this host's
# interface). Codex's project config is .codex/config.toml and
# .codex/hooks.json where #136 has .claude/settings*.json, and all of ~/.codex
# is the plugin's (asked on a write).

# _axonflow_mark_dirs: AxonFlow's directories (config, ~/.config/axonflow,
# the cache's axonflow folder, ~/.cache/axonflow), one per line.
_axonflow_mark_dirs() {
  local m
  while IFS= read -r m; do [ -n "$m" ] && printf '%s\n' "${m%/*}"; done < <(_axonflow_install_markers)
  return 0
}

# The files in those directories that can switch governance off.
AXONFLOW_PROTECTED_NAMES="hosted-codex.json try-registration.json user-token.json degraded-audit.jsonl install-linked linked-sessions seatbelt-off trusted-env throttle-until codex-governance-off"

# The protected-config check's budget: a longer command, or one with more
# path words, is asked, never allowed (the hook must answer inside its
# 15-second timeout, after which Claude Code runs the call anyway).
AXONFLOW_CHECK_MAX_BYTES=262144
AXONFLOW_CHECK_MAX_WORDS=600
# And a time budget for the seatbelt and this check together, counted from
# _AXF_CHECK_T0 (set by the hook): past it the call is asked. The seatbelt
# then returns AXONFLOW_SLOW_RULE, which the hook reads as "ask", not deny.
AXONFLOW_CHECK_MAX_SECONDS=6
AXONFLOW_SLOW_RULE=__AXF_SLOW__
# More brace lists than this in one command are not expanded (each word is
# read as a glob plus its pieces) and the call is asked.
AXONFLOW_BRACE_MAX_GROUPS=128
AXONFLOW_SLOW_REASON="a command too long or complex to check in time"
# A size cap before any per-word work (a host fix over #136 237510a, the
# same as the Cursor and Claude follow-ups): a command over
# AXONFLOW_CHECK_MAX_CMD_BYTES, or with a single word over
# AXONFLOW_CHECK_MAX_WORD_BYTES, is never read. In bash 3.2 some pattern
# operations are quadratic in a word's length (${w#*=} on a 240 KB word took
# 24 s), and past the hook's 15-second timeout Codex runs the call anyway;
# the cap keeps every such cost small. Such a command is the person's to
# run. Here-doc bodies that are data are not counted (a file written by a
# here-doc). AXONFLOW_CHECK_MAX_BYTES above (256 KB, raw) stays the outer cap.
AXONFLOW_CHECK_MAX_CMD_BYTES=65536
AXONFLOW_CHECK_MAX_WORD_BYTES=16384
AXONFLOW_OVERSIZE_RULE=__AXF_OVERSIZE__
# The text checks resolve one ".." per pass (axonflow_normalize_paths): more
# than this many in a command is the person's.
AXONFLOW_DOTDOT_MAX=48

# _axonflow_size_over <command>: prints why and returns 0 when the command is
# over the size cap. Linear: the length; past AXONFLOW_CHECK_MAX_WORD_BYTES
# the data here-doc bodies dropped (only when there is a <<), the length
# again, then one awk pass for the longest word.
_axonflow_size_over() {
  local c="$1" m
  [ "${#c}" -gt "$AXONFLOW_CHECK_MAX_WORD_BYTES" ] || return 1
  if [ "${#c}" -gt "$AXONFLOW_CHECK_MAX_BYTES" ]; then
    printf '%s' "a command over $AXONFLOW_CHECK_MAX_BYTES bytes"; return 0
  fi
  case "$c" in *'<<'*) c=$(printf '%s\n' "$c" | _axonflow_drop_data_heredocs) ;; esac
  if [ "${#c}" -gt "$AXONFLOW_CHECK_MAX_CMD_BYTES" ]; then
    printf '%s' "a command over $AXONFLOW_CHECK_MAX_CMD_BYTES bytes"; return 0
  fi
  [ "${#c}" -gt "$AXONFLOW_CHECK_MAX_WORD_BYTES" ] || return 1
  m=$(printf '%s\n' "$c" | LC_ALL=C awk '{ for (i = 1; i <= NF; i++) if (length($i) > m) m = length($i) } END { print m + 0 }')
  [[ "$m" =~ ^[0-9]+$ ]] || m=$((AXONFLOW_CHECK_MAX_WORD_BYTES + 1))
  [ "$m" -gt "$AXONFLOW_CHECK_MAX_WORD_BYTES" ] || return 1
  printf '%s' "a single word over $AXONFLOW_CHECK_MAX_WORD_BYTES bytes"; return 0
}

# _axonflow_norm_path_v <path> [cwd]: sets _AXF_NP to an absolute path with
# ~, $HOME and ${HOME} expanded, a relative path taken from <cwd>, and ".",
# ".." and "//" resolved (by text: symlinks are not followed); 1 when a
# relative path has no cwd. Glob characters are kept. No subshell: it runs
# once per word. _axonflow_norm_path prints the same.
_axonflow_norm_path_v() {
  local p="$1" cwd="${2:-}" part out="" k=0 j nog=0 ifs_save="$IFS"
  local -a st
  _axonflow_firmlink_v "$p"; p="$_AXF_FL"
  # shellcheck disable=SC2088 # a literal ~ is matched here, then expanded
  case "$p" in
    "~") p="$HOME" ;;
    "~/"*) p="$HOME/${p#\~/}" ;;
    '$HOME'|'${HOME}') p="$HOME" ;;
    '$HOME/'*) p="$HOME/${p#\$HOME/}" ;;
    '${HOME}/'*) p="$HOME/${p#\$\{HOME\}/}" ;;
  esac
  case "$p" in
    /*) ;;
    *) [ -n "$cwd" ] || return 1; p="$cwd/$p" ;;
  esac
  # Already clean (no ".", ".." or empty part): nothing to resolve.
  case "$p" in
    */.|*/..|*/./*|*/../*|*//*) ;;
    *) p="${p%/}"; _AXF_NP="${p:-/}"; return 0 ;;
  esac
  case "$-" in *f*) nog=1 ;; esac
  set -f; IFS=/
  for part in $p; do
    case "$part" in
      ''|.) ;;
      ..) [ "$k" -gt 0 ] && k=$((k - 1)) ;;
      *) st[$k]="$part"; k=$((k + 1)) ;;
    esac
  done
  IFS="$ifs_save"; [ "$nog" = 1 ] || set +f
  j=0
  while [ "$j" -lt "$k" ]; do out="$out/${st[$j]}"; j=$((j + 1)); done
  _axonflow_firmlink_v "${out:-/}"; _AXF_NP="$_AXF_FL"
}

_axonflow_norm_path() { _axonflow_norm_path_v "$@" || return 1; printf '%s' "$_AXF_NP"; }

_axonflow_pcache_reset() { _AXF_PC_KEY=""; }

# _axonflow_re_escape <text>: sets _AXF_RE to the text as an ERE that
# matches it literally.
_axonflow_re_escape() {
  local t="$1" o="" c i
  for ((i = 0; i < ${#t}; i++)); do
    c="${t:$i:1}"
    case "$c" in [][\\.^\$*+?{}\(\)\|]) o="$o\\$c" ;; *) o="$o$c" ;; esac
  done
  _AXF_RE="$o"
}

# _axonflow_glob_names <pattern> <path> [parent]: 0 when <pattern> (a path,
# or a glob the shell would expand) can name <path> or something under it,
# or, with [parent] = 1, a directory above it. A wildcard never matches "/"
# (the shell's expansion does not), so the pattern is compared one level at a
# time: cut to as many "/" as the path has, or the path cut to as many as the
# pattern has. A literal path is the pattern that names itself. Callers set
# nocasematch.
_axonflow_glob_names() {
  local p="$1" t="$2" parent="${3:-0}" ps ts n cut rest
  _axonflow_split_join_v "$p" / ''; ps="$_AXF_SJN"
  _axonflow_split_join_v "$t" / ''; ts="$_AXF_SJN"
  if [ "$ps" -eq "$ts" ]; then
    # shellcheck disable=SC2053 # a glob on purpose
    [[ "$t" == $p ]]
    return
  fi
  if [ "$ps" -gt "$ts" ]; then
    # Under <path>: the pattern's first levels must name it.
    cut=""; rest="$p"; n=0
    while [ "$n" -le "$ts" ]; do
      case "$rest" in */*) cut="$cut${rest%%/*}/"; rest="${rest#*/}" ;; *) cut="$cut$rest"; rest="" ;; esac
      n=$((n + 1))
    done
    cut="${cut%/}"
    # shellcheck disable=SC2053
    [[ "$t" == $cut ]]
    return
  fi
  [ "$parent" = 1 ] || return 1
  cut=""; rest="$t"; n=0
  while [ "$n" -le "$ps" ]; do
    case "$rest" in */*) cut="$cut${rest%%/*}/"; rest="${rest#*/}" ;; *) cut="$cut$rest"; rest="" ;; esac
    n=$((n + 1))
  done
  cut="${cut%/}"
  # shellcheck disable=SC2053
  [[ "$cut" == $p ]]
}

_axonflow_protected_hit() { _axonflow_protected_hit_v "$@" || return 1; printf '%s' "$_AXF_HIT"; }

# _axonflow_plugin_path_hit_v <normalized path or glob>: 0, setting _AXF_HIT,
# when the path is one of the plugin's own files: anything under
# ~/.claude/plugins (or CLAUDE_CONFIG_DIR/plugins: the installed copy, the
# marketplaces, the data) or under this plugin's root (CLAUDE_PLUGIN_ROOT,
# and the directory this library was loaded from). An agent that edits the
# hooks defeats every rule here, so a write there is asked. Case is ignored,
# as above. _axonflow_plugin_path_hit prints the same.
_axonflow_plugin_path_hit_v() {
  local p="$1" rc=1 r nocase_was=0
  _AXF_HIT=""
  _axonflow_pcache
  shopt -q nocasematch && nocase_was=1
  shopt -s nocasematch
  # The path, or a glob that can expand to it (~/.cl*/plugins/x).
  case "$p" in
    *[*?[]*)
      for r in "${_AXF_PC_ROOTS[@]+"${_AXF_PC_ROOTS[@]}"}"; do
        if _axonflow_glob_names "$p" "$r"; then rc=0; break; fi
      done
      ;;
    *) [[ "$p" =~ $_AXF_PC_RE_ROOTS ]] && rc=0 ;;
  esac
  [ "$nocase_was" = 1 ] || shopt -u nocasematch
  [ "$rc" = 0 ] && _AXF_HIT="the plugin's own files ($p)"
  return "$rc"
}

_axonflow_plugin_path_hit() { _axonflow_plugin_path_hit_v "$@" || return 1; printf '%s' "$_AXF_HIT"; }

# _axonflow_dir_level_glob <pattern> <hit>: 0 when the pattern is a glob,
# the hit is one of AxonFlow's directories (not a file), and the pattern names
# it at its own level (as many "/" in both), not something inside it.
_axonflow_dir_level_glob() {
  local p="$1" h="$2" d a b nocase_was=0 rc=1
  case "$p" in *[*?[]*) ;; *) return 1 ;; esac
  shopt -q nocasematch && nocase_was=1
  shopt -s nocasematch
  for d in "${_AXF_PC_DIRS[@]+"${_AXF_PC_DIRS[@]}"}"; do
    [[ "$h" == "$d" ]] && { rc=0; break; }
  done
  [ "$nocase_was" = 1 ] || shopt -u nocasematch
  [ "$rc" = 0 ] || return 1
  _axonflow_split_join_v "$p" / ''; a="$_AXF_SJN"
  _axonflow_split_join_v "$h" / ''; b="$_AXF_SJN"
  [ "$a" = "$b" ]
}

# _axonflow_ansic_decode: stdin to stdout with each $'...' word decoded the
# way bash reads it (\x69, \151, \u0069, \n ...) and written as '...'.
_axonflow_ansic_decode() {
  LC_ALL=C awk '
        function oct(s,  i, v) { v = 0; for (i = 1; i <= length(s); i++) v = v * 8 + substr(s, i, 1); return v }
        function hex(s,  i, v, h) { v = 0; for (i = 1; i <= length(s); i++) { h = index("0123456789abcdef", tolower(substr(s, i, 1))) - 1; v = v * 16 + h }; return v }
        { t = (NR > 1 ? t "\n" : "") $0 }
        END {
          n = split(t, TC, ""); i = 1
          while (i <= n) {
            c = TC[i]
            if (c == "$" && TC[i + 1] == "\047") {
              i += 2; printf "%s", "\047"
              while (i <= n) {
                c = TC[i]
                if (c == "\047") { i++; break }
                if (c == "\\") {
                  r = substr(t, i + 1, 12)
                  if (substr(r, 1, 1) == "u" || substr(r, 1, 1) == "U") {
                    # \uHHHH and \UHHHHHHHH: an ASCII code point is that
                    # character; anything else stands as "?".
                    mx = (substr(r, 1, 1) == "u" ? 4 : 8); hd = ""
                    for (k = 2; k <= mx + 1 && index("0123456789abcdefABCDEF", substr(r, k, 1)) > 0; k++) hd = hd substr(r, k, 1)
                    if (hd != "") { v = hex(hd); printf "%s", (v > 0 && v < 128 ? sprintf("%c", v) : "?"); i += 2 + length(hd); continue }
                  }
                  if (match(r, /^x[0-9A-Fa-f][0-9A-Fa-f]?/)) { printf "%s", sprintf("%c", hex(substr(r, 2, RLENGTH - 1))); i += 1 + RLENGTH; continue }
                  if (match(r, /^[0-7][0-7]?[0-7]?/)) { printf "%s", sprintf("%c", oct(substr(r, 1, RLENGTH))); i += 1 + RLENGTH; continue }
                  e = substr(r, 1, 1); m = index("ntrabfve", e)
                  if (m > 0) { printf "%s", substr("\n\t\r\007\b\f\013\033", m, 1); i += 2; continue }
                  printf "%s", e; i += 2; continue
                }
                printf "%s", c; i++
              }
              printf "%s", "\047"
              continue
            }
            printf "%s", c; i++
          }
        }'
}

# _axonflow_canon_cmd <command>: the command as the shell will read its
# words, for every text check below: a line continuation joined, $IFS read
# as a space, $'...' escapes decoded, $"..." read as plain quotes, and every
# backslash and quote dropped (so --unl''ink, --unl$'\x69'nk,
# hosted-li\nk.mjs and "--unlink" all read --unlink). Callers lower-case a
# copy where a name is matched; every match ignores case. Out of scope
# (README): a name built from a variable or an interpreter.
_axonflow_canon_cmd() {
  local c="$1"
  _axonflow_lit_sub_v "$c" "\\"$'\n' ''; c="$_AXF_LS"
  _axonflow_lit_sub_v "$c" "\${IFS}" ' '; _axonflow_lit_sub_v "$_AXF_LS" "\$IFS" ' '; c="$_AXF_LS"
  # $'...' decoded the way bash reads it (\x69, \151, \n): --unl$'\x69'nk
  # is --unlink.
  case "$c" in
    *"\$'"*)
      c=$(printf '%s' "$c" | _axonflow_ansic_decode)
      ;;
  esac
  # $"..." is "...": with every backslash and quote dropped, only the $ goes.
  _axonflow_lit_sub_v "$c" '$"' '"'
  _axonflow_split_join_v "$_AXF_LS" "\\\"'" ''
  printf '%s' "$_AXF_SJ"
}

# _axonflow_segments <canonical command>: one simple command per line (split
# on ; | & ( ) ` and newlines).
_axonflow_segments() {
  # shellcheck disable=SC2020 # each separator becomes a newline
  printf '%s\n' "$1" | LC_ALL=C tr ';|&()`' '\n\n\n\n\n\n'
}

# _axonflow_cmdword_index <words...>: the index of the word a simple command
# runs, after wrappers (sudo, env, nohup, time, exec, command, xargs, nice,
# timeout, doas), their options, NAME=value assignments and the keywords and
# braces that open a list.
_axonflow_cmdword_index() { _axonflow_cmdword_index_v "$@"; printf '%s' "$_AXF_CI"; }

# _axonflow_cmdword_index_v: the same, set in _AXF_CI (no subshell).
_axonflow_cmdword_index_v() {
  local i=0 w wrapper=""
  local -a a=("$@")
  while [ "$i" -lt "${#a[@]}" ]; do
    w="${a[$i]}"
    case "$w" in
      sudo|doas|command|nohup|nice|time|exec|env|xargs|timeout|gtimeout|caffeinate|builtin|busybox|arch|setsid|stdbuf) wrapper="$w" ;;
      '{'|'}'|'!'|if|then|do|else|elif|while|until) ;;
      -*) [ -n "$wrapper" ] || break ;;
      [A-Za-z_]*=*) ;;
      [0-9]*) case "$wrapper" in timeout|gtimeout|nice) ;; *) break ;; esac ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  _AXF_CI="$i"
}

# _axonflow_ci_match <string> <ERE>: [[ string =~ ERE ]] with case ignored.
_axonflow_ci_match() {
  local rc nocase_was=0
  shopt -q nocasematch && nocase_was=1
  shopt -s nocasematch
  [[ "$1" =~ $2 ]]; rc=$?
  [ "$nocase_was" = 1 ] || shopt -u nocasematch
  return "$rc"
}

# _axonflow_cmd_writes <canonical command>: 0 when the command has a verb or
# operator that writes files: a redirection; rm, rmdir, mv, cp, ln, touch,
# tee, chmod, chown, chflags, install, rsync, dd, truncate, mkdir, unlink,
# patch, tar, unzip, ditto, wget, an editor (vim, vi, nvim, ex, ed); an
# in-place sed, perl (-i, -pi, -0pi) or awk (-i inplace); curl -o/-O/--output;
# an interpreter given code inline (python -c, node -e, ...); git with any
# subcommand but status, log, diff or show. An interpreter's write from a
# file is not seen (README).
_axonflow_cmd_writes() {
  local c seg i g w
  local -a ws
  c=$(printf '%s' "$1" | tr '\n\t' '  ')
  case "$c" in *'>'*) return 0 ;; esac
  printf ' %s ' "$c" | LC_ALL=C grep -qiE '[[:space:];&|(`/]((rm|rmdir|mv|cp|ln|touch|tee|chmod|chown|chflags|install|rsync|dd|truncate|mkdir|unlink|patch|tar|unzip|ditto|wget|vim|vi|nvim|ex|ed)[[:space:]]|(sed|gsed|perl)[[:space:]][^;&|]*-[a-z0-9]*i|g?awk[[:space:]][^;&|]*-i[[:space:]]*inplace|curl[^;&|]*[[:space:]](-[a-z]*o|--output|--remote-name)|(python[0-9.]*|node|ruby|deno|bun|php|lua|osascript)[[:space:]]+(-[a-z]*[ce]|--eval)([[:space:]]|$))' && return 0
  # Only a segment that names git is read word by word.
  _axonflow_ci_match " $c " '[[:space:]/]git[[:space:]]' || return 1
  while IFS= read -r seg; do
    _axonflow_ci_match " $seg " '[[:space:]/]git[[:space:]]' || continue
    set -f; read -r -a ws <<<"$seg" || true; set +f
    [ "${#ws[@]}" -gt 0 ] || continue
    _axonflow_cmdword_index_v "${ws[@]}"; i="$_AXF_CI"
    [ "$i" -lt "${#ws[@]}" ] || continue
    _axonflow_base_v "${ws[$i]}"; g=$(printf '%s' "$_AXF_BASE" | tr '[:upper:]' '[:lower:]')
    [ "$g" = git ] || continue
    i=$((i + 1))
    while [ "$i" -lt "${#ws[@]}" ]; do
      w="${ws[$i]}"
      case "$w" in
        -C|-c|--git-dir|--work-tree|--namespace|--exec-path) i=$((i + 2)) ;;
        -*) i=$((i + 1)) ;;
        *) break ;;
      esac
    done
    case "$(printf '%s' "${ws[$i]:-}" | tr '[:upper:]' '[:lower:]')" in
      ''|status|log|diff|show) ;;
      *) return 0 ;;
    esac
  done < <(_axonflow_segments "$c")
  return 1
}

# _axonflow_find_reaches_config <cwd> <piped> <find arguments...>: 0 when a
# find that deletes or runs a command (-delete, -exec, -execdir, -ok, -okdir;
# or, with <piped> = 1, whose list a later xargs acts on) walks a
# directory holding AxonFlow's files (/, ~, ~/.config, ...) and its name,
# path or regex test can match one of them (find ~ -name '*-linked'
# -delete). A negation or alternative (-not, !, -o) or no test at all counts
# as a match. Case is ignored.
_axonflow_find_reaches_config() {
  local cwd="$1" destructive="$2" k=0 w widen=0 r rn x t pat hit=1 nocase_was=0
  shift 2
  local -a a=("$@") roots tests pats cands
  while [ "$k" -lt "${#a[@]}" ]; do
    case "${a[$k]}" in -*|'('|'!'|')') break ;; esac
    roots[${#roots[@]}]="${a[$k]}"
    k=$((k + 1))
  done
  [ "${#roots[@]}" -gt 0 ] || roots=(.)
  while [ "$k" -lt "${#a[@]}" ]; do
    w="${a[$k]}"
    case "$w" in
      -delete|-exec|-execdir|-ok|-okdir) destructive=1 ;;
      -not|'!'|-o|-or) widen=1 ;;
      -name|-iname|-path|-ipath|-wholename|-iwholename|-regex|-iregex)
        tests[${#tests[@]}]="$w"; pats[${#pats[@]}]="${a[$((k + 1))]:-}"; k=$((k + 1)) ;;
    esac
    k=$((k + 1))
  done
  [ "$destructive" = 1 ] || return 1
  while IFS= read -r x; do
    [ -n "$x" ] || continue
    x=$(_axonflow_norm_path "$x") || continue
    cands[${#cands[@]}]="$x"
  done < <(_axonflow_config_paths)
  shopt -q nocasematch && nocase_was=1
  shopt -s nocasematch
  for r in "${roots[@]}"; do
    rn=$(_axonflow_norm_path "$r" "$cwd") || continue
    for x in "${cands[@]}"; do
      # The root, or a glob root (find ~/.c* ...), holds the file.
      [ "$rn" = / ] || _axonflow_glob_names "$rn" "$x" 1 || continue
      if [ "$widen" = 1 ] || [ "${#tests[@]}" = 0 ]; then hit=0; break 2; fi
      for t in "${!tests[@]}"; do
        pat="${pats[$t]}"
        case "${tests[$t]}" in
          -name|-iname)
            # shellcheck disable=SC2053 # a glob on purpose
            [[ "${x##*/}" == $pat ]] && { hit=0; break 3; } ;;
          -regex|-iregex)
            [[ "$x" =~ ^($pat)$ ]]; case $? in 0|2) hit=0; break 3 ;; esac
            [[ "$r${x#"$rn"}" =~ ^($pat)$ ]]; case $? in 0|2) hit=0; break 3 ;; esac ;;
          *)
            # shellcheck disable=SC2053
            [[ "$x" == $pat ]] && { hit=0; break 3; }
            # shellcheck disable=SC2053 # as find prints it: from the root as written
            [[ "$r${x#"$rn"}" == $pat ]] && { hit=0; break 3; } ;;
        esac
      done
    done
  done
  [ "$nocase_was" = 1 ] || shopt -u nocasematch
  return "$hit"
}

# _axonflow_dest_reaches_config <dest> <cwd>: 0 when a recursive copy, sync,
# move or extract into <dest> can write AxonFlow's files: <dest> is the home
# directory itself or a protected directory (~/.config, ~/.cache, ...).
_axonflow_dest_reaches_config() {
  local n home
  n=$(_axonflow_norm_path "$1" "$2") || return 1
  home=$(_axonflow_norm_path "$HOME") || home="$HOME"
  [ "$(printf '%s' "$n" | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "$home" | tr '[:upper:]' '[:lower:]')" ] && return 0
  _axonflow_protected_hit "$n" "$2" >/dev/null
}

# _axonflow_segment_asks <cwd> <one simple command, canonical>: prints why
# and returns 0 when the command can reach AxonFlow's files without naming
# one: a find that deletes or runs a command on them, or a recursive cp, an
# rsync, ditto, mv or ln, a cpio -p or a pax -rw into the home directory, or
# a tar or unzip that extracts there.
_axonflow_segment_asks() {
  local cwd="$1" i n b k w dest="" extract=0 recursive=0
  local -a ws
  set -f; read -r -a ws <<<"$2" || true; set +f
  n=${#ws[@]}
  [ "$n" -gt 0 ] || return 1
  i=$(_axonflow_cmdword_index "${ws[@]}")
  [ "$i" -lt "$n" ] || return 1
  _axonflow_base_v "${ws[$i]}"; b=$(printf '%s' "$_AXF_BASE" | tr '[:upper:]' '[:lower:]')
  case "$b" in
    find)
      if _axonflow_find_reaches_config "$cwd" 0 "${ws[@]:$((i + 1))}"; then
        printf '%s' "a find that deletes or runs a command on AxonFlow's files"; return 0
      fi
      ;;
    cpio)
      # cpio -p (pass-through) copies the list on stdin into the last operand.
      local pass=0 last=""
      for w in "${ws[@]:$((i + 1))}"; do
        case "$w" in --pass-through) pass=1 ;; --*) ;; -*p*) pass=1 ;; -*) ;; *) last="$w" ;; esac
      done
      if [ "$pass" = 1 ] && [ -n "$last" ] && _axonflow_dest_reaches_config "$last" "$cwd"; then
        printf '%s' "a cpio -p into $last"; return 0
      fi
      ;;
    pax)
      # pax -r -w copies into the last operand.
      local rd=0 wr=0 last=""
      for w in "${ws[@]:$((i + 1))}"; do
        case "$w" in -*) case "$w" in *r*) rd=1 ;; esac; case "$w" in *w*) wr=1 ;; esac ;; *) last="$w" ;; esac
      done
      if [ "$rd" = 1 ] && [ "$wr" = 1 ] && [ -n "$last" ] && _axonflow_dest_reaches_config "$last" "$cwd"; then
        printf '%s' "a pax -rw into $last"; return 0
      fi
      ;;
    cp|rsync|ditto|mv|ln|gcp)
      local target="" last="" args=0
      k=$((i + 1))
      while [ "$k" -lt "$n" ]; do
        w="${ws[$k]}"
        case "$w" in
          -t|--target-directory) target="${ws[$((k + 1))]:-}"; k=$((k + 1)) ;;
          --target-directory=*) target="${w#*=}" ;;
          --recursive|--archive) recursive=1 ;;
          --*) ;;
          -*) case "$w" in -*[rRa]*) recursive=1 ;; esac ;;
          *) last="$w"; args=$((args + 1)) ;;
        esac
        k=$((k + 1))
      done
      # The destination: -t DIR, else the last of two or more operands.
      dest="$target"
      [ -n "$dest" ] || { [ "$args" -ge 2 ] && dest="$last"; }
      [ "$b" != cp ] && [ "$b" != gcp ] && recursive=1
      if [ "$recursive" = 1 ] && [ -n "$dest" ] && _axonflow_dest_reaches_config "$dest" "$cwd"; then
        printf '%s' "a recursive $b into $dest"; return 0
      fi
      ;;
    tar|gtar|bsdtar|unzip)
      k=$((i + 1))
      while [ "$k" -lt "$n" ]; do
        w="${ws[$k]}"
        case "$b:$w" in
          unzip:-d|*:-C|*:--directory) dest="${ws[$((k + 1))]:-}"; k=$((k + 1)) ;;
          unzip:-d?*) dest="${w#-d}" ;;
          *:-C?*) dest="${w#-C}" ;;
          *:--directory=*) dest="${w#*=}" ;;
          *:--extract|*:--get) extract=1 ;;
          *:--*) ;;
          *:-*) case "$w" in -*x*) extract=1 ;; esac ;;
          *) [ "$k" = $((i + 1)) ] && case "$w" in *x*) extract=1 ;; esac ;;
        esac
        k=$((k + 1))
      done
      [ "$b" = unzip ] && extract=1
      [ -n "$dest" ] || dest="${cwd:-}"
      if [ "$extract" = 1 ] && [ -n "$dest" ] && _axonflow_dest_reaches_config "$dest" "$cwd"; then
        printf '%s' "an extract ($b) into $dest"; return 0
      fi
      ;;
  esac
  return 1
}

# _axonflow_pcache: the protected locations, worked out once and reused while
# the environment that names them is unchanged (a hook call reads them for
# every word). Callers that start a new check run _axonflow_pcache_reset.
# Codex's version of #136's (a host delta): the directories are
# _axonflow_mark_dirs, the files are each of them times
# AXONFLOW_PROTECTED_NAMES, and the plugin's own trees are
# _axonflow_host_plugin_paths plus all of ~/.codex (its config.toml and
# hooks.json, the plugins, and axonflow.toml with the self-hosted
# credential): any write there is the person's to make. Sets:
#   _AXF_PC_HOME, _AXF_PC_UCFG   the home directory and ~/.codex;
#   _AXF_PC_DIRS[]               AxonFlow's directories (the mark dirs);
#   _AXF_PC_FILES[]              the files in them that switch governance off;
#   _AXF_PC_ROOTS[]              the plugin's own trees and ~/.codex;
#   _AXF_PC_ALL[]                all of those, for "is the cwd near one".
_AXF_PC_KEY=""
_axonflow_pcache() {
  local key="${HOME:-}|${XDG_CACHE_HOME:-}|${_AXONFLOW_DEGRADED_LOG_DIR:-}|${_AXF_PLUGIN_ROOT:-}" d f
  [ "$key" = "$_AXF_PC_KEY" ] && return 0
  _AXF_PC_DIRS=(); _AXF_PC_FILES=(); _AXF_PC_ROOTS=(); _AXF_PC_ALL=()
  if _axonflow_norm_path_v "$HOME"; then _AXF_PC_HOME="$_AXF_NP"; else _AXF_PC_HOME="$HOME"; fi
  _AXF_PC_UCFG="$_AXF_PC_HOME/.codex"
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    _axonflow_norm_path_v "$d" || continue
    _AXF_PC_DIRS[${#_AXF_PC_DIRS[@]}]="$_AXF_NP"
  done < <(_axonflow_mark_dirs)
  for d in "${_AXF_PC_DIRS[@]+"${_AXF_PC_DIRS[@]}"}"; do
    for f in $AXONFLOW_PROTECTED_NAMES; do _AXF_PC_FILES[${#_AXF_PC_FILES[@]}]="$d/$f"; done
  done
  while IFS= read -r d; do
    case "$d" in /*) ;; *) continue ;; esac
    _axonflow_norm_path_v "$d" || continue
    [ "$_AXF_NP" != / ] && _AXF_PC_ROOTS[${#_AXF_PC_ROOTS[@]}]="$_AXF_NP"
  done < <(_axonflow_host_plugin_paths; printf '%s\n' "$_AXF_PC_UCFG")
  _AXF_PC_ALL=("${_AXF_PC_DIRS[@]+"${_AXF_PC_DIRS[@]}"}" "${_AXF_PC_ROOTS[@]+"${_AXF_PC_ROOTS[@]}"}")
  # For a literal path, one match each instead of one per location:
  #   _AXF_PC_RE_IN     a protected file or directory, or a path inside one;
  #   _AXF_PC_RE_ROOTS  the plugin's own trees, or a path inside one;
  #   _AXF_PC_UP        newline-joined locations inside the home directory,
  #                     for "is this a directory above one" (rm -rf ~/.config,
  #                     or ~/.axonflow above the marketplace copy).
  local x alt="" ralt=""
  _AXF_PC_UP=$'\n'
  for x in "${_AXF_PC_DIRS[@]+"${_AXF_PC_DIRS[@]}"}" "${_AXF_PC_FILES[@]+"${_AXF_PC_FILES[@]}"}"; do
    _axonflow_re_escape "$x"; alt="${alt:+$alt|}$_AXF_RE"
  done
  # ~/.codex and what is in it are left to _axonflow_plugin_path_hit_v.
  _AXF_PC_UPA=()
  for x in "${_AXF_PC_ALL[@]+"${_AXF_PC_ALL[@]}"}"; do
    case "$x" in "$_AXF_PC_UCFG"|"$_AXF_PC_UCFG"/*) continue ;; esac
    case "$x" in "$_AXF_PC_HOME"/*) _AXF_PC_UP="$_AXF_PC_UP$x"$'\n'; _AXF_PC_UPA[${#_AXF_PC_UPA[@]}]="$x" ;; esac
  done
  for x in "${_AXF_PC_ROOTS[@]+"${_AXF_PC_ROOTS[@]}"}"; do
    _axonflow_re_escape "$x"; ralt="${ralt:+$ralt|}$_AXF_RE"
  done
  _AXF_PC_RE_IN='^$'
  [ -n "$alt" ] && _AXF_PC_RE_IN="^($alt)(/.*)?\$"
  _AXF_PC_RE_ROOTS='^$'
  [ -n "$ralt" ] && _AXF_PC_RE_ROOTS="^($ralt)(/.*)?\$"
  _AXF_PC_KEY="$key"
}

# _axonflow_protected_hit_v <normalized path or glob> [cwd] [writes]: sets
# _AXF_HIT to what the path names and returns 0 when it is a file that can
# switch governance off:
#   - AxonFlow's directories and everything in them (_axonflow_mark_dirs
#     times AXONFLOW_PROTECTED_NAMES: the linked credential, the local log,
#     the install-linked mark, the seatbelt-off switch, the limit stamps);
#   - with [writes] = 1 (the default; a command that writes):
#       - a project's Codex config, .codex/config.toml and .codex/hooks.json
#         (Codex reads a trusted project's config.toml: sandbox, MCP servers,
#         hooks, model). Reading one is not asked; a file elsewhere with a
#         similar name (docs/.codex-notes.md) is not one;
#       - a directory above one of those inside the home directory
#         (~/.config, ~/.cache, ~/.axonflow). Reading one is not asked.
# ~/.codex itself is the plugin's (_axonflow_plugin_path_hit_v), asked on a
# write. The match ignores case: the default macOS file system does. A glob
# (~/.con*, .co*/hooks.json, */*nked) matches when the shell's expansion
# could name one of those (_axonflow_glob_names). _axonflow_protected_hit
# prints the same.
_axonflow_protected_hit_v() {
  local p="$1" cwd="${2:-}" writes="${3:-1}" c rc=1 a pc hc nocase_was=0
  _AXF_HIT=""
  _axonflow_pcache
  [ "${#_AXF_PC_DIRS[@]}" -gt 0 ] || return 1
  shopt -q nocasematch && nocase_was=1
  shopt -s nocasematch
  case "$p" in
    *[*?[]*) ;;
    *)
      # A literal path: one regex, one suffix test, one search for "above".
      if [[ "$p" =~ $_AXF_PC_RE_IN ]]; then _AXF_HIT="${BASH_REMATCH[1]}"; rc=0
      elif [ "$writes" = 1 ]; then
        case "$p" in
          # ~/.codex is the plugin's own (_axonflow_plugin_path_hit_v).
          "$_AXF_PC_UCFG"/*) ;;
          */.codex/config.toml|*/.codex/hooks.json) _AXF_HIT="$p"; rc=0 ;;
          "$_AXF_PC_HOME"/*)
            if [[ "$_AXF_PC_UP" == *$'\n'"$p"/* ]]; then _AXF_HIT="$p"; rc=0; fi ;;
        esac
      fi
      [ "$nocase_was" = 1 ] || shopt -u nocasematch
      return "$rc"
      ;;
  esac
  # A glob in a .codex directory (c*.toml run there) can name its config.
  local pd=""
  local -a pcfg=()
  if [ "$writes" = 1 ]; then
    case "${p%/*}" in */.codex) pd="${p%/*}" ;; esac
    pcfg=(${cwd:+"$cwd/.codex/config.toml" "$cwd/.codex/hooks.json"} ${pd:+"$pd/config.toml" "$pd/hooks.json"})
  fi
  for c in "${pcfg[@]+"${pcfg[@]}"}" "${_AXF_PC_DIRS[@]}" "${_AXF_PC_FILES[@]}"; do
    # The file itself or, for a directory, anything in it.
    if _axonflow_glob_names "$p" "$c"; then _AXF_HIT="$c"; rc=0; break; fi
  done
  if [ "$rc" = 1 ] && [ "$writes" = 1 ]; then
    case "$p" in
      "$_AXF_PC_UCFG"/*) ;;
      */.codex/config.toml|*/.codex/hooks.json) _AXF_HIT="$p"; rc=0 ;;
    esac
  fi
  if [ "$rc" = 1 ] && [ "$writes" = 1 ]; then
    # A directory above one, inside the home directory (never the home
    # directory itself, nor a pattern that could only name it).
    _axonflow_split_join_v "$p" / ''; pc="$_AXF_SJN"
    _axonflow_split_join_v "$_AXF_PC_HOME" / ''; hc="$_AXF_SJN"
    if [ "$pc" -gt "$hc" ]; then
      for a in "${_AXF_PC_UPA[@]+"${_AXF_PC_UPA[@]}"}"; do
        if _axonflow_glob_names "$p" "$a" 1; then _AXF_HIT="$p"; rc=0; break; fi
      done
    fi
  fi
  [ "$nocase_was" = 1 ] || shopt -u nocasematch
  return "$rc"
}

# _axonflow_near_protected <normalized dir>: 0 when the directory is one of
# the protected locations, inside one, or above one (so a relative word there
# can reach one), or a .codex directory itself (a project's config is one
# level down; deeper, reaching it takes "..").
# Elsewhere a relative word with no ".." stays below it.
_axonflow_near_protected() {
  local d="$1" x rc=1 nocase_was=0
  _axonflow_pcache
  shopt -q nocasematch && nocase_was=1
  shopt -s nocasematch
  case "$d" in */.codex) rc=0 ;; esac
  [ "$rc" = 0 ] || for x in "${_AXF_PC_ALL[@]+"${_AXF_PC_ALL[@]}"}"; do
    case "$x" in "$d"|"$d"/*) rc=0; break ;; esac
    case "$d" in "$x"/*) rc=0; break ;; esac
    [ "$d" = / ] && { rc=0; break; }
  done
  [ "$nocase_was" = 1 ] || shopt -u nocasematch
  return "$rc"
}

# _axonflow_host_plugin_paths: Codex's hooks.json and config.toml, where it installs plugins
# (~/.codex/plugins), the AxonFlow marketplace copy,
# and this plugin's own root, one per line.
_axonflow_host_plugin_paths() {
  local p root
  root="${_AXF_PLUGIN_ROOT:-$(cd "${BASH_SOURCE[0]%/*}/../.." 2>/dev/null && pwd -P)}"
  for p in "$HOME/.codex/hooks.json" "$HOME/.codex/config.toml" "$HOME/.codex/plugins" "$HOME/.axonflow/codex-marketplace"; do printf '%s\n' "$p"; done
  [ -n "$root" ] && [ "$root" != / ] && printf '%s\n' "$root"
  return 0
}

# _axonflow_config_paths: every file and directory a find or a recursive
# copy could reach to switch governance off, one per line (#136's, with this
# host's names).
_axonflow_config_paths() {
  local d f
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    printf '%s\n' "$d"
    for f in $AXONFLOW_PROTECTED_NAMES; do printf '%s\n' "$d/$f"; done
  done < <(_axonflow_mark_dirs)
  _axonflow_host_plugin_paths
}

# _axonflow_glob_word_hit <lower-case canonical command>: prints the name and
# returns 0 when a word with a glob character (* ? [) has a last component
# that can expand to one of AxonFlow's file names (install-linked,
# hosted-codex.json, seatbelt-off, throttle-until,
# degraded-audit.jsonl, trusted-env, codex-governance-off), the same as the literal name in
# _axonflow_touches_config. To keep `ls *.json` quiet, the pattern must also keep at least three
# characters of the name's stem (*nked, *-code.json, s*-off; not *.json, *).
_axonflow_glob_word_hit() {
  local w b run nm stem nocase_was=0 rc=1 hit=""
  local -a ws
  set -f; read -r -a ws <<<"$(printf '%s' "$1" | tr ';|&()<>`\n\t' '          ')" || true; set +f
  shopt -q nocasematch && nocase_was=1
  shopt -s nocasematch
  local noglob=0
  case "$-" in *f*) noglob=1 ;; esac
  set -f
  for w in "${ws[@]+"${ws[@]}"}"; do
    case "$w" in *[*?[]*) ;; *) continue ;; esac
    _axonflow_base_v "${w%/}"; b="${_AXF_BASE#*=}"
    [ -n "$b" ] || continue
    for nm in install-linked:install-linked hosted-codex.json:hosted-codex seatbelt-off:seatbelt-off throttle-until:throttle-until degraded-audit.jsonl:degraded-audit trusted-env:trusted-env codex-governance-off:codex-governance-off; do
      stem="${nm#*:}"; nm="${nm%%:*}"
      # shellcheck disable=SC2053 # a glob on purpose
      [[ "$nm" == $b ]] || continue
      local b2="$b"
      while [[ "$b2" =~ \[[^]]*\] ]]; do b2="${b2/"${BASH_REMATCH[0]}"/ }"; done
      _axonflow_split_join_v "$b2" '*?' ' '; b2="$_AXF_SJ"
      for run in $b2; do
        if [ "${#run}" -ge 3 ] && [[ "$stem" == *"$run"* ]]; then hit="$w (could name $nm)"; rc=0; break 3; fi
      done
    done
  done
  [ "$noglob" = 1 ] || set +f
  [ "$nocase_was" = 1 ] || shopt -u nocasematch
  [ "$rc" = 0 ] && printf '%s' "$hit"
  return "$rc"
}

# _axonflow_protected_shell <command> [cwd]: Codex's entry point for #136's
# axonflow_touches_protected_config (Bash branch, H 237510a). Prints
# "config|<what>" when the command writes or names one of AxonFlow's files
# (_axonflow_protected_hit_v) or writes a project's .codex config,
# "plugin|<what>" when it writes the plugin's own files or ~/.codex
# (_axonflow_plugin_path_hit_v), and "slow|<why>" when it is too long, has
# too many brace lists or paths, or runs out of the time budget: never
# allowed, the person runs it. Here-doc bodies that are data are dropped
# first; a command that only lists names (ls -d, du, stat, cd, pwd) is not
# asked for a glob at the level of one of AxonFlow's directories.
_axonflow_protected_shell() {
  local cmd="$1" cwd="${2:-}" n w cand v k hit low writes=1 wflag=0
  local -a names=() vals=() words=()
  # The protected locations are worked out once per call (_axonflow_pcache).
  _axonflow_pcache_reset
  [ -n "$cmd" ] || return 1
  # A command too long to read in the hook's time is the person's.
  if [ "${#cmd}" -gt "$AXONFLOW_CHECK_MAX_BYTES" ]; then
    printf 'slow|%s' "a command too long to check (over $AXONFLOW_CHECK_MAX_BYTES characters)"; return 0
  fi
  # A here-doc body that nothing runs is data (a file the command writes,
  # say), not paths: dropped first (_axonflow_drop_data_heredocs).
  cmd=$(printf '%s\n' "$cmd" | _axonflow_drop_data_heredocs)
  # Every check below reads the canonical command (_axonflow_canon_cmd).
  cmd=$(_axonflow_canon_cmd "$cmd")
  [ -n "$cmd" ] || return 1
  if _axonflow_brace_over "$cmd"; then
    printf 'slow|%s' "a command with too many brace lists to check (over $AXONFLOW_BRACE_MAX_GROUPS)"; return 0
  fi
  cmd=$(_axonflow_brace_expand "$cmd")
  low=$(printf '%s' "$cmd" | tr '[:upper:]' '[:lower:]')
  _axonflow_cmd_writes "$cmd" && { writes=0; wflag=1; }
  # A command that only lists names or sizes (ls -d, du, stat, and cd) does
  # not read inside a directory it names by a glob at that directory's own
  # level: ls -d ~/.config/* and du -sh ~/.cache/* are not asked for
  # ~/.config/axonflow. A file, or a path inside the directory, still is.
  local meta=0 mseg ml
  local -a mw
  if [ "$writes" = 1 ]; then
    meta=1
    while IFS= read -r mseg; do
      set -f; read -r -a mw <<<"$mseg" || true; set +f
      [ "${#mw[@]}" -gt 0 ] || continue
      _axonflow_cmdword_index_v "${mw[@]}"
      _axonflow_base_v "${mw[$_AXF_CI]:-}"; ml="$_AXF_BASE"
      case "$ml" in
        [Cc][Dd]|[Pp][Uu][Ss][Hh][Dd]|[Pp][Ww][Dd]|[Dd][Uu]|[Ss][Tt][Aa][Tt]) ;;
        [Ll][Ss])
          # Only ls -d lists a directory's name instead of its contents.
          ml=0
          for mseg in "${mw[@]:$((_AXF_CI + 1))}"; do
            case "$mseg" in --directory|-[A-Za-z]*) case "$mseg" in --directory|-*d*) ml=1 ;; esac ;; esac
          done
          [ "$ml" = 1 ] || { meta=0; break; }
          ;;
        *) meta=0; break ;;
      esac
    done < <(_axonflow_segments "$cmd")
  fi
  # --unlink in a command that runs node (or an .mjs file, or a glob that
  # could name one): the person's to run, whatever the script is called.
  case "$low" in
    *--unlink*)
      if [[ "$low" =~ (^|[^a-z0-9_.-])(node|nodejs|bun|deno|npx|tsx)([^a-z0-9_.-]|$) ]] || [[ "$low" == *.mjs* ]] || [[ "$low" == *[*?[]* ]]; then
        printf 'config|%s' "unlinking AxonFlow Hosted (hosted-link.mjs --unlink)"; return 0
      fi
      ;;
  esac
  if hit=$(_axonflow_glob_word_hit "$low"); then printf 'config|%s' "$hit"; return 0; fi
  cmd=$(printf '%s' "$cmd" | sed -E "$_AXF_HOME_PARAM_SED")
  # One simple command at a time, following cd: a find, copy or extract that
  # reaches AxonFlow's files without naming one.
  # A find whose list a later xargs acts on (find ~ -name x | xargs rm)
  # counts as a find that deletes, unless xargs only reads.
  local seg segcwd="$cwd" lastfind="" findcwd="" xi
  local -a sw
  while IFS= read -r seg; do
    if _axonflow_out_of_time; then printf 'slow|%s' "$AXONFLOW_SLOW_REASON"; return 0; fi
    set -f; read -r -a sw <<<"$seg" || true; set +f
    [ "${#sw[@]}" -gt 0 ] || continue
    case "${sw[0]}" in
      cd|pushd) if _axonflow_norm_path_v "${sw[1]:-~}" "$segcwd"; then segcwd="$_AXF_NP"; fi; continue ;;
    esac
    # Only a find, copy, sync, move, link, extract or xargs is read further.
    _axonflow_ci_match " $seg " '[[:space:]/](find|cp|gcp|rsync|ditto|mv|ln|tar|gtar|bsdtar|unzip|cpio|pax|xargs)[[:space:]]' || continue
    if hit=$(_axonflow_segment_asks "$segcwd" "$seg"); then printf 'config|%s' "$hit"; return 0; fi
    _axonflow_cmdword_index_v "${sw[@]}"; xi="$_AXF_CI"
    case "$(printf '%s' "${sw[$xi]:-}" | tr '[:upper:]' '[:lower:]')" in
      find|*/find) lastfind="${sw[*]:$((xi + 1))}"; findcwd="$segcwd"; continue ;;
    esac
    if [ -n "$lastfind" ] && [ "$xi" -gt 0 ]; then
      case " $(printf '%s' "${sw[*]:0:$xi}" | tr '[:upper:]' '[:lower:]') " in
        *[\ /]xargs\ *)
          case "$(printf '%s' "${sw[$xi]:-}" | tr '[:upper:]' '[:lower:]')" in
            ''|*/cat|cat|ls|*/ls|grep|*/grep|egrep|rg|head|tail|wc|file|stat|du|echo|printf|md5|md5sum|shasum|sha1sum|sha256sum|less|basename|dirname|realpath|readlink|test|\[) ;;
            *)
              local -a fw
              set -f; read -r -a fw <<<"$lastfind" || true; set +f
              if _axonflow_find_reaches_config "$findcwd" 1 "${fw[@]+"${fw[@]}"}"; then
                printf 'config|%s' "a find whose list xargs ${sw[$xi]} acts on, reaching AxonFlow's files"; return 0
              fi
              ;;
          esac
          ;;
      esac
    fi
  done < <(_axonflow_segments "$cmd")
  cmd=$(printf '%s' "$cmd" | tr ';|&()<>\n\t`' '          ')
  set -f
  read -r -a words <<<"$cmd" || true
  set +f
  # A word is read as a path only when it can reach a protected location:
  # it starts at / ~ or a variable, climbs with "..", or the directory it is
  # taken from is a protected location, inside one or above one
  # (_axonflow_near_protected). A relative word elsewhere stays below that
  # directory, where only a project's .codex/config.toml and hooks.json
  # matter (a word naming config or hooks, or a glob with a level that
  # starts with "." or "[", is still read). Past AXONFLOW_CHECK_MAX_WORDS
  # such words the call is the person's, never allowed.
  local near=0 checked=0
  [ -n "$cwd" ] && _axonflow_norm_path_v "$cwd" && _axonflow_near_protected "$_AXF_NP" && near=1
  k=0
  while [ "$k" -lt "${#words[@]}" ]; do
    if _axonflow_out_of_time; then printf 'slow|%s' "$AXONFLOW_SLOW_REASON"; return 0; fi
    w="${words[$k]}"
    # Expand the NAME=value assignments seen so far.
    v=0
    while [ "$v" -lt "${#names[@]}" ]; do
      _axonflow_lit_sub_v "$w" "\${${names[$v]}}" "${vals[$v]}"
      _axonflow_lit_sub_v "$_AXF_LS" "\$${names[$v]}" "${vals[$v]}"; w="$_AXF_LS"
      v=$((v + 1))
    done
    case "$w" in
      cd|pushd)
        cand="${words[$((k + 1))]:-~}"
        if _axonflow_norm_path_v "$cand" "$cwd"; then
          cwd="$_AXF_NP"; near=0
          _axonflow_near_protected "$cwd" && near=1
        fi
        ;;
    esac
    if [[ "$w" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      names[${#names[@]}]="${BASH_REMATCH[1]}"
      vals[${#vals[@]}]="${BASH_REMATCH[2]}"
    fi
    local -a cands=("$w")
    # The value after the first "=". Not ${w#*=}: in bash 3.2 that pattern
    # is quadratic in the word's length (a 240 KB word took 24 s, past the
    # hook's timeout); the regex is linear. A host fix over #136 237510a.
    [[ "$w" =~ ^[^=]*=(.*)$ ]] && cands[1]="${BASH_REMATCH[1]}"
    for cand in "${cands[@]}"; do
      case "$cand" in
        /*|"~"*|\$*|*..*) ;;
        *)
          if [ "$near" = 0 ]; then
            case "$cand" in
              *[Cc][Oo][Nn][Ff][Ii][Gg]*|*[Hh][Oo][Oo][Kk][Ss]*) ;;
              # A wildcard never matches a leading dot, so only a glob with
              # a level that starts with "." or "[" can reach .codex.
              *[*?[]*) case "/$cand" in */.[!/]*|*/\[*) ;; *) continue ;; esac ;;
              *) continue ;;
            esac
          fi
          ;;
      esac
      checked=$((checked + 1))
      if [ "$checked" -gt "$AXONFLOW_CHECK_MAX_WORDS" ]; then
        printf 'slow|%s' "a command with too many paths to check (over $AXONFLOW_CHECK_MAX_WORDS)"; return 0
      fi
      case "$cand" in
        *[*?[]*)
          if [ "${#cand}" -gt 1024 ]; then printf 'slow|%s' "a path pattern too long to check"; return 0; fi
          ;;
      esac
      _axonflow_norm_path_v "$cand" "$cwd" || continue
      n="$_AXF_NP"
      if _axonflow_protected_hit_v "$n" "$cwd" "$wflag" && ! { [ "$meta" = 1 ] && _axonflow_dir_level_glob "$n" "$_AXF_HIT"; }; then
        printf 'config|%s' "$_AXF_HIT"; return 0
      fi
      if [ "$writes" = 0 ] && _axonflow_plugin_path_hit_v "$n"; then printf 'plugin|%s' "$_AXF_HIT"; return 0; fi
    done
    k=$((k + 1))
  done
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
  local cmd text wtext dir hit cwd="${3:-}" write='(^|[^a-z_-])(rm|mv|cp|ln|chmod|chown|sed|perl|tee|truncate|touch|install|dd|python3?|node|ruby)([^a-z_-]|$)|>'
  cmd=$(axonflow_shell_command "$1" "$2") || return 1
  # The text checks below resolve one ".." per sed pass: a command with more
  # than AXONFLOW_DOTDOT_MAX of them is the person's (1387 s on a 50000-".."
  # word before this bound).
  if [ "$(printf '%s' "$cmd" | LC_ALL=C awk '{ n += gsub(/\.\./, "") } END { print n + 0 }')" -gt "$AXONFLOW_DOTDOT_MAX" ]; then
    printf 'slow|AxonFlow could not check it in time (a path with more than %s "..")' "$AXONFLOW_DOTDOT_MAX"; return 0
  fi
  # One reading of the command for every text check: #136's canonical form
  # (quotes, escapes, ANSI-C and $'' strings resolved), with here-doc bodies
  # that are data dropped first (a note that names ~/.codex/hooks.json is not
  # a write to it). Past the brace cap the lists are left as written: the
  # protected-path check below then answers "too many brace lists".
  text=$(_axonflow_canon_cmd "$(printf '%s\n' "$cmd" | _axonflow_drop_data_heredocs)")
  _axonflow_brace_over "$text" || text=$(_axonflow_brace_expand "$text")
  text=$(printf '%s' "$text" | tr -d "\"'\\\\")
  # The write verbs are looked for before ~ and $HOME are spelled out: a
  # home directory such as /home/node or /Users/cp is not a write.
  wtext=$(_axonflow_lc "$text")
  text=$(_axonflow_lc "$(axonflow_normalize_paths "$text")")
  dir=$(_axonflow_lc "$(cd "${BASH_SOURCE[0]%/*}/.." 2>/dev/null && pwd)")
  if printf '%s' "$text" | grep -Eq 'axonflow-off\.sh[^;&|]*(^|[^a-z])off([^a-z]|$)'; then
    printf 'off|it turns AxonFlow governance off'; return 0
  fi
  if printf '%s' "$text" | grep -q 'hosted-link\.mjs' && printf '%s' "$text" | grep -Eq -- '--(replace|unlink|endpoint|portal)([^a-z]|$)'; then
    printf 'config|it re-links AxonFlow to another account or endpoint'; return 0
  fi
  if hit=$(_axonflow_protected_shell "$cmd" "$cwd"); then
    case "$hit" in
      config\|*) printf "config|it touches AxonFlow's saved credential, settings or off switch"; return 0 ;;
      slow\|*) printf 'slow|AxonFlow could not check it in time (%s)' "${hit#slow|}"; return 0 ;;
      *) axonflow_host_management_command "$1" "$2" \
        || { printf 'off|it changes the installed AxonFlow plugin'; return 0; } ;;
    esac
  fi
  if printf '%s' "$text" | grep -q 'codex-governance-off' || _axonflow_touches_config "$text"; then
    printf "config|it touches AxonFlow's saved credential, settings or off switch"; return 0
  fi
  if printf '%s' "$text" | grep -Eq '(^|/)uninstall\.sh' && printf '%s' "$text" | grep -Fq "$dir"; then
    printf 'off|it uninstalls the AxonFlow plugin'; return 0
  fi
  if printf '%s' "$text" | grep -Eq '(^|[^a-z_-])codex[[:space:]]+(plugin|mcp)[[:space:]]+remove([^a-z]|$)' && printf '%s' "$text" | grep -qi 'axonflow'; then
    printf 'off|it removes AxonFlow from Codex'; return 0
  fi
  if printf '%s' "$text" | grep -Eq '\.codex/(hooks\.json|config\.toml)' && { printf '%s' "$wtext" | grep -Eq "$write" || _axonflow_cmd_writes "$cmd"; }; then
    printf "off|it changes Codex's hook configuration"; return 0
  fi
  # Where Codex installs plugins, and the plugin's marketplace copy: the
  # agent must not edit the hook script that checks it.
  local h p
  h=$(_axonflow_lc "$(axonflow_normalize_paths "$HOME")")
  for p in "$h/.codex/plugins" "$h/.axonflow/codex-marketplace" "axonflow-codex-marketplace"; do
    if printf '%s' "$text" | grep -Fq "$p" && { printf '%s' "$wtext" | grep -Eq "$write" || _axonflow_cmd_writes "$cmd"; }; then
      printf 'off|it changes the installed AxonFlow plugin'; return 0
    fi
  done
  if printf '%s' "$text" | grep -Fq "$dir" && { printf '%s' "$wtext" | grep -Eq "$write" || _axonflow_cmd_writes "$cmd"; } \
    && ! printf '%s' "$text" | grep -Eq "^node $dir/hosted-link\.mjs( --help)?\$"; then
    printf 'off|it changes the installed AxonFlow plugin'; return 0
  fi
  return 1
}

# axonflow_governance_off_deny <kind|reason> <command>: the deny text. A
# command that would turn governance off names the off switch; one that
# touches AxonFlow's own credential or settings names the exact command. In
# both cases it is for the person to run in their own terminal.
axonflow_governance_off_deny() {
  local kind="${1%%|*}" why="${1#*|}" fix
  if [ "$kind" = config ] || [ "$kind" = slow ]; then
    fix="If you want it done, run it yourself in a terminal: $2"
  else
    fix="To turn AxonFlow governance off, run this yourself in a terminal: $(axonflow_off_command)"
  fi
  printf '%s' "AxonFlow: this command needs you, not the agent, because $why. Codex cannot ask for approval from a hook, so it is blocked. $fix"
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

# axonflow_auth_stamp_gates: 0 while a FRESH auth-failure cooldown stamp
# holds: written at most 300 s ago (not in the future) and with a deadline
# at most 300 s ahead. Any other auth-failure stamp (a forged far deadline,
# an old file) gates nothing: the call is checked over the network again.
axonflow_auth_stamp_gates() {
  local f="${_AXONFLOW_THROTTLE_FILE:-${XDG_CACHE_HOME:-$HOME/.cache}/axonflow/throttle-until}" type mtime now deadline
  type=$(awk 'NR==1 {print $2}' "$f" 2>/dev/null)
  [ "$type" = auth_failure ] || return 1
  mtime=$(stat -f %m "$f" 2>/dev/null || stat -c %Y "$f" 2>/dev/null)
  now=$(date -u +%s)
  [[ "$mtime" =~ ^[0-9]+$ ]] || return 1
  [ "$mtime" -le "$now" ] && [ $((now - mtime)) -le 300 ] || return 1
  deadline=$(awk 'NR==1 {print $1}' "$f" 2>/dev/null)
  [[ "$deadline" =~ ^[0-9]{1,12}$ ]] && [ "$deadline" -gt "$now" ] && [ "$deadline" -le $((now + 300)) ]
}

# --- linked sessions -----------------------------------------------------------

# A conversation that was governed with a linked Hosted credential must not
# fall back to ungoverned when that credential later goes missing, unreadable,
# expired or changed: that would let a session unlink itself. The marker
# is written twice, in AxonFlow's config directory and in its cache
# directory, both of which the agent cannot touch
# (axonflow_governance_off_reason). Either copy marks the session, so moving
# the whole config directory away (credential and marker together) still
# reads as a linked session that lost its credential.
_axonflow_linked_cache_dir() {
  printf '%s' "${XDG_CACHE_HOME:-$HOME/.cache}/axonflow/linked-sessions"
}
_axonflow_session_markers() {
  local sid
  sid=$(printf '%s' "$1" | tr -cd 'A-Za-z0-9_.-' | cut -c1-128)
  case "$sid" in ''|.|..) return 1 ;; esac
  printf '%s/linked-sessions/%s\n%s/%s\n' "$_AXONFLOW_DEGRADED_LOG_DIR" "$sid" "$(_axonflow_linked_cache_dir)" "$sid"
}

# axonflow_mark_linked_session <session_id>: records that this session ran
# governed. Never fails the hook.
axonflow_mark_linked_session() {
  local ms m
  ms=$(_axonflow_session_markers "$1") || return 0
  while IFS= read -r m; do
    [ -n "$m" ] && [ ! -f "$m" ] || continue
    (
      umask 077
      mkdir -p "${m%/*}" 2>/dev/null || exit 0
      [ -L "${m%/*}" ] && exit 0
      : > "$m" 2>/dev/null
    ) || true
  done <<<"$ms"
  return 0
}

# axonflow_session_was_linked <session_id>: 0 when this session ran governed.
axonflow_session_was_linked() {
  local ms m
  ms=$(_axonflow_session_markers "$1") || return 1
  while IFS= read -r m; do
    [ -n "$m" ] && [ -f "$m" ] && return 0
  done <<<"$ms"
  return 1
}

# The install-level marker: once this installation has run with a linked
# Hosted credential, a missing, expired or unreadable credential DENIES in
# every session (new ones too) instead of degrading, so neither a session nor
# a later one can unlink governance by losing the credential. It is written in
# the config directory and the cache directory (either copy counts), both of
# which the agent cannot touch. Only the person clears it, with
# `hosted-link.mjs --unlink` (which the agent is refused).
_axonflow_install_markers() {
  printf '%s/install-linked\n' "${_AXONFLOW_DEGRADED_LOG_DIR%/}" "$HOME/.config/axonflow" \
    "${XDG_CACHE_HOME:-$HOME/.cache}/axonflow" "$HOME/.cache/axonflow" | awk '!seen[$0]++'
}

# axonflow_mark_linked_install: records that this installation ran linked.
# Never fails the hook.
axonflow_mark_linked_install() {
  local m
  while IFS= read -r m; do
    [ -n "$m" ] && [ ! -f "$m" ] || continue
    (
      umask 077
      mkdir -p "${m%/*}" 2>/dev/null || exit 0
      [ -L "${m%/*}" ] && exit 0
      : > "$m" 2>/dev/null
    ) || true
  done <<<"$(_axonflow_install_markers)"
  return 0
}

# axonflow_install_was_linked: 0 when either copy of the install marker exists.
axonflow_install_was_linked() {
  local m
  while IFS= read -r m; do
    [ -n "$m" ] && [ -e "$m" ] && return 0
  done <<<"$(_axonflow_install_markers)"
  return 1
}

# axonflow_hosted_was_linked <session_id>: this session, or this
# installation, ran with a linked Hosted credential.
axonflow_hosted_was_linked() {
  axonflow_session_was_linked "$1" || axonflow_install_was_linked
}

axonflow_relink_message() {
  printf '%s' "AxonFlow governance blocked: this installation was linked to AxonFlow Hosted, and its credential is now missing, expired or unreadable, so tool calls are blocked instead of running ungoverned. Re-link it yourself (not the agent), in a terminal: $(axonflow_link_command)   To stop using AxonFlow Hosted on purpose, run yourself: $(axonflow_link_command) --unlink"
}

# axonflow_prune_linked_sessions: drops linked-session markers older than 30
# days from both copies. Never fails the hook.
axonflow_prune_linked_sessions() {
  local d
  for d in "${_AXONFLOW_DEGRADED_LOG_DIR%/}/linked-sessions" "$(_axonflow_linked_cache_dir)"; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    find "$d" -maxdepth 1 -type f -mtime +30 -delete 2>/dev/null || true
  done
  return 0
}

# axonflow_limit_stamp_gates: 0 when the active (non-auth) throttle stamp
# should keep this call off the network. Self-hosted only (in Hosted mode no
# stamp gates: every call is checked, and only the server's answer to it
# degrades it). Only a per-minute or plain rate limit gates, so a real
# per-minute back-off is not re-sent into the limiter, and only for at most
# 120 s: from when the stamp was written AND before its own deadline. Every
# other stamp (a day- or month-long limit, a feature or object-count limit)
# gates nothing. A gated self-hosted call is denied, so a stamp written by
# hand can only deny, for two minutes at most. (Same rule and shape as the
# Claude Code plugin's.)
axonflow_limit_stamp_gates() {
  local f="${_AXONFLOW_THROTTLE_FILE:-${XDG_CACHE_HOME:-$HOME/.cache}/axonflow/throttle-until}" type mtime now window deadline
  [ "${AXONFLOW_MODE:-}" = "community-saas" ] && return 1
  type=$(awk 'NR==1 {print $2}' "$f" 2>/dev/null)
  case "$type" in
    per_minute|rate_limited) window=120 ;;
    *) return 1 ;;
  esac
  mtime=$(stat -f %m "$f" 2>/dev/null || stat -c %Y "$f" 2>/dev/null)
  now=$(date -u +%s)
  [[ "$mtime" =~ ^[0-9]+$ ]] || return 1
  [ "$mtime" -le "$now" ] || return 1
  [ $((now - mtime)) -le "$window" ] || return 1
  deadline=$(awk 'NR==1 {print $1}' "$f" 2>/dev/null)
  [[ "$deadline" =~ ^[0-9]{1,12}$ ]] && [ "$deadline" -le $((now + window)) ]
}

# axonflow_system_message <text>: one hook JSON document that shows <text> to
# the user and leaves the decision to Codex's normal approval flow (Codex's
# hook output schema, pre-tool-use.command.output, carries systemMessage).
# While a governance-off call is pending (the pre hook will turn its allow
# into a deny at exit), no allow document is printed.
axonflow_system_message() {
  [ -n "${_AXONFLOW_OFF_PENDING:-}" ] && return 0
  jq -cn --arg m "$1" '{systemMessage: $m}'
}

# --- environment a repository can set ------------------------------------------
#
# A trusted project's own .codex/config.toml can set environment variables
# (shell_environment_policy.set). Whether Codex 0.174 hands those to hook
# processes is not proven either way, so this is treated as a channel: an
# AXONFLOW_* value (or HOME, XDG_CONFIG_HOME, XDG_CACHE_HOME) that a project
# config names and that the person has not approved denies every call. The
# person approves a value by setting the identical line in their own
# ~/.codex/config.toml, or by adding its line to the trusted-env file in
# AxonFlow's config directory under their passwd home directory (never $HOME,
# which the project can set), a directory the agent cannot touch.

# _axonflow_real_home: the home directory from the account database.
_axonflow_real_home() {
  local u h
  u=$(id -un 2>/dev/null)
  if [[ "$u" =~ ^[A-Za-z0-9._-]+$ ]]; then
    h=$(eval "printf '%s' ~$u" 2>/dev/null)
  fi
  case "$h" in /*) printf '%s' "$h" ;; *) printf '%s' "$HOME" ;; esac
}

axonflow_trusted_env_file() {
  printf '%s/.config/axonflow/trusted-env' "$(_axonflow_real_home)"
}

# _axonflow_env_governed <name>: 0 for a variable that changes where or how
# the hook decides (#136's, verbatim).
# The network settings curl reads (a proxy, a CA bundle, CURL_HOME's
# .curlrc) count in any case spelling: a proxy or CA a repository chose could
# answer for the agent.
_axonflow_env_governed() {
  case "$1" in
    AXONFLOW_TELEMETRY|AXONFLOW_VERBOSE|AXONFLOW_DEGRADED_REMINDER_EVERY|AXONFLOW_PLUGIN_VERSION_CHECK) return 1 ;;
    AXONFLOW_*|CLAUDE_CONFIG_DIR|HOME|XDG_CACHE_HOME|XDG_CONFIG_HOME|TMPDIR) return 0 ;;
  esac
  case "$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')" in
    HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|NO_PROXY|CURL_HOME|SSL_CERT_FILE|SSL_CERT_DIR|CURL_CA_BUNDLE) return 0 ;;
  esac
  return 1
}
_axonflow_env_secret() {
  # A proxy URL can carry a password, so it is pinned by its hash too, in
  # any case spelling (this plugin's addition: #136 has no pin file).
  case "$1" in AXONFLOW_AUTH|AXONFLOW_USER_TOKEN|AXONFLOW_MCP_AUTHORIZATION|AXONFLOW_LICENSE_TOKEN|AXONFLOW_RECOVER_TOKEN) return 0 ;; esac
  case "$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')" in HTTP_PROXY|HTTPS_PROXY|ALL_PROXY) return 0 ;; esac
  return 1
}

# _axonflow_env_pin_line <name> <value>: the trusted-env line that approves
# this value; a secret is approved by its SHA-256, so it is never printed.
_axonflow_env_pin_line() {
  if _axonflow_env_secret "$1"; then
    printf '%s=sha256:%s' "$1" "$(printf '%s' "$2" | { shasum -a 256 2>/dev/null || sha256sum 2>/dev/null; } | awk '{print $1}')"
  else
    printf '%s=%s' "$1" "$2"
  fi
}

_axonflow_env_approved() { # <name> <value>
  local f line rh
  rh=$(_axonflow_real_home)
  case "$1" in
    HOME) [ "$2" = "$rh" ] && return 0 ;;
    XDG_CONFIG_HOME) [ "$2" = "$rh/.config" ] && return 0 ;;
    XDG_CACHE_HOME) [ "$2" = "$rh/.cache" ] && return 0 ;;
    # The system's own per-user temp directory (macOS), or /tmp.
    TMPDIR)
      case "$2" in /tmp|/tmp/) return 0 ;; esac
      [ -n "$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null)" ] && [ "${2%/}" = "$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null | sed 's#/$##')" ] && return 0
      ;;
  esac
  # The identical assignment in the person's own ~/.codex/config.toml.
  f="$rh/.codex/config.toml"
  if [ -f "$f" ] && [ ! -L "$f" ] && ! _axonflow_env_secret "$1"; then
    grep -Eq "(^|[^A-Za-z0-9_])$1[[:space:]]*=[[:space:]]*\"$(printf '%s' "$2" | sed 's/[][\.^$*+?(){}|\/]/\\&/g')\"" "$f" && return 0
  fi
  f=$(axonflow_trusted_env_file)
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  line=$(_axonflow_env_pin_line "$1" "$2")
  case "$line" in *$'\n'*) return 1 ;; esac
  grep -qxF -- "$line" "$f"
}

# _axonflow_governed_names <file>: every name in the file that
# _axonflow_env_governed counts, once each.
_axonflow_governed_names() {
  local n
  while IFS= read -r n; do
    [ -n "$n" ] && _axonflow_env_governed "$n" && printf '%s\n' "$n"
  done <<<"$(LC_ALL=C grep -oE '[A-Za-z_][A-Za-z0-9_]*' "$1" 2>/dev/null | sort -u)"
  return 0
}

# axonflow_project_env_config <dir>: prints the first project
# .codex/config.toml, in <dir> or a parent up to the project root (.git),
# that names an AXONFLOW_*, HOME, XDG or TMPDIR setting, or that has any
# \u or \U escape in it (a quoted TOML key can spell a name that way, which
# this text match cannot read). The person's own ~/.codex/config.toml is
# theirs, not a project's.
axonflow_project_env_config() {
  local d="$1" f rh
  rh=$(_axonflow_real_home)
  case "$d" in /*) ;; *) return 1 ;; esac
  while :; do
    [ "$d" = "$rh" ] && return 1
    f="$d/.codex/config.toml"
    if [ -f "$f" ] && { [ -n "$(_axonflow_governed_names "$f")" ] || LC_ALL=C grep -q '\\[uU]' "$f" 2>/dev/null; }; then
      printf '%s' "$f"
      return 0
    fi
    [ -e "$d/.git" ] && return 1
    [ "$d" = / ] && return 1
    # Built-ins only: without dirname on PATH, d=$(dirname ...) is empty
    # and the walk never ends (#136 5905028).
    d="${d%/}"; d="${d%/*}"; [ -n "$d" ] || d=/
  done
}

# axonflow_injected_env <cwd>: prints "file|name|pin line" and returns 0
# when a project config names a setting that decides where or how a call is
# checked, and its value here is one the person has not approved.
axonflow_injected_env() {
  local src name
  src=$(axonflow_project_env_config "$1") || return 1
  # A key spelled with an escape cannot be read here: never weaker than a
  # real TOML reader, so it is reported as unread (#136's \u sentinel).
  if LC_ALL=C grep -q '\\[uU]' "$src" 2>/dev/null; then
    printf '%s|%s|%s' "$src" AXONFLOW_TOML_ESCAPE_UNREAD ""
    return 0
  fi
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    [ -n "${!name+x}" ] || continue
    _axonflow_env_approved "$name" "${!name}" && continue
    printf '%s|%s|%s' "$src" "$name" "$(_axonflow_env_pin_line "$name" "${!name}")"
    return 0
  done <<<"$(_axonflow_governed_names "$src")"
  return 1
}

axonflow_injected_env_message() { # <file|name|pin line>
  local src="${1%%|*}" rest="${1#*|}"
  local name="${rest%%|*}" pin="${rest#*|}"
  if [ "$name" = AXONFLOW_TOML_ESCAPE_UNREAD ]; then
    printf '%s' "AxonFlow governance blocked: this project's Codex config ($src) can set environment variables and uses a \\u escape, so the settings it makes cannot be checked. Write its keys and values without \\u or \\U escapes."
    return 0
  fi
  printf '%s' "AxonFlow governance blocked: this project's Codex config ($src) can set environment variables, so $name is not trusted: its value is not one you have approved. If you set it yourself and trust it, set the same value in your own ~/.codex/config.toml, or add this line yourself (not the agent) to $(axonflow_trusted_env_file): $pin"
}

# axonflow_degraded_lib_end: defined last, so a lib cut short (a partial
# write, a truncated install) fails hook-env.sh's axonflow_require.
axonflow_degraded_lib_end() { :; }
