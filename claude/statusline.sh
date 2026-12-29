#!/usr/bin/env bash
# Claude Code status line
#   Line 1: model · effort │ folder │ branch +staged ~modified │ PR
#   Line 2: context bar │ 5h / 7d / fable usage │ session cost │ elapsed │ lines ±
#   Line 3: running background tasks, only while there are any
# Requires: jq, git (optional)

input=$(cat)

if ! command -v jq >/dev/null 2>&1; then
  echo "statusline: install jq (brew install jq / apt install jq)"; exit 0
fi

# Save plan usage per seat for scripts (read with `claude-usage`).
# Seat = config dir name without the dot: claude (Growth), claude-trainn (Trainn).
{
  seat=$(basename "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"); seat=${seat#.}
  cache_dir="$HOME/.cache/claude-usage"
  mkdir -p "$cache_dir"
  cache="$cache_dir/$seat.json"
  jq -c --arg seat "$seat" \
    'select(.rate_limits != null)
     | {seat: $seat, updated_at: (now | floor), rate_limits}' \
    <<< "$input" > "$cache.tmp" \
    && [ -s "$cache.tmp" ] && mv -f "$cache.tmp" "$cache"
  rm -f "$cache.tmp"

  # Fable's weekly limit is not in the status line input: refresh it from the
  # usage service (claude-usage --live) in the background, at most every 120 s.
  live="$cache_dir/$seat.live.json"
  stamp="$cache_dir/$seat.live.stamp"
  stamp_age=$(( $(date +%s) - $(stat -c %Y "$stamp" 2>/dev/null || stat -f %m "$stamp" 2>/dev/null || echo 0) ))
  if [ "$stamp_age" -gt 120 ] && [ -x "$HOME/.local/bin/claude-usage" ]; then
    touch "$stamp"
    (
      "$HOME/.local/bin/claude-usage" --live "$seat" > "$live.tmp" \
        && jq -e '.[0].limits' "$live.tmp" >/dev/null && mv -f "$live.tmp" "$live"
      rm -f "$live.tmp"
    ) </dev/null >/dev/null 2>&1 &
    disown 2>/dev/null
  fi
} 2>/dev/null

# Fable weekly usage (%) from the last live reading, if under 15 min old.
FABLE=""
live_file="$HOME/.cache/claude-usage/$(basename "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" | sed 's/^\.//').live.json"
if [ -f "$live_file" ]; then
  live_age=$(( $(date +%s) - $(stat -c %Y "$live_file" 2>/dev/null || stat -f %m "$live_file" 2>/dev/null || echo 0) ))
  [ "$live_age" -le 900 ] && FABLE=$(jq -r '.[0].limits[]? | select(.name == "fable") | .used | floor' "$live_file" 2>/dev/null)
fi

# ---- Parse everything with a single jq call (fast) ----------------------
SEP=$'\x1f'
IFS="$SEP" read -r MODEL EFFORT DIR SESSION PCT COST DUR ADDED REMOVED FIVE_H WEEK PR_NUM PR_STATE <<< "$(
  jq -r '
    def pct: if . == null then "" else (floor | tostring) end;
    [
      (.model.display_name // "Claude"),
      (.effort.level // ""),
      (.workspace.current_dir // .cwd // ""),
      (.session_id // "default"),
      (.context_window.used_percentage // 0 | floor | tostring),
      (.cost.total_cost_usd // 0 | tostring),
      (.cost.total_duration_ms // 0 | tostring),
      (.cost.total_lines_added // 0 | tostring),
      (.cost.total_lines_removed // 0 | tostring),
      (.rate_limits.five_hour.used_percentage | pct),
      (.rate_limits.seven_day.used_percentage | pct),
      (.pr.number // "" | tostring),
      (.pr.review_state // "")
    ] | join("\u001f")' <<< "$input"
)"
PCT=${PCT:-0}; COST=${COST:-0}; DUR=${DUR:-0}; ADDED=${ADDED:-0}; REMOVED=${REMOVED:-0}
[ -z "$DIR" ] && DIR=$PWD

# ---- Colors --------------------------------------------------------------
R=$'\033[0m'; DIM=$'\033[2m'; BOLD=$'\033[1m'
RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'
BLU=$'\033[34m'; MAG=$'\033[35m'; CYN=$'\033[36m'
SEPR="${DIM} │ ${R}"

color_for() {  # green < 70 ≤ yellow < 90 ≤ red
  if   [ "$1" -ge 90 ]; then printf '%s' "$RED"
  elif [ "$1" -ge 70 ]; then printf '%s' "$YEL"
  else                       printf '%s' "$GRN"; fi
}

# ---- Git info (cached 5s per session so big repos stay snappy) -----------
CACHE="/tmp/claude-statusline-git-${SESSION}"
now=$(date +%s)
mtime=$(stat -c %Y "$CACHE" 2>/dev/null || stat -f %m "$CACHE" 2>/dev/null || echo 0)
if [ $((now - mtime)) -gt 5 ]; then
  if git -C "$DIR" rev-parse --git-dir >/dev/null 2>&1; then
    b=$(git -C "$DIR" branch --show-current 2>/dev/null)
    [ -z "$b" ] && b="@$(git -C "$DIR" rev-parse --short HEAD 2>/dev/null)"
    s=$(git -C "$DIR" diff --cached --numstat 2>/dev/null | wc -l | tr -d ' ')
    m=$(git -C "$DIR" diff --numstat 2>/dev/null | wc -l | tr -d ' ')
    printf '%s|%s|%s' "$b" "$s" "$m" > "$CACHE"
  else
    printf '||' > "$CACHE"
  fi
fi
IFS='|' read -r BRANCH STAGED MODIFIED < "$CACHE"

# ---- Line 1 --------------------------------------------------------------
L1="${BOLD}${CYN}${MODEL}${R}"
[ -n "$EFFORT" ] && L1+="${DIM} · ${EFFORT}${R}"
L1+="${SEPR}${BLU}📁 ${DIR##*/}${R}"

if [ -n "$BRANCH" ]; then
  L1+="${SEPR}${MAG}🌿 ${BRANCH}${R}"
  [ "${STAGED:-0}" -gt 0 ]   && L1+=" ${GRN}+${STAGED}${R}"
  [ "${MODIFIED:-0}" -gt 0 ] && L1+=" ${YEL}~${MODIFIED}${R}"
fi

if [ -n "$PR_NUM" ]; then
  case "$PR_STATE" in
    approved)          pc="$GRN" ;;
    changes_requested) pc="$RED" ;;
    draft)             pc="$DIM" ;;
    *)                 pc="$YEL" ;;
  esac
  L1+="${SEPR}${pc}PR #${PR_NUM}${PR_STATE:+ ${PR_STATE//_/ }}${R}"
fi

# ---- Line 2 --------------------------------------------------------------
PCT=${PCT:-0}
filled=$((PCT / 20)); [ "$filled" -gt 5 ] && filled=5
empty=$((5 - filled))
printf -v F "%${filled}s"; printf -v E "%${empty}s"
BAR="${F// /█}${DIM}${E// /░}${R}"
L2="$(color_for "$PCT")${BAR}$(color_for "$PCT") ${PCT}%${R}"

LIMITS=""
[ -n "$FIVE_H" ] && LIMITS+="$(color_for "$FIVE_H")5h ${FIVE_H}%${R}"
[ -n "$WEEK" ]   && LIMITS+="${LIMITS:+ }$(color_for "$WEEK")7d ${WEEK}%${R}"
[ -n "$FABLE" ]  && LIMITS+="${LIMITS:+ }$(color_for "$FABLE")fbl ${FABLE}%${R}"
[ -n "$LIMITS" ] && L2+="${SEPR}${LIMITS}"

L2+="${SEPR}${YEL}$(printf '$%.2f' "$COST")${R}"

secs=$((DUR / 1000))
if [ "$secs" -ge 3600 ]; then T="$((secs / 3600))h $(((secs % 3600) / 60))m"
else                          T="$((secs / 60))m $((secs % 60))s"; fi
L2+="${SEPR}⏱ ${T}"

if [ "$ADDED" -gt 0 ] || [ "$REMOVED" -gt 0 ]; then
  L2+="${SEPR}${GRN}+${ADDED}${R} ${RED}-${REMOVED}${R}"
fi

printf '%s\n%s\n' "$L1" "$L2"

# ---- Line 3: background tasks --------------------------------------------
# Saved and sorted into waits, servers and watchers at the end of each turn by
# ~/.claude/hooks/background-tasks.sh. refreshInterval in settings.json keeps
# the times moving while idle.
TASKS="$HOME/.cache/claude-background-tasks/$SESSION.json"
if [ -s "$TASKS" ]; then
  L3=$(jq -r --arg y "$YEL" --arg d "$DIM" --arg r "$R" '
    def age: (now - .since | floor) as $s
      | if $s < 60 then "<1m" elif $s < 3600 then "\($s / 60 | floor)m"
        else "\($s / 3600 | floor)h \($s % 3600 / 60 | floor)m" end;
    def short: gsub("[[:cntrl:]]+"; " ") | if length > 48 then .[:47] + "…" else . end;
    def of($k): map(select(.kind == $k));
    of("wait") as $w | (of("server") | length) as $s | (of("watch") | length) as $m
    | [ (if $w == [] then empty else
          "\($y)⏳ Waiting for: " + ([$w[:2][] | "\(.label | short) (\(age))"] | join(" · "))
          + (if ($w | length) > 2 then " · +\(($w | length) - 2) more" else "" end) + $r end),
        (if $s == 0 then empty else "\($d)\($s) server\(if $s > 1 then "s" else "" end) running\($r)" end),
        (if $m == 0 then empty else "\($d)\($m) watcher\(if $m > 1 then "s" else "" end) running\($r)" end)
      ] | join("\($d) │ \($r)")' "$TASKS" 2>/dev/null)
  [ -n "$L3" ] && printf '%s\n' "$L3"
  # macOS has no timeout command.
  command -v timeout >/dev/null 2>&1 || timeout() { shift; "$@"; }
  timeout 3 bash "$HOME/.claude/hooks/background-tasks.sh" report "$SESSION" </dev/null >/dev/null 2>&1
fi
exit 0
