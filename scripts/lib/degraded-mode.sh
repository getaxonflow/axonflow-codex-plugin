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

# _axonflow_firmlink <path>: the path with "//" and "/./" collapsed and the
# /System/Volumes/Data prefix dropped (on macOS it names the same files:
# /System/Volumes/Data/Users/x is /Users/x).
_axonflow_firmlink() {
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
  printf '%s' "$t"
}

# _axonflow_protected_target <word>: 0 when the (quote-stripped) word names /,
# the home directory, /Users or /home or a user's home under them, or a
# system directory. Trailing "/", "/*" and "/." are ignored, so "~/" and
# "$HOME/*" count as the home directory.
_axonflow_protected_target() {
  local t="$1" home="${HOME:-}"
  t=$(_axonflow_firmlink "$t")
  # A path from /, ~ or $HOME that climbs with ".." can name anything above
  # its start (~/../$USER is the home directory): treat it as protected.
  case "$t" in
    /*/..|/*/../*|"~"/..|"~"/../*|"\$HOME"/..|"\$HOME"/../*) return 0 ;;
  esac
  while :; do
    case "$t" in
      /) break ;;
      */\*) t="${t%/\*}" ;;
      */.\*) t="${t%/.\*}" ;;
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
  # Redirections are not arguments: `rm -rf ~>/dev/null` removes ~.
  seg=$(printf '%s' "$seg" | LC_ALL=C sed -E 's/[0-9]*(&>>|&>|>>|>\||>&|<&|<>|>|<)[[:space:]]*[^[:space:]]*/ /g')
  read -r -a words <<<"$seg" || true
  n=${#words[@]}
  # \rm and rm run the same program (the backslash only skips an alias).
  for i in "${!words[@]}"; do words[$i]="${words[$i]#\\}"; done
  # The same words in lower case, for the command names: a case-insensitive
  # file system runs /bin/RM and SUDO as rm and sudo.
  [ "$n" -gt 0 ] || return 1
  local -a lwords
  read -r -a lwords <<<"$(printf '%s' "${words[*]}" | tr '[:upper:]' '[:lower:]')" || true
  i=0
  # Skip wrappers that run the next word as the command.
  local wrapper=""
  while [ "$i" -lt "$n" ]; do
    w="${lwords[$i]:-}"
    case "$w" in
      sudo|doas|command|nohup|nice|time|exec|builtin|env|xargs|caffeinate|timeout|gtimeout|coproc|watch|busybox) wrapper="$w"; i=$((i + 1)) ;;
      # Shell keywords that start a command list run the next word too.
      if|then|do|else|elif|while|until|!) i=$((i + 1)) ;;
      -*)
        [ -n "$wrapper" ] || break
        # Options that take a value: skip the value too (sudo -u root, env -u X, timeout -s KILL).
        case "$wrapper:${words[$i]}" in
          sudo:-u|sudo:-g|sudo:-h|sudo:-p|sudo:-C|sudo:-U|sudo:-r|sudo:-t|sudo:-D|sudo:-T|doas:-u|doas:-C|env:-u|env:-C|env:-S|env:-P|timeout:-s|timeout:-k|gtimeout:-s|gtimeout:-k|nice:-n|watch:-n|xargs:-I|xargs:-n|xargs:-P|xargs:-L|xargs:-s|xargs:-E|xargs:-d) i=$((i + 2)) ;;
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
  base="${lwords[$i]//\\/}"
  base="${base##*/}"
  # A command word built at run time ($(echo rm), $X, ${RM:-rm}) may be rm.
  case "${words[$i]}" in __AXF_SUB__*|\$*) base="rm" ;; esac
  case "$base" in
    bash|sh|ash|zsh|dash|ksh|csh|tcsh|fish|su|eval)
      [ "$depth" -lt 3 ] || return 1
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
      local opts=1 k=$((i + 1))
      while [ "$k" -lt "$n" ]; do
        w="${words[$k]}"
        if [ "$opts" = 1 ] && [ "$w" = "--" ]; then opts=0
        elif [ "$opts" = 1 ] && [[ "$w" == --* ]]; then
          case "$w" in --recursive|--no-preserve-root) recursive=1 ;; esac
        elif [ "$opts" = 1 ] && [[ "$w" == -* ]] && [ "$w" != "-" ]; then
          case "$w" in -*[rR]*) recursive=1 ;; esac
        elif _axonflow_protected_target "$w"; then
          # Taking ownership of Homebrew's prefix is its documented fix, not damage.
          case "$base:${w%/}" in chown:/usr/local|chgrp:/usr/local|chown:/opt/homebrew|chgrp:/opt/homebrew) ;; *) target="$w" ;; esac
        elif [ -n "${_AXONFLOW_CD_PROTECTED:-}" ]; then
          # After `cd <protected dir>`, *, . and ./* name that directory.
          case "$w" in '*'|.|./|'./*'|'.*') target="$w (in $_AXONFLOW_CD_PROTECTED)" ;; esac
        fi
        k=$((k + 1))
      done
      if [ "$recursive" = 1 ] && [ -n "$target" ]; then
        printf '%s' "a recursive $base of $target"
        return 0
      fi
      # `echo ~ | xargs rm -rf`: the targets arrive on stdin.
      if [ "$recursive" = 1 ] && [ "$wrapper" = xargs ] && [ -n "${_AXONFLOW_PIPE_PROTECTED:-}" ]; then
        printf '%s' "a recursive $base of $_AXONFLOW_PIPE_PROTECTED (through xargs)"
        return 0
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
          of=/dev/disk*|of=/dev/rdisk*|of=/dev/sd*|of=/dev/hd*|of=/dev/nvme*|of=/dev/xvd*|of=/dev/vd*|of=/dev/mmcblk*)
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
          *) [ -z "$root_hit" ] && _axonflow_protected_target "$w" && root_hit="$w" ;;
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
  seg="${seg//\"/}"; seg="${seg//\'/}"
  read -r -a words <<<"$seg" || true
  [ "${#words[@]}" -gt 0 ] || return 0
  b="${words[0]##*/}"
  case "$b" in
    echo|printf|ls|find)
      if [ "$b" = find ]; then
        _axonflow_find_filtered "${words[@]:1}" && return 0
      fi
      for ((k = 1; k < ${#words[@]}; k++)); do
        w="${words[$k]}"
        case "$w" in -*) continue ;; esac
        if _axonflow_protected_target "$w"; then printf '%s' "$w"; return 0; fi
      done
      ;;
  esac
  return 0
}

# _axonflow_brace_expand <command>: brace lists expanded the way the shell
# will (~/{tmp,cache} is ~/tmp ~/cache; ~/{,x} includes ~/ itself;
# hosted-{lin,x}k.mjs is hosted-link.mjs hosted-xk.mjs), so a { } list is
# not read as a group and a name split by one reads whole.
_axonflow_brace_expand() {
  local cmd="$1" k=0
  k=0
  while [ "$k" -lt 20 ] && [[ "$cmd" =~ ([^[:space:]{}\;\&\|]*)\{([^{}[:space:]]*,[^{}[:space:]]*)\}([^[:space:]{}\;\&\|]*) ]]; do
    local whole="${BASH_REMATCH[0]}" pre="${BASH_REMATCH[1]}" list="${BASH_REMATCH[2]}" post="${BASH_REMATCH[3]}" item out=""
    local IFS_SAVE="$IFS" noglob=0
    case "$-" in *f*) noglob=1 ;; esac
    set -f; IFS=','
    for item in $list""; do out="$out $pre$item$post"; done
    case "$list" in *,) out="$out $pre$post" ;; esac
    IFS="$IFS_SAVE"; [ "$noglob" = 1 ] || set +f
    cmd="${cmd/"$whole"/${out# }}"
    k=$((k + 1))
  done
  printf '%s' "$cmd"
}

