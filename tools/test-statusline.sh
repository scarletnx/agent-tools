#!/bin/bash
# Gate test of statusline.sh: the line from a sample of Claude Code's JSON, the JSON saved (the last one and one per
# session), a broken input saved nowhere, the progress line while fresh and not once stale, a build's percent, the
# lock's line and a bot's mode line. No network, no Claude Code, about a second.
set -u
H=$(dirname "$(readlink -f "$0")")
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }
printf '#!/bin/sh\necho "cpu free | gpu free"\n' >"$T/lock"; chmod +x "$T/lock"
run() { STATUSLINE_DIR=$T/usage STATUSLINE_USAGE=$T/state/usage.json STATUSLINE_PROGRESS=$T/progress STATUSLINE_LOCK=${LOCK:-$T/nolock} STATUSLINE_BUILD_OUT=$T/out \
    STATUSLINE_BOT_LINE=${BOTS:-$T/bot} bash "$H/statusline.sh"; }
json='{"session_id":"s1","model":{"display_name":"Opus"},"context_window":{"used_percentage":12},"rate_limits":{"five_hour":{"used_percentage":30},"seven_day":{"used_percentage":50}}}'
out=$(printf '%s' "$json" | run)
check "the model, the context and both quotas" '[ "$out" = "Opus | ctx 12% | 5h 30% | 7d 50%" ]'
check "the JSON saved as the last one and as its session's" '[ "$(jq -r .session_id "$T/usage/statusline.json")" = s1 ] && [ -s "$T/usage/statusline-s1.json" ]'
out=$(printf '%s' '{"model":{"display_name":"Opus"}}' | run)
check "no rate limits yet: says so" '[ "$out" = "Opus | quota: no data" ]'
out=$(printf '%s' '{"model":{"display_name":"Opus"},"rate_limits":{"seven_day":{"used_percentage":7}}}' | run)
check "only the 7-day quota" '[ "$out" = "Opus | 7d 7%" ]'
printf '%s' "$json" | run >/dev/null
out=$(printf 'not json' | run)
check "a broken input: said, and the last good JSON kept" '[ "$out" = "statusline: invalid json" ] && [ "$(jq -r .session_id "$T/usage/statusline.json")" = s1 ]'
echo "porting the status line" >"$T/progress"
out=$(printf '%s' "$json" | run)
check "a fresh progress line is shown" '[[ $out == *"| porting the status line" ]]'
touch -d '7 hours ago' "$T/progress"
out=$(printf '%s' "$json" | run)
check "a progress line over 6 hours old is not" '[[ $out != *porting* ]]'
mkdir -p "$T/out/main/abc"; printf '[12/48] Building C object x.o\n' >"$T/out/main/abc/build.log"
out=$(printf '%s' "$json" | run)
check "a build running shows its step as a percent" '[[ $out == *"| main 12/48 (25%)"* ]]'
out=$(printf '%s' "$json" | LOCK=$T/lock run)
check "the lock's line" '[[ $out == *"| cpu free | gpu free"* ]]'
echo "home" >"$T/bot"
out=$(printf '%s' "$json" | run)
check "a fresh bot line is shown" '[[ $out == *"| home" ]]'
touch -d '20 minutes ago' "$T/bot"
out=$(printf '%s' "$json" | run)
check "a bot line over 15 minutes old is not" '[[ $out != *"| home"* ]]'
echo "phee: home" >"$T/bot2"; echo "home" >"$T/bot"
out=$(printf '%s' "$json" | BOTS=$T/bot:$T/bot2 run)
check "two bot lines, a colon between them, both shown" '[[ $out == *"| home | phee: home" ]]'
check "the short usage.json for bots: its fields, no account" '[ "$(jq -r "[.session_id, .model, .context_used_percentage, .rate_limits.five_hour.used_percentage] | join(\",\")" "$T/state/usage.json")" = "s1,Opus,12,30" ] && jq -e "has(\"updated\") and has(\"cost_usd\") and has(\"duration_ms\")" "$T/state/usage.json" >/dev/null'
check "usage.json's updated is epoch seconds, a number" '[ "$(jq -r ".updated | type" "$T/state/usage.json")" = number ]'
touch -d '20 minutes ago' "$T/out/main/abc/build.log" "$T/bot" "$T/bot2"
git init -q -b main "$T/repo" && echo x >"$T/repo/f" && git -C "$T/repo" add f \
    && git -C "$T/repo" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q -m t && echo new >"$T/repo/untracked"
