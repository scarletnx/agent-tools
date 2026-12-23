#!/bin/bash
# Gate test of ready-after-tests.sh's comment on a PR that is not ready: one that names a game is held back, one with
# a title ID goes. gh and the scan are stand-ins, and a --require that is not met ends the run before any build.
set -u
here=$(dirname "$(readlink -f "$0")")
T=$(mktemp -d); trap 'rm -r "$T"' EXIT
fails=0
mkdir "$T/bin" "$T/tree"; touch "$T/tree/build.ninja"; echo a_test > "$T/names"
cat > "$T/bin/gh" <<'X'
#!/bin/bash
[ "$2" = view ] && echo "OPEN true"
[ "$2" = comment ] && touch "$POSTED"
exit 0
X
chmod +x "$T/bin/gh"
# the scan's lines, as game-tag.py prints them: an ID bare, a name in quotes, exit 1 for either, 2 when it cannot look
cat > "$T/scan.py" <<'X'
import sys
text, hits = open(sys.argv[2]).read(), []
if 'BROKEN' in text: sys.exit(2)
if '0100aaaabbbb0000' in text: hits.append('f:1: game-12345678 0100aaaabbbb0000')
if 'Made Up Game' in text: hits.append('f:2: game-12345678 "Made Up Game"')
print('\n'.join(hits)); sys.exit(1 if hits else 0)
X
# expect WHAT posted|held TEXT: whether the comment with TEXT in its excerpt goes
expect() {
  rm -f "$T/posted"; echo "$3" > "$T/verdict"
  PATH=$T/bin:$PATH POSTED=$T/posted GH_TOKEN=none SCAN_TOOL=$T/scan.py bash "$here/ready-after-tests.sh" 7 "$T/tree" "$T/names" \
    --require "$T/verdict" '^OK$' > "$T/out" 2>&1
  local rc=$? got=held
  [ -e "$T/posted" ] && got=posted
  if [ $rc -eq 1 ] && [ $got = "$2" ]; then echo "ok   $1"; else
    echo "FAIL $1: $got, exit $rc, not $2 and 1"; sed 's/^/     | /' "$T/out"; fails=$((fails + 1)); fi
}
expect "a comment that names nothing goes" posted "a test failed"
expect "one with a title ID goes" posted "Switch 0100aaaabbbb0000 failed"
expect "one with a game's name is held back" held "Made Up Game failed"
expect "one with both is held back" held "0100aaaabbbb0000, Made Up Game failed"
expect "one the scan could not read is held back" held "BROKEN"
[ $fails -eq 0 ] && echo "test-ready-after-tests: all ok" || { echo "test-ready-after-tests: FAILED"; exit 1; }