_axonflow_catastrophic_reason_depth() {
  local depth="$1" cmd="$2" squeezed seg first arg k
  # $IFS and ${IFS} split words like a space (rm${IFS}-rf${IFS}~).
  cmd="${cmd//\$\{IFS\}/ }"; cmd="${cmd//\$IFS/ }"
  squeezed=$(printf '%s' "$cmd" | tr -d ' \t')
  case "$squeezed" in
    *':(){:|:&};:'*|*':(){:|:};:'*) printf '%s' "a fork bomb"; return 0 ;;
  esac
  if printf '%s' "$cmd" | LC_ALL=C grep -Eq '>[[:space:]]*/dev/(r?disk[0-9]|sd[a-z]|hd[a-z]|nvme[0-9]|xvd[a-z]|vd[a-z]|mmcblk[0-9])'; then
    printf '%s' "a raw write to a disk device"
    return 0
  fi
  # ${HOME}, ${HOME:?}, ${HOME:-x} ... all name the home directory: write them
  # as $HOME before the split below cuts the braces apart.
  cmd=$(printf '%s' "$cmd" | sed -E 's/\$\{HOME(:?[-?+=][^}]*)?\}/$HOME/g')
  # Expand brace lists the way the shell will (~/{tmp,cache} is ~/tmp
  # ~/cache; ~/{,x} includes ~/ itself), so a { } list is not read as a group.
  cmd=$(_axonflow_brace_expand "$cmd")
  # One simple command per line (see the awk below). So
  # `git commit -m "x; rm -rf ~"` stays one command, and a here-doc body is
  # not read as commands.
  _AXONFLOW_CD_PROTECTED=""
  _AXONFLOW_PIPE_PROTECTED=""
  while IFS= read -r seg; do
    [ -n "$seg" ] || continue
    if _axonflow_catastrophic_segment "$depth" "$seg"; then
      return 0
    fi
    # Remember a protected path a lister prints (echo ~, ls /, an unfiltered
    # find ~), for `... | xargs rm -rf` in the next command.
    _AXONFLOW_PIPE_PROTECTED=$(_axonflow_lists_protected "$seg")
    # Track `cd <protected>` (a bare cd goes home) for a later rm -rf *.
    read -r first arg _ <<<"${seg//[\"\']/}"
    case "${first#\\}" in
      cd|pushd)
        if [ -z "$arg" ] || _axonflow_protected_target "$arg"; then _AXONFLOW_CD_PROTECTED="${arg:-~}"
        else _AXONFLOW_CD_PROTECTED=""; fi
        ;;
    esac
  done <<EOF
