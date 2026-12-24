#!/bin/bash
# gh.sh [--env] [GH ARGS...]: gh with the session it needs chosen here, never by hand (memory gh-without-desktop; the
# global CLAUDE.md's 401 after KDE restarted). gh keeps its token in the desktop keyring, reached over the session's
# D-Bus:
#   - a plasmashell of this user runs: its DBUS_SESSION_BUS_ADDRESS is exported (a shell started before KDE
#     restarted holds a stale one, and gh answers 401 "token invalid"), and gh's own config is used;
#   - none runs (after a power cut, before his login): every gh call would hang on the keyring, so the plain-token
#     config is used, GH_CONFIG_DIR=~/.config/gh-plain with D-Bus pointed at no socket; a gh-plain with no login is
#     refused, with the login command DraVee runs (in tmux, pressing Enter and typing the code on the device page).
# --env prints the choice as shell lines for eval (a script that runs gh itself); otherwise gh runs with ARGS and its
# exit status is gh.sh's. Each call is a line of ~/.local/state/gh-sh/calls.log (GH_SH_LOG; none: no log): when, AGENT_ID,
# the parent's pid, the first 160 letters of ARGS, and the end of the parent's command. It stays on this machine. Exit 2: a refused argument or no login to use. GH_SH_PROC (/proc), GH_SH_PLAIN (the
# plain config dir), GH_SH_CACHE (plasmashell D-Bus cache file; none: no cache) and GH_SH_GH (gh) are the gate test's. Gate test: tools/test-gh-sh.sh.
set -u
PROC=${GH_SH_PROC:-/proc}
PLAIN=${GH_SH_PLAIN:-$HOME/.config/gh-plain}
GH=${GH_SH_GH:-gh}
as_env=0
case "${1:-}" in
    -h|--help) sed -n '2,/^set -u/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    --env) as_env=1; shift; [ $# = 0 ] || { echo "gh.sh: --env takes nothing after it, got '$1'" >&2; exit 2; } ;;
esac
bus="" uid=$UID
if [ -n "${GH_SH_CACHE+x}" ]; then
    CACHE=$GH_SH_CACHE
elif [ "$PROC" = /proc ]; then
    CACHE=${XDG_RUNTIME_DIR:-/tmp}/gh-sh-dbus-$uid
else
    CACHE=none
fi
proc_starttime() {
    local _s=""
    st=""
    if [ -r "$1/stat" ]; then
        IFS= read -r _s < "$1/stat" 2>/dev/null || return 0
        _s=${_s##*) }
        # field 3 is state ($1 after stripping "pid (comm) "), so field 22 (starttime) is $20
        set -- $_s
        st=${20:-}
    fi
}
if [ "$CACHE" != none ] && [ -r "$CACHE" ]; then
    c_proc="" c_pid="" c_st="" c_bus=""
    IFS=$'\t' read -r c_proc c_pid c_st c_bus < "$CACHE" 2>/dev/null || true
    if [ "$c_proc" = "$PROC" ] && [ -n "$c_pid" ] && [ -n "$c_bus" ] && [ -O "$PROC/$c_pid" ] && [ -r "$PROC/$c_pid/comm" ]; then
        comm=""; { read -r comm < "$PROC/$c_pid/comm"; } 2>/dev/null
        if [ "$comm" = plasmashell ]; then
            proc_starttime "$PROC/$c_pid"
            [ "$st" = "$c_st" ] && bus=$c_bus
        fi
    fi
fi
if [ -z "$bus" ]; then
    found_pid="" found_st=""
    for p in "$PROC"/[0-9]*; do
        comm=""; { read -r comm < "$p/comm"; } 2>/dev/null  # no fork: a process for each of a thousand processes takes seconds on a busy machine
        [ "$comm" = plasmashell ] || continue
        [ -O "$p" ] || continue
        bus=$(tr '\0' '\n' < "$p/environ" 2>/dev/null | sed -n 's/^DBUS_SESSION_BUS_ADDRESS=//p' | head -1)
        if [ -n "$bus" ]; then
            found_pid=${p##*/}
            proc_starttime "$p"
            found_st=$st
            break
        fi
    done
    if [ "$CACHE" != none ]; then
        if [ -n "$bus" ]; then
            tmp="$CACHE.tmp.$$"
            printf '%s\t%s\t%s\t%s\n' "$PROC" "$found_pid" "$found_st" "$bus" > "$tmp" 2>/dev/null && mv -f "$tmp" "$CACHE" 2>/dev/null || rm -f "$tmp" 2>/dev/null
        else
            rm -f "$CACHE" 2>/dev/null
        fi
    fi
fi
if [ -n "$bus" ]; then
    vars=("DBUS_SESSION_BUS_ADDRESS=$bus") unset_cfg=1
else
    [ -s "$PLAIN/hosts.yml" ] || {
        echo "gh.sh: no desktop session (no plasmashell of $(id -un) with a D-Bus address), and $PLAIN has no login (no hosts.yml): DraVee logs in once, in tmux: DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent-bus GH_CONFIG_DIR=$PLAIN BROWSER=echo gh auth login --hostname github.com --git-protocol https --web --insecure-storage" >&2
        exit 2
    }
    vars=("DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent-bus" "GH_CONFIG_DIR=$PLAIN") unset_cfg=0
fi
if [ "$as_env" = 1 ]; then
    for v in "${vars[@]}"; do printf 'export %s=%q\n' "${v%%=*}" "${v#*=}"; done
    [ "$unset_cfg" = 0 ] || echo "unset GH_CONFIG_DIR"
    exit 0
fi
# who asked what: GitHub counts REST requests (5,000 an hour for the account), and says nothing of who made them
log=${GH_SH_LOG:-${XDG_STATE_HOME:-$HOME/.local/state}/gh-sh/calls.log}
if [ "$log" != none ] && mkdir -p "${log%/*}" 2>/dev/null; then
    [ "$(stat -c %s "$log" 2>/dev/null || echo 0)" -lt 4000000 ] || mv -f "$log" "$log.1"
    who=$({ tr '\0\n\t' '   ' < "$PROC/$PPID/cmdline"; } 2>/dev/null) what="$*"
    printf '%s\t%s\t%s\t%s\t%s\n' "$(date '+%F %T')" "${AGENT_ID:--}" "$PPID" "$(tr '\n\t' '  ' <<< "${what:0:160}")" "${who: -160}" >> "$log" 2>/dev/null
fi
if [ "$unset_cfg" = 1 ]; then exec env -u GH_CONFIG_DIR "${vars[@]}" "$GH" "$@"; fi
exec env "${vars[@]}" "$GH" "$@"
