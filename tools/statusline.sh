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
#   STATUSLINE_LOCK       the machine lock (default lock.sh beside this script): its `line`, when it answers in
#                         STATUSLINE_LOCK_WAIT seconds (default 1)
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

# Find enclosing claude or agy process once (pure bash /proc walk)
pid=$PPID pcomm="" pkey="" pval=0
while [[ $pid =~ ^[0-9]+$ && $pid -gt 1 ]]; do
    read -r pcomm <"/proc/$pid/comm" 2>/dev/null || { pid=0; break; }
    if [[ $pcomm == claude || $pcomm == agy ]]; then
        pkey=${pcomm}_pid
        pval=$pid
        break
    fi
    read -r stat <"/proc/$pid/stat" 2>/dev/null || { pid=0; break; }
    rest=${stat##*) }
    read -r _ pid _ <<<"$rest"
done

# Single jq invocation validates JSON, builds saved payloads and formats both single and detail lines
c0="" cb="" cm=""
if [ "${STATUSLINE_COLOR:-0}" = 1 ]; then c0=$'\e[0m' cb=$'\e[1m' cm=$'\e[35m'; fi

jq_out=$(printf '%s' "$input" | jq -r \
  --arg pkey "$pkey" \
  --argjson pval "$pval" \
  --arg week "${STATUSLINE_WEEK:-0}" \
  --arg color "${STATUSLINE_COLOR:-0}" \
  --arg c0 "$c0" '
  def dur:
    (. // 0) / 1000 | floor
    | if . >= 3600 then "\(. / 3600 | floor)h\(. % 3600 / 60 | floor)m"
      else "\(. / 60 | floor)m\(. % 60)s" end;
  def fmt_reset:
    if . == null or . <= 0 then ""
    elif . >= 86400 then "\(. / 86400 | floor)d\((. % 86400) / 3600 | floor)h"
    elif . >= 3600 then "\(. / 3600 | floor)h\((. % 3600) / 60 | floor)m"
    else "\(. / 60 | floor)m" end;
  def agy_quota_single:
    (.quota // {}) | to_entries
    | map(select(.value.remaining_fraction != null)
          | "rem " + ((.value.remaining_fraction * 100) | round | tostring) + "%"
            + ((.value.reset_in_seconds | fmt_reset) | if . == "" then "" else "(\(.))" end))
    | join(" | ");
  def agy_quotas_detail:
    (.quota // {}) | to_entries
    | map(select(.value.remaining_fraction != null)
          | "rem " + ((.value.remaining_fraction * 100) | round | tostring) + "%"
            + ((.value.reset_in_seconds | fmt_reset) | if . == "" then "" else " (\(.))" end))
    | .[];
  def ctx_color($p):
    if $color != "1" then ""
    elif $p >= 75 then "\u001b[31m"
    elif $p >= 50 then "\u001b[33m"
    else "\u001b[32m" end;

  (if $pkey != "" then . + {($pkey): $pval} else . end) as $saved
  | (.product == "antigravity") as $agy
  | (.session_id // .conversation_id // "") as $sid
  | (.workspace.current_dir // .cwd // "") as $cwd
  | (.model.display_name // "?") as $model
  | (.context_window.used_percentage // null) as $cp
  | ($cp | if . == null then null else round end) as $cr
  | ($cr | if . == null then 0 elif . > 100 then 10 elif . < 0 then 0 else (. / 10 | floor) end) as $bars
  | (if $cp == null then $model else "\($model) | ctx \($cr)%" end) as $m
  | (.rate_limits.five_hour // null) as $h
  | (.rate_limits.seven_day // null) as $d
  | (if (.quota | type == "object" and length > 0) then
       (agy_quota_single) as $q | if $q == "" then "\($m) | quota: no data" else "\($m) | \($q)" end
     elif $h == null and $d == null then "\($m) | quota: no data"
     elif $h == null then "\($m) | 7d \($d.used_percentage // "?" | tostring)%"
     else "\($m) | 5h \($h.used_percentage // "?" | tostring)%"
          + (if $d == null then "" else " | 7d \($d.used_percentage // "?" | tostring)%" end)
     end) as $single
  | ([ (if $cr == null then "ctx ?" else
          ctx_color($cp // 0) + "[" + ("#" * $bars) + ("-" * (10 - $bars)) + "] \($cr)%" + $c0 end),
       (if .cost.total_duration_ms != null then (.cost.total_duration_ms | dur) else empty end),
       ((.cost.total_cost_usd // .cost.total_usd) | if . == null then empty else "$\(. * 100 | round / 100)" end),
       (if .cost.total_lines_added != null or .cost.total_lines_removed != null
        then "+\(.cost.total_lines_added // 0) -\(.cost.total_lines_removed // 0)" else empty end),
       (.rate_limits.five_hour.used_percentage // 0 | if . > 0 then "5h \(.)%" else empty end),
       (if $week == "1" and .rate_limits.seven_day.used_percentage != null then "7d \(.rate_limits.seven_day.used_percentage)%"
        else empty end),
       (if (.quota | type == "object" and length > 0) then agy_quotas_detail else empty end),
       (if (.task_count // 0) > 0 then "\(.task_count) \(if .task_count == 1 then "task" else "tasks" end)" else empty end)
     ] | join(" | ")) as $detail
  | ({
       updated: (now | floor),
       session_id: (.session_id // .conversation_id),
       model: .model.display_name,
       rate_limits,
       quota,
       context_used_percentage: .context_window.used_percentage,
       cost_usd: (.cost.total_cost_usd // .cost.total_usd),
       duration_ms: .cost.total_duration_ms
     } | tojson) as $usage_json
  | [ (if $agy then "1" else "0" end), $sid, $cwd, $model, $single, $detail, ($saved | tojson), $usage_json ]
  | join("\n")
' 2>/dev/null) || jq_out=""

if [ -n "$jq_out" ]; then
    {
        IFS= read -r is_agy
        IFS= read -r session
        IFS= read -r cwd
        IFS= read -r model
        IFS= read -r line
        IFS= read -r detail
        IFS= read -r saved_json
        IFS= read -r usage_json
    } <<<"$jq_out"

    if [ "$is_agy" = 1 ]; then
        dir=${STATUSLINE_DIR:-$HOME/.gemini/antigravity-cli/usage}
        usage=${STATUSLINE_USAGE:-$state/agy/usage.json}
    else
        dir=${STATUSLINE_DIR:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/usage}
        usage=${STATUSLINE_USAGE:-$state/claude/usage.json}
    fi
    mkdir -p "$dir" "$(dirname "$usage")"
    printf '%s' "$saved_json" >"$dir/statusline.json.tmp" && mv "$dir/statusline.json.tmp" "$dir/statusline.json"
    if [[ $session =~ ^[A-Za-z0-9_-]+$ ]]; then
        printf '%s' "$saved_json" >"$dir/statusline-$session.json.tmp" && mv "$dir/statusline-$session.json.tmp" "$dir/statusline-$session.json"
    fi
    find "$dir" -maxdepth 1 -type f -name 'statusline-*.json' -mtime +7 -delete 2>/dev/null
    printf '%s' "$usage_json" >"$usage.tmp" && mv "$usage.tmp" "$usage"
else
    line="statusline: invalid json"
    detail="" model="?" cwd=""
fi

now=$(printf '%(%s)T' -1)
fresh() { # FILE MAX_AGE_SECONDS
    [ -s "$1" ] || return 1
    local mt
    mt=$(stat -c %Y "$1" 2>/dev/null) || return 1
    (( now - mt < $2 ))
}

more=""
progress=${STATUSLINE_PROGRESS:-$state/claude-progress/line}
if fresh "$progress" 21600; then
    more="$more | $(head -c 120 "$progress" | tr -d '\n')"
fi
if [ -n "${STATUSLINE_BUILD_OUT:-}" ] && [ -d "$STATUSLINE_BUILD_OUT" ]; then
    for f in $(find "$STATUSLINE_BUILD_OUT" -mindepth 3 -maxdepth 3 -name build.log -mmin -1 2>/dev/null | head -4); do
        b=$(basename "$(dirname "$(dirname "$f")")" | cut -c1-16)
        p=$(tail -c 6000 "$f" | grep -aoE '^\[[0-9]+/[0-9]+\]|^ *[0-9]+/[0-9]+ Test' | tail -1 | grep -oE '[0-9]+/[0-9]+')
        [ -n "$p" ] && [ "${p#*/}" -gt 0 ] && more="$more | $b $p ($((${p%/*} * 100 / ${p#*/}))%)"
    done
fi
lock=${STATUSLINE_LOCK:-$here/lock.sh}
if [ -x "$lock" ] && machine=$(timeout "${STATUSLINE_LOCK_WAIT:-1}" "$lock" line 2>/dev/null); then
    machine=$(printf '%s' "$machine" | tr '\r\n\t' '   ' | tr -s ' ')
    machine=${machine# }; machine=${machine% }
    machine=${machine:0:120}; machine=${machine% }
    [ -n "$machine" ] && more="$more | $machine"
fi
IFS=: read -r -a bots <<<"${STATUSLINE_BOT_LINE:-}"
for bot in "${bots[@]}"; do
    if [ -n "$bot" ] && fresh "$bot" 900; then
        mode=$(head -c 100 "$bot" | tr -d '\n')
        [ -n "$mode" ] && more="$more | $mode"
    fi
done

[ "${STATUSLINE_DETAIL:-0}" = 1 ] || { printf '%s\n' "$line$more"; exit 0; }
[ -n "$detail" ] || exit 0

where=""
if [ -n "$cwd" ] && [ -d "$cwd" ]; then
    where=$(basename "$cwd")
    branch=$(timeout 1 git -C "$cwd" symbolic-ref --short HEAD 2>/dev/null || timeout 1 git -C "$cwd" rev-parse --short HEAD 2>/dev/null) && {
        timeout 1 git -C "$cwd" diff --quiet 2>/dev/null && timeout 1 git -C "$cwd" diff --cached --quiet 2>/dev/null || branch="$branch*"
        where="$where $cm$branch$c0"
    }
fi
printf '%s\n' "$cb$model$c0${where:+ | $where}${STATUSLINE_ACCOUNT:+ | $STATUSLINE_ACCOUNT}"
printf '%s\n' "$detail$more"
