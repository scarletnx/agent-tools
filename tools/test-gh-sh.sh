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
exit $bad