dj='{"session_id":"s2","model":{"display_name":"Opus"},"context_window":{"used_percentage":34},"workspace":{"current_dir":"'"$T"'/repo"},"cost":{"total_cost_usd":0.4213,"total_duration_ms":65000,"total_lines_added":10,"total_lines_removed":2},"rate_limits":{"five_hour":{"used_percentage":0}}}'
out=$(printf '%s' "$dj" | STATUSLINE_DETAIL=1 STATUSLINE_ACCOUNT=acct-label-x run)
check "detail line 1: the model, the folder, the branch (an untracked file is no change), the account" '[ "$(sed -n 1p <<<"$out")" = "Opus | repo main | acct-label-x" ]'
check "detail line 2: the context bar once, time, cost, lines, no 5h at 0" '[ "$(sed -n 2p <<<"$out")" = "[###-------] 34% | 1m5s | \$0.42 | +10 -2" ]'
echo y >>"$T/repo/f"
out=$(printf '%s' "$dj" | STATUSLINE_DETAIL=1 run)
check "a tracked change marks the branch" '[ "$(sed -n 1p <<<"$out")" = "Opus | repo main*" ]'
check "the account label is in no saved file" '! grep -rq acct-label-x "$T/usage" "$T/state"'
hot=$(jq -c '.context_window.used_percentage = 80 | .rate_limits.five_hour.used_percentage = 9 | .cost.total_duration_ms = 5400000' <<<"$dj")
out=$(printf '%s' "$hot" | STATUSLINE_DETAIL=1 STATUSLINE_COLOR=1 LOCK=$T/lock run)
check "colors: the context red from 75%, the 5h quota above 0, 1h30m, the lock after them" '[[ $(sed -n 2p <<<"$out") == $(printf "\e[31m")"[########--] 80%"$(printf "\e[0m")" | 1h30m | "*"| 5h 9% | cpu free | gpu free" ]]'
wk=$(jq -c '.rate_limits = {"five_hour":{"used_percentage":9},"seven_day":{"used_percentage":41}}' <<<"$dj")
out=$(printf '%s' "$wk" | STATUSLINE_DETAIL=1 STATUSLINE_WEEK=1 run)
check "STATUSLINE_WEEK=1: the 7-day quota after the 5-hour one" '[[ $(sed -n 2p <<<"$out") == *"| 5h 9% | 7d 41%" ]]'
out=$(printf '%s' "$wk" | STATUSLINE_DETAIL=1 run)
check "without it, no 7-day quota on the detail lines" '[[ $(sed -n 2p <<<"$out") != *"7d"* ]]'
out=$(printf '%s' "$dj" | run)
check "no detail lines unless asked" '[ "$(wc -l <<<"$out")" = 1 ]'
agy='{"product":"antigravity","session_id":"conv-1","model":{"display_name":"Gemini 4 Neon (High)"},"workspace":{"current_dir":"'"$T"'/repo"},"context_window":{"used_percentage":14.24},"cost":{"total_usd":0.4213},"quota":{"gemini-weekly":{"remaining_fraction":0.9378,"reset_in_seconds":560580}},"task_count":2}'
out=$(printf '%s' "$agy" | run)
check "agy single line: model, rounded ctx and remaining quota with reset" '[ "$out" = "Gemini 4 Neon (High) | ctx 14% | rem 94%(6d11h)" ]'
out=$(printf '%s' "$agy" | STATUSLINE_DETAIL=1 LOCK=$T/lock run)
check "agy detail line 1: model, repo and dirty branch" '[ "$(sed -n 1p <<<"$out")" = "Gemini 4 Neon (High) | repo main*" ]'
check "agy detail line 2: context bar, cost, quota, tasks, lock (no fake 0m0s/+0 -0)" '[ "$(sed -n 2p <<<"$out")" = "[#---------] 14% | \$0.42 | rem 94% (6d11h) | 2 tasks | cpu free | gpu free" ]'
check "agy usage.json saves cost_usd from total_usd and quota" '[ "$(jq -r "[.session_id, .cost_usd, .quota.\"gemini-weekly\".remaining_fraction] | join(\",\")" "$T/state/usage.json")" = "conv-1,0.4213,0.9378" ]'
printf '#!/bin/sh\nprintf "cpu bash -c\\r\\nline2\\nline3   extra\\nline4 | gpu free\\n"\n' >"$T/mlock"; chmod +x "$T/mlock"
out=$(printf '%s' "$agy" | STATUSLINE_DETAIL=1 LOCK=$T/mlock run)
check "multiline lock line stays 2 detail lines with collapsed whitespace" '[ "$(wc -l <<<"$out")" = 2 ] && [[ $(sed -n 2p <<<"$out") == *"| cpu bash -c line2 line3 extra line4 | gpu free" ]]'
printf '#!/bin/sh\nprintf "cpu %0150d | gpu free\\n" 0\n' >"$T/longlock"; chmod +x "$T/longlock"
out=$(printf '%s' "$json" | LOCK=$T/longlock run)
seg=${out#*"| 7d 50% | "}
check "overlong lock line is truncated cleanly to 120 chars on one line" '[ "$(wc -l <<<"$out")" = 1 ] && [ "${#seg}" = 120 ] && [[ $seg == "cpu 0"* ]]'
[ $fail = 0 ] && echo "statusline: passed"
exit $fail