$(printf '%s\n' "$cmd" | LC_ALL=C awk '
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
  { L[NR] = $0 }
  function push(t) { sp++; Q[sp] = ""; T[sp] = t; P[sp] = 0; BR[sp] = 0; SQ[sp] = 0 }
  # pop(): leave a $( ), backtick or (( )) level. A here-doc opened inside
  # one that closes on the same line (echo "$(cat <<X)") is not a here-doc
  # the scan can follow: unsure.
  function pop() { sp--; if (HL > sp) unsure = 1 }
  function term(c) { return (c == "" || index(" \t;|&<>()", c) > 0) }
  # scan(s): quote, $( ) and comment state across lines; queues the
  # here-docs this line opens. Returns 1 when the line ends in a backslash
  # outside single quotes (the command continues on the next line).
  function scan(s,   i, n, c, nx, q, rest, off, d, qt, st, pv) {
    n = length(s); HL = 0
    for (i = 1; i <= n; i++) {
      c = substr(s, i, 1); nx = substr(s, i + 1, 1); q = Q[sp]
      if (q == "\047") { if (c == "\047") Q[sp] = ""; continue }
      if (c == "\\") { if (i == n) return 1; i++; continue }
      if (q == "A") { if (c == "\047") Q[sp] = ""; continue }
      if (q == "\"") {
        if (c == "\"") Q[sp] = ""
        else if (c == "$" && nx == "(" && substr(s, i + 2, 1) == "(") { push("M"); i += 2 }
        else if (c == "$" && nx == "(") { push("$"); i++ }
        else if (c == "$" && nx == "{") { BR[sp]++; i++ }
        else if (c == "}" && BR[sp] > 0) BR[sp]--
        else if (c == "`") { if (T[sp] == "`") pop(); else push("`") }
        continue
      }
      pv = (i > 1 ? substr(s, i - 1, 1) : "")
      if (c == "#" && (pv == "" || index(" \t;|&()", pv) > 0)) return 0
      if (c == "\047" || c == "\"") { Q[sp] = c; continue }
      if (c == "$" && nx == "\047") { Q[sp] = "A"; i++; continue }
      # $(( )), (( )) and $[ ]: arithmetic, where << is a shift.
      if (c == "$" && nx == "(" && substr(s, i + 2, 1) == "(") { push("M"); i += 2; continue }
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
        if (substr(s, i + 2, 1) == "<") { i += 2; continue }
        # A here-doc opens only at the top of a command: not inside ${ },
        # arithmetic or a ( ); inside a $( ) or backtick only when that
        # stays open past the line (x=$(cat <<EOF ... EOF\n)).
        # In arithmetic, << and a number is a shift ($((1<<2))).
        if ((T[sp] == "M" || SQ[sp] > 0) && match(substr(s, i + 2), /^[ \t]*[0-9]/)) { i++; continue }
        if (BR[sp] > 0 || SQ[sp] > 0 || P[sp] > 0 || T[sp] == "M") { unsure = 1; return 0 }
        if (sp > 0 && (HL == 0 || sp < HL)) HL = sp
        rest = substr(s, i + 2); off = 2; st = 0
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
    sp = 0; Q[0] = ""; T[0] = ""; P[0] = 0; BR[0] = 0; SQ[0] = 0; np = 0; unsure = 0; cont = 0
    for (i = 1; i <= NR; i++) {
      cont = scan(L[i])
      if (cont || np == 0) continue
      # The bodies follow this line, in the order the here-docs were opened.
      for (k = 1; k <= np; k++) {
        found = 0
        while (i < NR) {
          i++; t = L[i]; if (PS[k]) sub(/^\t+/, "", t)
          body[i] = 1; qd[i] = PQ[k]
          if (t == PD[k]) { delim[i] = 1; found = 1; break }
        }
        if (!found) unsure = 1
      }
      np = 0
    }
    if (sp != 0 || Q[0] != "" || cont) unsure = 1
    if (unsure) { for (i = 1; i <= NR; i++) print L[i]; exit }
    outside = ""
    for (i = 1; i <= NR; i++) if (!body[i]) outside = outside " " L[i] " "
    # An ANSI-C word with an escape ($'"'"'\x62ash'"'"') can spell any program.
    ansic = (outside ~ /\$\047[^\047]*\\/)
    outside = tolower(outside); gsub(/["\047\\]/, "", outside)
    gsub(/[;&|()`$<>\t]/, " ", outside)
    shellword = ansic || (outside ~ /(^|[ \/])(sh|ash|bash|zsh|dash|ksh|csh|tcsh|fish|busybox|eval|source|\.|exec|xargs|sudo|doas|su|env|nohup|command|time|watch|parallel|coproc|script|at)( |$)/)
    for (i = 1; i <= NR; i++) {
      if (body[i] && (delim[i] || (qd[i] && !shellword))) continue
      print L[i]
    }
  }' | LC_ALL=C awk '
  { line = (NR > 1 ? line "\n" : "") $0 }
  END {
    # One simple command per output line. A $( ) or backtick substitution is
    # its own command (it runs) and stands in its outer command as one word,
    # so `echo "$(date) rm -rf /"` and `rm -rf $(true) ~` read as written.
    # Outside quotes ; | & ( ) { } and newlines split; inside double quotes
    # only a substitution does; inside single quotes nothing does.
    n = length(line); d = 0; q[0] = ""; buf[0] = ""; typ[0] = ""; par[0] = 0; extra = ""
    for (i = 1; i <= n; i++) {
      c = substr(line, i, 1); cq = q[d]
      if (c == "\\" && cq != "\047") {
        nx = substr(line, i + 1, 1)
        # A line continuation joins (r\<newline>m is rm).
        if (nx == "\n") { i++; continue }
        buf[d] = buf[d] c nx; i++; continue
      }
      if (cq == "\047") { if (c == "\047") q[d] = ""; buf[d] = buf[d] c; continue }
      # $'"'"'...'"'"' (ANSI-C): a backslash escapes the next character, so \'"'"' does
      # not close it (the backslash case above already copied escapes).
      if (cq == "A") { if (c == "\047") q[d] = ""; buf[d] = buf[d] c; continue }
      if (c == "$" && substr(line, i + 1, 1) == "\047") { q[d] = "A"; buf[d] = buf[d] "$\047"; i++; continue }
      # ${...} stays one word, but what is inside is code: a $( ) or backtick
      # in it (${x:-$(rm -rf ~)}) is its own command.
      if (c == "$" && substr(line, i + 1, 1) == "{") { bd[d]++; buf[d] = buf[d] "${"; i++; continue }
      if (c == "}" && bd[d] > 0) { bd[d]--; buf[d] = buf[d] "}"; continue }
      if ((c == "$" && substr(line, i + 1, 1) == "(") || (c == "`" && typ[d] != "`")) {
        if (c == "$") i++
        d++; q[d] = ""; buf[d] = ""; par[d] = 0; bd[d] = 0; typ[d] = (c == "`" ? "`" : "$"); continue
      }
      if (c == "`" && typ[d] == "`" && cq == "") {
        extra = extra buf[d] "\n"; d--; buf[d] = buf[d] "__AXF_SUB__"; continue
      }
      if (cq == "\"") { if (c == "\"") q[d] = ""; buf[d] = buf[d] c; continue }
      if (c == "\047" || c == "\"") { q[d] = c; buf[d] = buf[d] c; continue }
      if (c == "{" && substr(line, i + 1, 1) == "}") { buf[d] = buf[d] "{}"; i++; continue }
      if (c == "(") { par[d]++; buf[d] = buf[d] "\n"; continue }
      if (c == ")") {
        if (par[d] > 0) { par[d]--; buf[d] = buf[d] "\n"; continue }
        if (d > 0 && typ[d] == "$") { extra = extra buf[d] "\n"; d--; buf[d] = buf[d] "__AXF_SUB__"; continue }
        buf[d] = buf[d] "\n"; continue
      }
      if (index(";|&{}\r\n", c) > 0) { buf[d] = buf[d] "\n"; continue }
      buf[d] = buf[d] c
    }
    open = 0
    for (k = 0; k <= d; k++) if (q[k] != "") open = 1
    if (d > 0) open = 1
    while (d > 0) { extra = extra buf[d] "\n"; d-- }
    print buf[0]; printf "%s", extra
    # A quote left open, or a shell, interpreter or wrapper word anywhere
    # (bash <<< "...", sh -c "...", source <(echo ...), ... | sh): the quoted
    # text may run too, so it is also read with every quote dropped and split
    # on every separator, and a leading echo or printf (whose output a shell
    # would run) is dropped.
    t = tolower(line); gsub(/["\047\\]/, "", t); gsub(/[;&|()`$<>{}\t\r\n]/, " ", t)
    sw = ((" " t " ") ~ /[ \/](sh|ash|bash|zsh|dash|ksh|csh|tcsh|fish|busybox|eval|source|\.|exec|xargs|sudo|doas|su|env|nohup|command|time|watch|parallel|coproc|script|at) /) || (line ~ /\$\047[^\047]*\\/)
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

# axonflow_catastrophic_reason_nojq <hook_input_json>: the same check when jq
# is missing, reading tool_name and command with sed (one-line hook JSON).
axonflow_catastrophic_reason_nojq() {
  local input="$1" tool cmd
  tool=$(printf '%s' "$input" | sed -n -E 's/.*"tool_name"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' | head -1)
  case "$tool" in Bash|exec_command|shell) ;; *) return 1 ;; esac
  cmd=$(printf '%s' "$input" | sed -n -E 's/.*"(cmd|command)"[[:space:]]*:[[:space:]]*"(([^"\\]|\\.)*)".*/\2/p' | head -1)
  [ -n "$cmd" ] || return 1
  cmd=$(printf '%s' "$cmd" | sed -e 's/\\"/"/g' -e 's/\\\\/\\/g')
  _axonflow_catastrophic_reason_depth 0 "$cmd"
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

axonflow_limit_message() {
  local type="$1" deadline="$2"
  printf '%s' "AxonFlow governance is OFF until $(axonflow_limit_reset_text "$type" "$deadline"): $(axonflow_limit_fact_plain "$type"). Tool calls are allowed, except a local catastrophic-command check, and they are logged locally to ${AXONFLOW_DEGRADED_LOG}."
}

axonflow_limit_reminder() {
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
  local t="$1" prev
  t="${t//\$\{HOME\}/$HOME}"
  t="${t//\$HOME/$HOME}"
  t=$(printf '%s' "$t" | sed -E "s#(^|[[:space:]=:'\"])~/#\\1${HOME//#/\\#}/#g")
  while :; do
    prev="$t"
    t=$(printf '%s' "$t" | sed -E -e 's#//+#/#g' -e 's#/\./#/#g' -e 's#/\.$#/#' -e 's#/[^/[:space:]]+/\.\./#/#' -e 's#/[^/[:space:]]+/\.\.([[:space:]]|$)#/\1#')
    [ "$t" = "$prev" ] && break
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

# --- protected paths, read as the shell reads them (#136 b830526) ----------
# The helpers below are axonflow-claude-plugin #136's, verbatim
# (_axonflow_norm_path, _axonflow_canon_cmd, _axonflow_segments,
# _axonflow_cmdword_index, _axonflow_cmd_writes, _axonflow_find_reaches_config,
# _axonflow_dest_reaches_config, _axonflow_segment_asks, _axonflow_glob_names;
# _axonflow_firmlink and _axonflow_brace_expand sit in the guard section). The
# ones that name files are this host's: _axonflow_protected_hit,
# _axonflow_plugin_path_hit, _axonflow_config_paths, _axonflow_glob_word_hit
# and _axonflow_protected_shell.

# _axonflow_mark_dirs: AxonFlow's directories (config, ~/.config/axonflow,
# the cache's axonflow folder, ~/.cache/axonflow), one per line.
_axonflow_mark_dirs() {
  local m
  while IFS= read -r m; do [ -n "$m" ] && printf '%s\n' "${m%/*}"; done < <(_axonflow_install_markers)
  return 0
}

# The files in those directories that can switch governance off.
AXONFLOW_PROTECTED_NAMES="hosted-codex.json try-registration.json user-token.json degraded-audit.jsonl install-linked linked-sessions seatbelt-off trusted-env throttle-until codex-governance-off"

# _axonflow_norm_path <path> [cwd]: an absolute path with ~, $HOME and
# ${HOME} expanded, a relative path taken from <cwd>, and ".", ".." and "//"
# resolved (by text: symlinks are not followed). Glob characters are kept.
_axonflow_norm_path() {
  local p="$1" cwd="${2:-}" part out="" k=0 j nog=0 ifs_save="$IFS"
  local -a st
  p=$(_axonflow_firmlink "$p")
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
  _axonflow_firmlink "${out:-/}"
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
  c="${c//\\$'\n'/}"
  c="${c//\$\{IFS\}/ }"; c="${c//\$IFS/ }"
  # $'...' decoded the way bash reads it (\x69, \151, \n): --unl$'\x69'nk
  # is --unlink.
  case "$c" in
    *"\$'"*)
      c=$(printf '%s' "$c" | LC_ALL=C awk '
        function oct(s,  i, v) { v = 0; for (i = 1; i <= length(s); i++) v = v * 8 + substr(s, i, 1); return v }
        function hex(s,  i, v, h) { v = 0; for (i = 1; i <= length(s); i++) { h = index("0123456789abcdef", tolower(substr(s, i, 1))) - 1; v = v * 16 + h }; return v }
        { t = (NR > 1 ? t "\n" : "") $0 }
        END {
          out = ""; n = length(t); i = 1
          while (i <= n) {
            c = substr(t, i, 1)
            if (c == "$" && substr(t, i + 1, 1) == "\047") {
              i += 2; out = out "\047"
              while (i <= n) {
                c = substr(t, i, 1)
                if (c == "\047") { i++; break }
                if (c == "\\") {
                  r = substr(t, i + 1)
                  if (match(r, /^x[0-9A-Fa-f][0-9A-Fa-f]?/)) { out = out sprintf("%c", hex(substr(r, 2, RLENGTH - 1))); i += 1 + RLENGTH; continue }
                  if (match(r, /^[0-7][0-7]?[0-7]?/)) { out = out sprintf("%c", oct(substr(r, 1, RLENGTH))); i += 1 + RLENGTH; continue }
                  e = substr(r, 1, 1); m = index("ntrabfve", e)
                  if (m > 0) { out = out substr("\n\t\r\007\b\f\013\033", m, 1); i += 2; continue }
                  out = out e; i += 2; continue
                }
                out = out c; i++
              }
              out = out "\047"
              continue
            }
            out = out c; i++
          }
          printf "%s", out
        }')
      ;;
  esac
  c="${c//\$\"/\"}"
  c="${c//\\/}"
  c="${c//\"/}"
  c="${c//\'/}"
  printf '%s' "$c"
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
_axonflow_cmdword_index() {
  local i=0 w wrapper=""
  local -a a=("$@")
  while [ "$i" -lt "${#a[@]}" ]; do
    w="${a[$i]}"
    case "$w" in
      sudo|doas|command|nohup|nice|time|exec|env|xargs|timeout|gtimeout|caffeinate|builtin|busybox) wrapper="$w" ;;
      '{'|'}'|'!'|if|then|do|else|elif|while|until) ;;
      -*) [ -n "$wrapper" ] || break ;;
      [A-Za-z_]*=*) ;;
      [0-9]*) case "$wrapper" in timeout|gtimeout|nice) ;; *) break ;; esac ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  printf '%s' "$i"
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
  while IFS= read -r seg; do
    set -f; read -r -a ws <<<"$seg" || true; set +f
    [ "${#ws[@]}" -gt 0 ] || continue
    i=$(_axonflow_cmdword_index "${ws[@]}")
    [ "$i" -lt "${#ws[@]}" ] || continue
    g=$(printf '%s' "${ws[$i]##*/}" | tr '[:upper:]' '[:lower:]')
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
  b=$(printf '%s' "${ws[$i]##*/}" | tr '[:upper:]' '[:lower:]')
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

