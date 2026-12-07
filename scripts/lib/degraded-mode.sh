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
  i=0
  # Skip wrappers that run the next word as the command.
  local wrapper=""
  while [ "$i" -lt "$n" ]; do
    w="${words[$i]}"
    case "$w" in
      sudo|doas|command|nohup|nice|time|exec|builtin|env|xargs|caffeinate|timeout|gtimeout|coproc|watch) wrapper="$w"; i=$((i + 1)) ;;
      # Shell keywords that start a command list run the next word too.
      if|then|do|else|elif|while|until|!) i=$((i + 1)) ;;
      -*)
        [ -n "$wrapper" ] || break
        # Options that take a value: skip the value too (sudo -u root, env -u X, timeout -s KILL).
        case "$wrapper:$w" in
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
  base="${words[$i]//\\/}"
  base="${base##*/}"
  # A command word built at run time ($(echo rm), $X, ${RM:-rm}) may be rm.
  case "${words[$i]}" in __AXF_SUB__*|\$*) base="rm" ;; esac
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
# narrows the walk to specific entries: a fixed name (.DS_Store, __pycache__)
# or a pattern that ends in a literal part with a letter or digit after its
# last wildcard (*.pyc, */node_modules, *~). A pattern of wildcards and
# classes only (*, .*, ?*, [a-z]*, */*) matches nearly everything: not a
# filter. A -regex counts only as ".*" plus such a literal tail (.*\.pyc).
_axonflow_find_anchored() {
  local t="$1" p="$2" tail
  [ -n "$p" ] || return 1
  case "$t" in
    -regex|-iregex)
      [[ "$p" =~ ^\.\*(\\\.|/)?[A-Za-z0-9_~-]+((\\\.|/)[A-Za-z0-9_~-]+)*\$?$ ]]
      return
      ;;
  esac
  if [[ "$p" =~ ^.*[]*?[](.*)$ ]]; then
    tail="${BASH_REMATCH[1]}"
  else
    tail="$p"
  fi
  [[ "$tail" =~ [A-Za-z0-9_~-] ]]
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

