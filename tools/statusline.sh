#!/usr/bin/env bash
# statusline.sh: unified status line for Claude Code and Antigravity CLI (agy).
# Reads session state JSON from stdin, saves it for bots/tools, and prints 1 or 2 status lines
# with model, context usage, quota/rate limits, active tasks, builds, machine-lock status and bot lines.
#
#   STATUSLINE_DIR        where the JSON goes (default $CLAUDE_CONFIG_DIR/usage, or ~/.gemini/antigravity-cli/usage for agy)
#   STATUSLINE_PROGRESS   a one-line file an agent writes its task to (default ~/.local/state/claude-progress/line);
#                         shown while it is under 6 hours old
#   STATUSLINE_BUILD_OUT  a folder whose */*/build.log written in the last minute show their ninja [N/M] or ctest
#                         N/M Test as a percent (none by default)
#   STATUSLINE_LOCK       the machine lock (default lock.sh beside this script): its `line`, when it answers in 1 s
#   STATUSLINE_BOT_LINE   one-line files bots write their mode to, a colon between two; each shown while it is under
#                         15 minutes old
#   STATUSLINE_USAGE      a short JSON for bots that report usage (default ~/.local/state/{claude,agy}/usage.json)
#   STATUSLINE_DETAIL     1 for two lines: model, folder, git branch (* with tracked changes) and account label;
#                         then context bar, duration/cost/lines (when present), quota, tasks, builds, lock and bots
#   STATUSLINE_ACCOUNT    a label for the account, shown on the first detail line only; written to no file
#   STATUSLINE_WEEK       1 shows the 7-day quota on the detail lines too, after the 5-hour one
#   STATUSLINE_COLOR      1 colors the detail lines: model bold, branch magenta, context green/yellow/red
set -u
here=$(dirname "$(readlink -f "$0")")
state=${XDG_STATE_HOME:-}
[[ $state == /* ]] || state=$HOME/.local/state
input=$(cat)

is_agy=0
valid_json=0
if printf '%s' "$input" | jq -e . >/dev/null 2>&1; then
    valid_json=1
    [ "$(printf '%s' "$input" | jq -r '.product // empty')" = "antigravity" ] && is_agy=1
fi

if [ "$is_agy" = 1 ]; then
    dir=${STATUSLINE_DIR:-$HOME/.gemini/antigravity-cli/usage}
    usage=${STATUSLINE_USAGE:-$state/agy/usage.json}
else
    dir=${STATUSLINE_DIR:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/usage}
    usage=${STATUSLINE_USAGE:-$state/claude/usage.json}
fi
mkdir -p "$dir"

# Only valid JSON is saved, so a broken input never replaces the last good one
if [ "$valid_json" = 1 ]; then
    pid=$PPID
    pcomm=""
    while [[ $pid =~ ^[0-9]+$ && $pid -gt 1 ]]; do
        pcomm=$(cat "/proc/$pid/comm" 2>/dev/null) || { pid=0; break; }
        [[ $pcomm == claude || $pcomm == agy ]] && break
        stat=$(cat "/proc/$pid/stat" 2>/dev/null) || { pid=0; break; }
        rest=${stat##*) }
        read -r _ pid _ <<<"$rest"
    done
    if [[ $pid =~ ^[0-9]+$ && $pid -gt 1 ]]; then
        pkey=claude_pid
        [ "$pcomm" = agy ] && pkey=agy_pid
        input=$(printf '%s' "$input" | jq -c --arg k "$pkey" --argjson p "$pid" '. + {($k): $p}')
    fi
    printf '%s' "$input" >"$dir/statusline.json.tmp" && mv "$dir/statusline.json.tmp" "$dir/statusline.json"
    session=$(printf '%s' "$input" | jq -r '.session_id // .conversation_id // empty')
    if [[ $session =~ ^[A-Za-z0-9_-]+$ ]]; then
        printf '%s' "$input" >"$dir/statusline-$session.json.tmp" && mv "$dir/statusline-$session.json.tmp" "$dir/statusline-$session.json"
    fi
    find "$dir" -maxdepth 1 -type f -name 'statusline-*.json' -mtime +7 -delete
    mkdir -p "$(dirname "$usage")" && printf '%s' "$input" | jq -c '{
        updated: (now | floor),
        session_id: (.session_id // .conversation_id),
        model: .model.display_name,
        rate_limits,
        quota,
        context_used_percentage: .context_window.used_percentage,
        cost_usd: (.cost.total_cost_usd // .cost.total_usd),
        duration_ms: .cost.total_duration_ms
    }' >"$usage.tmp" && mv "$usage.tmp" "$usage"
fi

line=$(printf '%s' "$input" | jq -r '
  def fmt_reset:
    if . == null or . <= 0 then ""
    elif . >= 86400 then "\(. / 86400 | floor)d\((. % 86400) / 3600 | floor)h"
    elif . >= 3600 then "\(. / 3600 | floor)h\((. % 3600) / 60 | floor)m"
    else "\(. / 60 | floor)m" end;
  def agy_quota:
    (.quota // {}) | to_entries
    | map(select(.value.remaining_fraction != null)
          | ((.value.remaining_fraction * 100) | round | tostring) + "%"
            + ((.value.reset_in_seconds | fmt_reset) | if . == "" then "" else "(\(.))" end)
            | "rem " + .)
    | join(" | ");
  (.model.display_name // "?") as $m0
  | (.context_window.used_percentage // null) as $cp
  | (if $cp == null then $m0 else "\($m0) | ctx \($cp | round)%" end) as $m
  | (.rate_limits.five_hour // null) as $h
  | (.rate_limits.seven_day // null) as $d
  | if (.quota | type == "object" and length > 0) then
      (agy_quota) as $q | if $q == "" then "\($m) | quota: no data" else "\($m) | \($q)" end
    elif $h == null and $d == null then "\($m) | quota: no data"
    elif $h == null then "\($m) | 7d \($d.used_percentage // "?" | tostring)%"
    else "\($m) | 5h \($h.used_percentage // "?" | tostring)%"
         + (if $d == null then "" else " | 7d \($d.used_percentage // "?" | tostring)%" end)
    end' 2>/dev/null) || line="statusline: invalid json"

more=""
progress=${STATUSLINE_PROGRESS:-$state/claude-progress/line}
[ -s "$progress" ] && [ -n "$(find "$progress" -mmin -360 2>/dev/null)" ] && more="$more | $(head -c 120 "$progress" | tr -d '\n')"
if [ -n "${STATUSLINE_BUILD_OUT:-}" ]; then
    for f in $(find "$STATUSLINE_BUILD_OUT" -mindepth 3 -maxdepth 3 -name build.log -mmin -1 2>/dev/null | head -4); do
        b=$(basename "$(dirname "$(dirname "$f")")" | cut -c1-16)
        p=$(tail -c 6000 "$f" | grep -aoE '^\[[0-9]+/[0-9]+\]|^ *[0-9]+/[0-9]+ Test' | tail -1 | grep -oE '[0-9]+/[0-9]+')
        [ -n "$p" ] && [ "${p#*/}" -gt 0 ] && more="$more | $b $p ($((${p%/*} * 100 / ${p#*/}))%)"
    done
fi
lock=${STATUSLINE_LOCK:-$here/lock.sh}
[ -x "$lock" ] && machine=$(timeout 1 "$lock" line 2>/dev/null) && [ -n "$machine" ] && more="$more | $machine"
IFS=: read -r -a bots <<<"${STATUSLINE_BOT_LINE:-}"
for bot in "${bots[@]}"; do
    [ -n "$bot" ] && [ -s "$bot" ] && [ -n "$(timeout 1 find "$bot" -mmin -15 2>/dev/null)" ] \
        && mode=$(timeout 1 head -c 100 "$bot" | tr -d '\n') && [ -n "$mode" ] && more="$more | $mode"
done
[ "${STATUSLINE_DETAIL:-0}" = 1 ] || { printf '%s\n' "$line$more"; exit 0; }

# Detail layout (2 lines):
# Line 1: model | folder git-branch[*] | account
# Line 2: context bar | duration | cost | +/-lines | quota/rate_limits | tasks | progress | builds | lock | bots
c0="" cb="" cm="" cc=""
if [ "${STATUSLINE_COLOR:-0}" = 1 ]; then c0=$'\e[0m' cb=$'\e[1m' cm=$'\e[35m'; fi
color_of() { # PERCENT: green under 50, yellow under 75, red from 75
    [ "${STATUSLINE_COLOR:-0}" = 1 ] || return 0
    awk -v p="$1" 'BEGIN { printf "%s", (p >= 75 ? "\033[31m" : p >= 50 ? "\033[33m" : "\033[32m") }'
}
cwd=$(printf '%s' "$input" | jq -r '.workspace.current_dir // .cwd // empty' 2>/dev/null)
where=""
if [ -n "$cwd" ] && [ -d "$cwd" ]; then
    where=$(basename "$cwd")
    branch=$(timeout 1 git -C "$cwd" symbolic-ref --short HEAD 2>/dev/null || timeout 1 git -C "$cwd" rev-parse --short HEAD 2>/dev/null) && {
        timeout 1 git -C "$cwd" diff --quiet 2>/dev/null && timeout 1 git -C "$cwd" diff --cached --quiet 2>/dev/null || branch="$branch*"
        where="$where $cm$branch$c0"
    }
fi
model=$(printf '%s' "$input" | jq -r '.model.display_name // "?"' 2>/dev/null)
printf '%s\n' "$cb$model$c0${where:+ | $where}${STATUSLINE_ACCOUNT:+ | $STATUSLINE_ACCOUNT}"
pct=$(printf '%s' "$input" | jq -r '.context_window.used_percentage // empty' 2>/dev/null)
cc=$(color_of "${pct:-0}")
detail=$(printf '%s' "$input" | jq -r --arg cc "$cc" --arg c0 "$c0" --arg week "${STATUSLINE_WEEK:-0}" '
  def dur: (. // 0) / 1000 | floor | if . >= 3600 then "\(. / 3600 | floor)h\(. % 3600 / 60 | floor)m"
           else "\(. / 60 | floor)m\(. % 60)s" end;
  def fmt_reset:
    if . == null or . <= 0 then ""
    elif . >= 86400 then "\(. / 86400 | floor)d\((. % 86400) / 3600 | floor)h"
    elif . >= 3600 then "\(. / 3600 | floor)h\((. % 3600) / 60 | floor)m"
    else "\(. / 60 | floor)m" end;
  def agy_quotas:
    (.quota // {}) | to_entries
    | map(select(.value.remaining_fraction != null)
          | "rem " + ((.value.remaining_fraction * 100) | round | tostring) + "%"
            + ((.value.reset_in_seconds | fmt_reset) | if . == "" then "" else " (\(.))" end))
    | .[];
  (.context_window.used_percentage // null) as $c
  | ($c | if . == null then null else round end) as $cr
  | ($cr | if . == null then 0 elif . > 100 then 10 elif . < 0 then 0 else (. / 10 | floor) end) as $bars
  | [ (if $cr == null then "ctx ?" else
         $cc + "[" + ("#" * $bars) + ("-" * (10 - $bars)) + "] \($cr)%" + $c0 end),
      (if .cost.total_duration_ms != null then (.cost.total_duration_ms | dur) else empty end),
      ((.cost.total_cost_usd // .cost.total_usd) | if . == null then empty else "$\(. * 100 | round / 100)" end),
      (if .cost.total_lines_added != null or .cost.total_lines_removed != null
       then "+\(.cost.total_lines_added // 0) -\(.cost.total_lines_removed // 0)" else empty end),
      (.rate_limits.five_hour.used_percentage // 0 | if . > 0 then "5h \(.)%" else empty end),
      (if $week == "1" and .rate_limits.seven_day.used_percentage != null then "7d \(.rate_limits.seven_day.used_percentage)%"
       else empty end),
      (if (.quota | type == "object" and length > 0) then agy_quotas else empty end),
      (if (.task_count // 0) > 0 then "\(.task_count) \(if .task_count == 1 then "task" else "tasks" end)" else empty end)
    ] | join(" | ")' 2>/dev/null) || exit 0
printf '%s\n' "$detail$more"