# _axonflow_glob_names <pattern> <path> [parent]: 0 when <pattern> (a path,
# or a glob the shell would expand) can name <path> or something under it,
# or, with [parent] = 1, a directory above it. A wildcard never matches "/"
# (the shell's expansion does not), so the pattern is compared one level at a
# time: cut to as many "/" as the path has, or the path cut to as many as the
# pattern has. A literal path is the pattern that names itself. Callers set
# nocasematch.
_axonflow_glob_names() {
  local p="$1" t="$2" parent="${3:-0}" ps ts n cut rest
  ps="${p//[!\/]/}"; ts="${t//[!\/]/}"
  if [ "${#ps}" -eq "${#ts}" ]; then
    # shellcheck disable=SC2053 # a glob on purpose
    [[ "$t" == $p ]]
    return
  fi
  if [ "${#ps}" -gt "${#ts}" ]; then
    # Under <path>: the pattern's first levels must name it.
    cut=""; rest="$p"; n=0
    while [ "$n" -le "${#ts}" ]; do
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
  while [ "$n" -le "${#ps}" ]; do
    case "$rest" in */*) cut="$cut${rest%%/*}/"; rest="${rest#*/}" ;; *) cut="$cut$rest"; rest="" ;; esac
    n=$((n + 1))
  done
  cut="${cut%/}"
  # shellcheck disable=SC2053
  [[ "$cut" == $p ]]
}

