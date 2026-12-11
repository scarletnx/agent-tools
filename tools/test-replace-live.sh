#!/bin/bash
# test-replace-live.sh: tools/replace-live.sh replaces by rename (a running reader keeps the old inode) and refuses a
# symlink on either side. A second or two.
set -u
HERE=$(cd "$(dirname "$0")" && pwd); T=$HERE/replace-live.sh; fails=0
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "     rc=$rc out: $out"; fails=$((fails + 1)); fi; }
run() { out=$(bash "$T" "$@" 2>&1); rc=$?; }
printf '#!/bin/bash\nsleep 2\necho old-tail\n' > "$tmp/tool.sh"; chmod 755 "$tmp/tool.sh"
bash "$tmp/tool.sh" > "$tmp/running.out" & pid=$!
sleep 0.3; ino=$(stat -c %i "$tmp/tool.sh")
printf '#!/bin/bash\necho new\n' > "$tmp/tool.sh.new"; chmod 600 "$tmp/tool.sh.new"
run "$tmp/tool.sh.new" "$tmp/tool.sh"
check "replaced by a rename: a new inode, TARGET's mode, the running one named" '[ $rc -eq 0 ] && [ "$(stat -c %i "$tmp/tool.sh")" != "$ino" ] && [ "$(stat -c %a "$tmp/tool.sh")" = 755 ] && grep -q "still running the old one to their end: pid $pid" <<<"$out"'
wait $pid
check "the instance that was running read its old file to the end" '[ "$(cat "$tmp/running.out")" = old-tail ]'
echo repo > "$tmp/repo-file"; ln -s "$tmp/repo-file" "$tmp/link"; echo x > "$tmp/x"
run "$tmp/x" "$tmp/link"; check "a symlink TARGET is refused, naming the file behind it, nothing written" '[ $rc -eq 2 ] && grep -qF "is a symlink to $tmp/repo-file" <<<"$out" && [ "$(cat "$tmp/repo-file")" = repo ]'
ln -s "$tmp/x" "$tmp/newlink"; run "$tmp/newlink" "$tmp/tool.sh"; check "a symlink NEW is refused" '[ $rc -eq 2 ] && grep -q "NEW .* is a symlink" <<<"$out"'
run "$tmp/none" "$tmp/tool.sh"; check "a NEW that is not there is refused, named" '[ $rc -eq 2 ] && grep -qF "$tmp/none is not a regular file" <<<"$out"'
run "$tmp/x"; check "one path is refused" '[ $rc -eq 2 ] && grep -q "two paths; got 1" <<<"$out"'
[ $fails -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
