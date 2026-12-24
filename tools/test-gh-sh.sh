#!/bin/bash
# test-gh-sh.sh: gate test of gh.sh, with a /proc, a plain config and a gh of its own; nothing goes to GitHub
set -u
cd "$(dirname "$0")" || exit 1
t=$(mktemp -d) && trap 'rm -rf "$t"' EXIT
bad=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: '$2', wanted '$3'"; bad=1; fi; }
mkdir -p "$t"/proc/{11,12,13} "$t/plain" "$t/bin"
echo bash > "$t/proc/11/comm"   # 12 has none, as a process that has just ended
echo plasmashell > "$t/proc/13/comm"
printf 'A=1\0DBUS_SESSION_BUS_ADDRESS=unix:path=/x\0' > "$t/proc/13/environ"
printf '#!/bin/bash\necho "$DBUS_SESSION_BUS_ADDRESS ${GH_CONFIG_DIR:-own} $*"; exit 7\n' > "$t/bin/gh"
printf '#!/bin/bash\necho cat >> "%s/forks"\nexec /bin/cat "$@"\n' "$t" > "$t/bin/cat"
chmod +x "$t/bin/gh" "$t/bin/cat"
export GH_SH_PROC=$t/proc GH_SH_PLAIN=$t/plain GH_SH_GH=$t/bin/gh GH_SH_LOG=$t/log GH_CONFIG_DIR=/stale
got=$(PATH=$t/bin:$PATH ./gh.sh pr list; echo $?)
check "a desktop session: its bus, gh's own config, gh's exit status" "$got" "unix:path=/x own pr list"$'\n'7
check "no process for each one in /proc" "$([ -e "$t/forks" ] && wc -l < "$t/forks")" ""
check "the call is in the log" "$(cut -f4 "$t/log")" "pr list "
check "--env" "$(./gh.sh --env)" "export DBUS_SESSION_BUS_ADDRESS=unix:path=/x"$'\n'"unset GH_CONFIG_DIR"
rm -r "$t/proc/13"
./gh.sh pr list > /dev/null 2>&1
check "no session and no login: refused" $? 2
echo x > "$t/plain/hosts.yml"
check "no session: the plain config" "$(./gh.sh pr list)" "unix:path=/nonexistent-bus $t/plain pr list"

# D-Bus cache: hit skips /proc scan, recycled starttime invalidates, dead pid invalidates
mkdir -p "$t/proc/13"
echo plasmashell > "$t/proc/13/comm"
echo "13 (plasmashell) S 1 13 13 0 -1 4194304 0 0 0 0 0 0 0 0 20 0 1 0 1001 0 0" > "$t/proc/13/stat"
printf 'A=1\0DBUS_SESSION_BUS_ADDRESS=unix:path=/cached1\0' > "$t/proc/13/environ"
export GH_SH_CACHE=$t/dbus.cache
check "cache miss populates cache and returns bus" "$(./gh.sh --env)" "export DBUS_SESSION_BUS_ADDRESS=unix:path=/cached1"$'\n'"unset GH_CONFIG_DIR"
check "cache file created with pid and starttime" "$(cut -f2,3,4 "$t/dbus.cache")" $'13\t1001\tunix:path=/cached1'
# remove environ: a true cache hit never re-reads environ
rm "$t/proc/13/environ"
check "cache hit reuses cached bus without reading environ" "$(./gh.sh --env)" "export DBUS_SESSION_BUS_ADDRESS=unix:path=/cached1"$'\n'"unset GH_CONFIG_DIR"
# recycled PID with new starttime must invalidate cache and read new environ
echo "13 (plasmashell) S 1 13 13 0 -1 4194304 0 0 0 0 0 0 0 0 20 0 1 0 2002 0 0" > "$t/proc/13/stat"
printf 'DBUS_SESSION_BUS_ADDRESS=unix:path=/cached2\0' > "$t/proc/13/environ"
check "recycled pid (new starttime) invalidates cache" "$(./gh.sh --env)" "export DBUS_SESSION_BUS_ADDRESS=unix:path=/cached2"$'\n'"unset GH_CONFIG_DIR"
# dead PID invalidates cache and falls back to plain config
rm -r "$t/proc/13"
check "stale dead pid invalidates cache -> plain config" "$(./gh.sh pr list)" "unix:path=/nonexistent-bus $t/plain pr list"
check "cache file removed when no plasmashell" "$([ -e "$t/dbus.cache" ] && echo exists || echo gone)" "gone"
exit $bad