_axonflow_catastrophic_reason_depth() {
  local depth="$1" cmd="$2" squeezed seg first arg k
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
  # cat <<EOF > x.sh && bash x.sh). Any other body is scanned as commands.
  # A delimiter with a backslash or partial quoting counts as unquoted.
  # Line continuations are joined later.
  { L[NR] = $0 }
  END {
    skip = ""
    for (i = 1; i <= NR; i++) {
      if (skip != "") {
        t = L[i]; if (strip) sub(/^\t+/, "", t)
        body[i] = 1; qd[i] = quoted
        if (t == skip) { skip = ""; delim[i] = 1 }
        continue
      }
      s = L[i]; p = index(s, "<<")
      while (p > 0 && (substr(s, p + 2, 1) == "<" || (p > 1 && substr(s, p - 1, 1) == "<"))) {
        np = index(substr(s, p + 3), "<<"); p = (np > 0 ? p + 2 + np : 0)
      }
      if (p > 0) {
        rest = substr(s, p + 2); strip = 0
        if (substr(rest, 1, 1) == "-") { strip = 1; rest = substr(rest, 2) }
        sub(/^[ \t]*/, "", rest)
        quoted = 0
        if (match(rest, /^\047[A-Za-z_][A-Za-z0-9_]*\047/) || match(rest, /^"[A-Za-z_][A-Za-z0-9_]*"/)) {
          d = substr(rest, 2, RLENGTH - 2); quoted = 1; skip = d
        } else if (match(rest, /^[A-Za-z_][A-Za-z0-9_]*/)) {
          nx = substr(rest, RLENGTH + 1, 1)
          if (nx != "\\" && nx != "\047" && nx != "\"") { skip = substr(rest, 1, RLENGTH) }
        }
      }
    }
    outside = ""
    for (i = 1; i <= NR; i++) if (!body[i]) outside = outside " " L[i] " "
    gsub(/[;&|()`$<>\t]/, " ", outside)
    shellword = (outside ~ /(^|[ \/])(sh|bash|zsh|dash|ksh|fish|eval|source|\.|exec|xargs|sudo|doas|env|nohup|command|time|watch|parallel|coproc)( |$)/)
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
        if (nx == "\n") { buf[d] = buf[d] " "; i++; continue }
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
    t = line; gsub(/["\047\\]/, "", t); gsub(/[;&|()`$<>{}\t\r\n]/, " ", t)
    sw = ((" " t " ") ~ /[ \/](sh|bash|zsh|dash|ksh|fish|eval|source|\.|exec|xargs|sudo|doas|env|nohup|command|time|watch|parallel|coproc) /)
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
  local t="$1" d="$2"
  [ -n "$d" ] && [ "$d" != / ] && [ "$d" != "$(_axonflow_lc "$HOME")" ] || return 1
  case "$t" in *"$d"|*"$d"/|*"$d"[[:space:]\;\&\|\)\<\>\`\'\"]*|*"$d"/[[:space:]\;\&\|\)\<\>\`\'\"]*) ;; *) return 1 ;; esac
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
  text=$(_axonflow_lc "$(axonflow_normalize_paths "$text")")
  dir=$(_axonflow_lc "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)")
  if printf '%s' "$text" | grep -Eq 'axonflow-off\.sh[^;&|]*(^|[^a-z])off([^a-z]|$)'; then
    printf 'off|it turns AxonFlow governance off'; return 0
  fi
  if printf '%s' "$text" | grep -q 'hosted-link\.mjs' && printf '%s' "$text" | grep -Eq -- '--(replace|unlink|endpoint|portal)([^a-z]|$)'; then
    printf 'config|it re-links AxonFlow to another account or endpoint'; return 0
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
  if printf '%s' "$text" | grep -Eq '\.codex/(hooks\.json|config\.toml)' && printf '%s' "$text" | grep -Eq "$write"; then
    printf "off|it changes Codex's hook configuration"; return 0
  fi
  # Where Codex installs plugins, and the plugin's marketplace copy: the
  # agent must not edit the hook script that checks it.
  local h p
  h=$(_axonflow_lc "$(axonflow_normalize_paths "$HOME")")
  for p in "$h/.codex/plugins" "$h/.axonflow/codex-marketplace" "axonflow-codex-marketplace"; do
    if printf '%s' "$text" | grep -Fq "$p" && printf '%s' "$text" | grep -Eq "$write"; then
      printf 'off|it changes the installed AxonFlow plugin'; return 0
    fi
  done
  if printf '%s' "$text" | grep -Fq "$dir" && printf '%s' "$text" | grep -Eq "$write" \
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

# Settings that only change how the plugin talks to the person, never where
# or how a call is decided.
_axonflow_env_benign() {
  case "$1" in AXONFLOW_TELEMETRY|AXONFLOW_PLUGIN_VERSION_CHECK|AXONFLOW_DEGRADED_REMINDER_EVERY) return 0 ;; esac
  return 1
}
_axonflow_env_secret() {
  # A proxy URL can carry a password, so it is pinned by its hash too.
  case "$1" in AXONFLOW_AUTH|AXONFLOW_USER_TOKEN|AXONFLOW_MCP_AUTHORIZATION|AXONFLOW_LICENSE_TOKEN|AXONFLOW_RECOVER_TOKEN|HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|http_proxy|https_proxy|all_proxy) return 0 ;; esac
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
    if [ -f "$f" ] && { grep -Eq '(^|[^A-Za-z0-9_])(AXONFLOW_[A-Z0-9_]+|HOME|XDG_CONFIG_HOME|XDG_CACHE_HOME|TMPDIR|HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|NO_PROXY|http_proxy|https_proxy|all_proxy|no_proxy|CURL_HOME|SSL_CERT_FILE|SSL_CERT_DIR|CURL_CA_BUNDLE)([^A-Za-z0-9_]|$)' "$f" 2>/dev/null || LC_ALL=C grep -q '\\[uU]' "$f" 2>/dev/null; }; then
      printf '%s' "$f"
      return 0
    fi
    [ -e "$d/.git" ] && return 1
    [ "$d" = / ] && return 1
    d=$(dirname -- "$d")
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
    _axonflow_env_benign "$name" && continue
    [ -n "${!name+x}" ] || continue
    _axonflow_env_approved "$name" "${!name}" && continue
    printf '%s|%s|%s' "$src" "$name" "$(_axonflow_env_pin_line "$name" "${!name}")"
    return 0
  done <<<"$(grep -oE '(AXONFLOW_[A-Z0-9_]+|HOME|XDG_CONFIG_HOME|XDG_CACHE_HOME|TMPDIR|HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|NO_PROXY|http_proxy|https_proxy|all_proxy|no_proxy|CURL_HOME|SSL_CERT_FILE|SSL_CERT_DIR|CURL_CA_BUNDLE)' "$src" 2>/dev/null | sort -u)"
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
