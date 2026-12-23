#!/bin/bash
# ready-after-tests.sh PR TREE NAMES [--wait FILE PATTERN]... [--body FILE] [--repo OWNER/REPO]
#
# Marks a draft PR Ready for review once its build and its tests are done and green (DraVee, 09/12: "make the script
# to mark it ready automatically after build and tests done"), for a repo with no CI (xspe): what the CI would do,
# run here.
#
#   PR       the PR's number
#   TREE     its build tree (configured): `ninja` builds it whole, under machine-lock's build lock
#   NAMES    a file of ctest test names, one a line: the tests that decide (they must all pass); a name the tree
#            does not have is an error, never a pass
#   --wait FILE PATTERN   before anything, wait until FILE has a line matching PATTERN (grep -E): a run on a device,
#            another test round. Repeatable
#   --require FILE PATTERN  after the waits, FILE must hold PATTERN (grep -E), else not ready: a device run's verdict
#            file that says OK or why not. Repeatable
#   --body FILE  the PR's new body, set before it goes Ready (gh pr edit --body-file)
#   --repo   default scarletnx/xspe
#
# Each step's log and the verdict go to ready-PR.log beside NAMES. On any failure it says which, leaves the PR a
# draft and comments on the PR what failed and where (DraVee, 09/12: so whoever picks it up, Phee or gidoneon, can
# fix it), the comment scanned for game names first (tools/game-tag.py); it never marks Ready on a partial run. The PR must be open and a draft when it starts, and still open at the
# end (checked before the write).
set -u
die() { echo "ready-after-tests: $*" >&2; exit 2; }
[ $# -ge 3 ] || die "usage: ready-after-tests.sh PR TREE NAMES [--wait FILE PATTERN]... [--body FILE] [--repo R]"
pr=$1 tree=$2 names=$3; shift 3
repo=scarletnx/xspe body= waits=() requires=()
while [ $# -gt 0 ]; do
  case $1 in
    --wait) [ $# -ge 3 ] || die "--wait needs FILE and PATTERN"; waits+=("$2" "$3"); shift 3 ;;
    --require) [ $# -ge 3 ] || die "--require needs FILE and PATTERN"; requires+=("$2" "$3"); shift 3 ;;
    --body) [ $# -ge 2 ] || die "--body needs FILE"; body=$2; shift 2 ;;
    --repo) [ $# -ge 2 ] || die "--repo needs OWNER/REPO"; repo=$2; shift 2 ;;
    *) die "unknown option $1 (the options: --wait FILE PATTERN, --require FILE PATTERN, --body FILE, --repo OWNER/REPO)" ;;
  esac
done
[[ $pr =~ ^[0-9]+$ ]] || die "PR is a number, not $pr"
[ -f "$tree/build.ninja" ] || die "$tree is no configured build tree (no build.ninja)"
[ -s "$names" ] || die "$names is empty or missing: the tests that decide"
[ -z "$body" ] || [ -s "$body" ] || die "--body $body is empty or missing"
log=$(dirname "$(readlink -f "$names")")/ready-$pr.log
say() { echo "$(date +%T) $*" | tee -a "$log"; }
SCAN=${SCAN_TOOL:-/home/dravee/WorkDir/ScarletNX/tools/game-tag.py}
# not ready: said, and commented on the PR with what failed (WHY) and an excerpt (the file DETAIL's last lines)
notready() {
  local why=$1 detail=${2:-} c rc
  say "NOT READY: $why"
  c=$log.comment
  {
    echo "From Aogo (automatic, tools/ready-after-tests.sh):"
    echo
    echo "Not marked ready: $why."
    if [ -n "$detail" ] && [ -s "$detail" ]; then
      echo
      echo "<details><summary>The last lines of $(basename "$detail")</summary>"
      echo
      echo '```'
      tail -40 "$detail" | sed -E 's#/home/[^ ]*/##g' | cut -c1-200
      echo '```'
      echo "</details>"
    fi
    echo
    echo "For whoever picks this up (Phee, gidoneon): the logs are on DraVee's machine, $(basename "$log")*."
  } > "$c"
  python3 "$SCAN" scan "$c" > "$log.scan" 2>&1; rc=$?
  # exit 1 is a finding: a name stands in quotes at its line's end, a title ID bare, which may go out
  if [ $rc -eq 0 ] || { [ $rc -eq 1 ] && ! grep -q '"$' "$log.scan"; }; then
    gh pr comment "$pr" --repo "$repo" --body-file "$c" > /dev/null && say "commented on #$pr" \
      || say "the comment on #$pr failed"
  else
    say "the comment on #$pr names a game, or the scan failed (game-tag.py scan: exit $rc, $log.scan): not posted"
  fi
  exit 1
}
# gh needs the desktop session's D-Bus for its keyring login (CLAUDE.md, "The machine")
if [ -z "${GH_TOKEN:-}" ] && pgrep -n plasmashell > /dev/null; then
  export DBUS_SESSION_BUS_ADDRESS=$(tr '\0' '\n' < /proc/$(pgrep -n plasmashell)/environ | grep ^DBUS_SESSION_BUS_ADDRESS= | cut -d= -f2-)
fi
state() { gh pr view "$pr" --repo "$repo" --json state,isDraft --jq '"\(.state) \(.isDraft)"'; }
s=$(state) || die "cannot read PR #$pr of $repo"
[ "$s" = "OPEN true" ] || die "PR #$pr is '$s', not an open draft"
say "PR #$pr: waiting on $(( ${#waits[@]} / 2 )) file(s), then build $tree and $(wc -l < "$names") test(s)"
i=0
while [ $i -lt ${#waits[@]} ]; do
  f=${waits[$i]} p=${waits[$((i+1))]}
  until [ -f "$f" ] && grep -q -E "$p" "$f"; do sleep 30; done
  say "ready: $f has /$p/"
  i=$((i+2))
done
i=0
while [ $i -lt ${#requires[@]} ]; do
  f=${requires[$i]} p=${requires[$((i+1))]}
  [ -f "$f" ] && grep -q -E "$p" "$f" || notready "$(basename "$f") does not say /$p/: $(head -3 "$f" 2>/dev/null | tr '\n' ' ' | cut -c1-300)" "$f"
  i=$((i+2))
done
LOCK_LABEL="ready-after-tests: #$pr's build" LOCK_PRIORITY=high bash ~/.claude/skills/machine-lock/lock.sh build \
  env -u DISPLAY -u WAYLAND_DISPLAY ninja -C "$tree" > "$log.build" 2>&1
rc=$?
[ $rc -eq 0 ] || notready "the build of $(basename "$tree") failed (exit $rc)" "$log.build"
re="^($(paste -sd'|' "$names"))\$"
have=$(cd "$tree" && ctest -N -R "$re" | grep -c 'Test *#')
want=$(grep -c . "$names")
[ "$have" -eq "$want" ] || notready "the tree has $have of the $want tests named in $(basename "$names")"
LOCK_LABEL="ready-after-tests: #$pr's tests" LOCK_PRIORITY=high bash ~/.claude/skills/machine-lock/lock.sh build \
  bash -c "cd '$tree' && env -u DISPLAY -u WAYLAND_DISPLAY ctest -R '$re' -j6 --timeout 1800" > "$log.ctest" 2>&1
fails=$(grep -E '\*\*\*Failed|\*\*\*Timeout|Not Run|\*\*\*Exception' "$log.ctest" | sed -E 's/.*Test +#[0-9]+: //' | awk '{print $1}')
passed=$(grep -c ' Passed ' "$log.ctest")
if [ -n "$fails" ] || [ "$passed" -ne "$want" ]; then
  notready "$passed of $want tests passed; failed: $(echo $fails)" "$log.ctest"
fi
say "all $want passed"
s=$(state) || die "cannot read PR #$pr again"
[ "$s" = "OPEN true" ] || { say "NOT READY: PR #$pr is now '$s' (no comment)"; exit 1; }
title=$(gh pr view "$pr" --repo "$repo" --json title --jq .title)
new=$(echo "$title" | sed -E 's/^\[wip\] *//')
args=()
[ "$new" = "$title" ] || args+=(--title "$new")
[ -z "$body" ] || args+=(--body-file "$body")
[ ${#args[@]} -eq 0 ] || gh pr edit "$pr" --repo "$repo" "${args[@]}" > /dev/null || notready "gh pr edit failed (tests all passed)"
gh pr ready "$pr" --repo "$repo" > /dev/null || notready "gh pr ready failed (tests all passed)"
say "READY: PR #$pr out of draft (title: $new)"