# _axonflow_protected_hit <normalized path or glob> [cwd] [writes]: prints
# what the path names and returns 0 when it is one of AxonFlow's
# directories, a file in one (AXONFLOW_PROTECTED_NAMES, or anything under
# it) or, with [writes] = 1 (the default; a command that writes), a
# directory above one inside the home directory (~/.config, ~/.cache).
# Reading one (ls ~/.config) is not a hit. The match ignores case (macOS
# file names do). A glob (~/.con*, ~/.c*/axon*/seatbelt-off) matches when
# the shell's expansion could name one of those (_axonflow_glob_names, #136).
_axonflow_protected_hit() {
  local p="$1" writes="${3:-1}" c d f a home pc hc rc=1 hit="" nocase_was=0
  local -a dirs cands
  home=$(_axonflow_norm_path "$HOME") || home="$HOME"
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    d=$(_axonflow_norm_path "$d") || continue
    dirs[${#dirs[@]}]="$d"
    cands[${#cands[@]}]="$d"
    for f in $AXONFLOW_PROTECTED_NAMES; do cands[${#cands[@]}]="$d/$f"; done
  done < <(_axonflow_mark_dirs)
  [ "${#dirs[@]}" -gt 0 ] || return 1
  shopt -q nocasematch && nocase_was=1
  shopt -s nocasematch
  for c in "${cands[@]}"; do
    # The file itself or, for a directory, anything in it.
    if _axonflow_glob_names "$p" "$c"; then hit="$c"; rc=0; break; fi
  done
  if [ "$rc" = 1 ] && [ "$writes" = 1 ]; then
    # A directory above one, inside the home directory (never the home
    # directory itself, nor a pattern that could only name it).
    pc="${p//[!\/]/}"; hc="${home//[!\/]/}"
    for a in "${dirs[@]}"; do
      case "$a" in "$home"/*) ;; *) continue ;; esac
      [ "${#pc}" -gt "${#hc}" ] || continue
      if _axonflow_glob_names "$p" "$a" 1; then hit="$p"; rc=0; break; fi
    done
  fi
  [ "$nocase_was" = 1 ] || shopt -u nocasematch
  [ "$rc" = 0 ] && printf '%s' "$hit"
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

# _axonflow_plugin_path_hit <normalized path or glob>: 0, printing it, when
# the path is (or is under) one of _axonflow_host_plugin_paths, a glob that
# can expand to one, or a directory above one inside the home directory
# (as #136 counts ~/.claude for its settings). An agent
# that edits the hooks defeats every rule here. Case is ignored.
_axonflow_plugin_path_hit() {
  local p="$1" x home pc hc rc=1 nocase_was=0
  home=$(_axonflow_norm_path "$HOME") || home="$HOME"
  pc="${p//[!\/]/}"; hc="${home//[!\/]/}"
  shopt -q nocasematch && nocase_was=1
  shopt -s nocasematch
  while IFS= read -r x; do
    [ -n "$x" ] || continue
    x=$(_axonflow_norm_path "$x") || continue
    # The path, or a glob that can expand to it (~/.cur*/plugins/x).
    if _axonflow_glob_names "$p" "$x"; then rc=0; break; fi
    # A directory above one, inside the home directory (rm -rf ~/.codex),
    # never the home directory itself: this function is asked only for a
    # command that writes.
    case "$x" in
      "$home"/*) if [ "${#pc}" -gt "${#hc}" ] && _axonflow_glob_names "$p" "$x" 1; then rc=0; break; fi ;;
    esac
  done < <(_axonflow_host_plugin_paths)
  [ "$nocase_was" = 1 ] || shopt -u nocasematch
  [ "$rc" = 0 ] && printf '%s' "the plugin's own files ($p)"
  return "$rc"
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
    b="${w%/}"; b="${b##*/}"; b="${b#*=}"
    [ -n "$b" ] || continue
    for nm in install-linked:install-linked hosted-codex.json:hosted-codex seatbelt-off:seatbelt-off throttle-until:throttle-until degraded-audit.jsonl:degraded-audit trusted-env:trusted-env codex-governance-off:codex-governance-off; do
      stem="${nm#*:}"; nm="${nm%%:*}"
      # shellcheck disable=SC2053 # a glob on purpose
      [[ "$nm" == $b ]] || continue
      for run in $(printf '%s' "$b" | sed -e 's/\[[^]]*\]/ /g' -e 's/[*?]/ /g'); do
        if [ "${#run}" -ge 3 ] && [[ "$stem" == *"$run"* ]]; then hit="$w (could name $nm)"; rc=0; break 3; fi
      done
    done
  done
  [ "$noglob" = 1 ] || set +f
  [ "$nocase_was" = 1 ] || shopt -u nocasematch
  [ "$rc" = 0 ] && printf '%s' "$hit"
  return "$rc"
}

# _axonflow_protected_shell <command> [cwd]: prints "config|<what>" or
# "plugin|<what>" and returns 0 when a shell command reaches a protected
# path, read from the canonical command (brace lists expanded) as #136's
# axonflow_touches_protected_config reads a Bash command: --unlink in a node
# command, a glob word that can name AxonFlow's files, then one simple command
# at a time following cd (a find, recursive copy, cpio -p, pax -rw or extract
# that reaches AxonFlow's files without naming one, or a find piped to an
# xargs that writes), then every word and its value after
# "=", with NAME=value assignments expanded, normalized and matched against
# _axonflow_protected_hit and, for a command that writes,
# _axonflow_plugin_path_hit.
_axonflow_protected_shell() {
  local cmd cwd="${2:-}" n w cand v k hit seg segcwd writes=1 wflag=0 low lastfind="" findcwd="" xi
  local -a names=() vals=() words=() sw
  cmd=$(_axonflow_canon_cmd "$1")
  [ -n "$cmd" ] || return 1
  cmd=$(_axonflow_brace_expand "$cmd")
  low=$(_axonflow_lc "$cmd")
  _axonflow_cmd_writes "$cmd" && { writes=0; wflag=1; }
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
  # shellcheck disable=SC2016 # a literal $HOME is written
  cmd=$(printf '%s' "$cmd" | sed -E 's/\$\{HOME(:?[-?+=][^}]*)?\}/$HOME/g')
  segcwd="$cwd"
  while IFS= read -r seg; do
    set -f; read -r -a sw <<<"$seg" || true; set +f
    [ "${#sw[@]}" -gt 0 ] || continue
    case "${sw[0]}" in
      cd|pushd) if n=$(_axonflow_norm_path "${sw[1]:-~}" "$segcwd"); then segcwd="$n"; fi; continue ;;
    esac
    if hit=$(_axonflow_segment_asks "$segcwd" "$seg"); then printf 'config|%s' "$hit"; return 0; fi
    # A find whose list a later xargs acts on (find ~ -name x | xargs rm)
    # counts as a find that deletes, unless xargs only reads.
    xi=$(_axonflow_cmdword_index "${sw[@]}")
    case "$(_axonflow_lc "${sw[$xi]:-}")" in
      find|*/find) lastfind="${sw[*]:$((xi + 1))}"; findcwd="$segcwd"; continue ;;
    esac
    if [ -n "$lastfind" ] && [ "$xi" -gt 0 ]; then
      case " $(_axonflow_lc "${sw[*]:0:$xi}") " in
        *[\ /]xargs\ *)
          case "$(_axonflow_lc "${sw[$xi]:-}")" in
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
  k=0
  while [ "$k" -lt "${#words[@]}" ]; do
    w="${words[$k]}"
    v=0
    while [ "$v" -lt "${#names[@]}" ]; do
      w="${w//\$\{${names[$v]}\}/${vals[$v]}}"
      w="${w//\$${names[$v]}/${vals[$v]}}"
      v=$((v + 1))
    done
    case "$w" in
      cd|pushd)
        cand="${words[$((k + 1))]:-~}"
        if n=$(_axonflow_norm_path "$cand" "$cwd"); then cwd="$n"; fi
        ;;
    esac
    if [[ "$w" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      names[${#names[@]}]="${BASH_REMATCH[1]}"
      vals[${#vals[@]}]="${BASH_REMATCH[2]}"
    fi
    for cand in "$w" "${w#*=}"; do
      n=$(_axonflow_norm_path "$cand" "$cwd") || continue
      # A directory above AxonFlow's (~/.config, ~/.cache) counts only for a
      # command that writes (as in #136 b830526): a listing of ~/.config runs.
      if hit=$(_axonflow_protected_hit "$n" "$cwd" "$wflag"); then printf 'config|%s' "$hit"; return 0; fi
      if [ "$writes" = 0 ] && hit=$(_axonflow_plugin_path_hit "$n"); then printf 'plugin|%s' "$hit"; return 0; fi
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
  # One reading of the command for every text check: #136's canonical form
  # (quotes, escapes, ANSI-C and $'' strings, here-doc bodies resolved).
  text=$(_axonflow_brace_expand "$(_axonflow_canon_cmd "$cmd")")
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
  if [ "$kind" = config ]; then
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
