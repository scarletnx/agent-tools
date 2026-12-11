#!/bin/bash
# Gate test of wimsylocal: test_wimsylocal.py, offline and in a throwaway folder of its own, never the real store
# (~/.local/state/wimsylocal) nor a real session: the store, a fake /proc, each side's MCP server, the listener, and
# both ends as processes (a fake Claude Code with the flag, a fake agy).
set -u
S=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
cd "$T" || exit 1
# -I: no user site, no current folder on the path; XDG_STATE_HOME: a default store, if any test fell back to it,
# lands here
XDG_STATE_HOME=$T/state PYTHONDONTWRITEBYTECODE=1 timeout 300 python3 -I "$S/test_wimsylocal.py" 2>"$T/err"
rc=$?
tail -3 "$T/err"
[ ! -e "$T/state/wimsylocal" ] || { echo "FAIL a test wrote the default store"; rc=1; }
exit "$rc"
