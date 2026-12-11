#!/bin/bash
# replace-live.sh NEW TARGET: put NEW in TARGET's place by a rename, so every shell still running TARGET keeps reading
# the old file (memory edit-running-scripts-by-rename: bash reads a script as it runs, and a rewrite in place broke a
# running lock.sh on 2026-11-12, then again through a symlink on 2026-12-05). Refused, with both paths: TARGET a symlink
# (the file behind it is a repository's: change it on a branch there), NEW a symlink, NEW not a regular file, NEW on
# another filesystem than TARGET (mv would copy, not rename). TARGET's mode goes to NEW first. Says the processes still
# running the old TARGET (they keep it to their end). Exit 0 replaced, 2 refused. Gate test: tools/test-replace-live.sh.
set -u
die() { echo "replace-live: $*" >&2; exit 2; }
case "${1:-}" in -h|--help) sed -n '2,/^set -u/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;; esac
[ $# = 2 ] || die "NEW and TARGET, two paths; got $#: $*"
new=$1 target=$2
[ -L "$target" ] && die "TARGET $target is a symlink to $(readlink -f "$target"): that file is a repository's; change it on a branch there, then move the checkout"
[ -L "$new" ] && die "NEW $new is a symlink to $(readlink -f "$new"): give the new file itself"
[ -f "$new" ] || die "NEW $new is not a regular file"
[ -f "$target" ] || die "TARGET $target is not a regular file (nothing to replace)"
[ "$(stat -c %d "$new")" = "$(stat -c %d "$(dirname "$target")")" ] ||
    die "NEW $new is on another filesystem than TARGET $target: mv would copy it in place; write NEW beside TARGET"
chmod --reference="$target" "$new" || die "could not give $new the mode of $target"
abs=$(readlink -f "$target")
users=$(ps -eo pid=,args= | awk -v t="$abs" -v b="$target" -v me="$$" '$1 != me { for (i = 2; i <= NF; i++) if ($i == t || $i == b) { print $1; break } }' | tr '\n' ' ')
mv -f "$new" "$target" || die "mv $new over $target failed"
echo "replace-live: $target replaced${users:+; still running the old one to their end: pid $users}"
