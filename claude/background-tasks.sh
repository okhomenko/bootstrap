#!/usr/bin/env bash
# Shows what a Claude Code session is still waiting for after its turn ends.
# Two readers: the status line (~/.claude/statusline.sh) and the Herdr app,
# whose sidebar would otherwise show the session as idle.
#
#   As a hook (JSON on stdin):
#     Stop: save the running background tasks, then report to Herdr.
#     SessionStart (startup, resume), SessionEnd: forget them.
#   background-tasks.sh report <session>: report to Herdr again. The status
#     line runs this on its timer, so a task that ends without a new turn
#     doesn't leave the session marked as working.
#
# Each task gets a kind:
#   server  dev servers and webpack watchers: they never finish by themselves
#   watch   PR and approval watchers: they wait for other people, for hours
#   wait    everything else (reviews, builds, tests, subagents)
# Only `wait` marks the session as working in Herdr.
#
# Never blocks or prints: a failure only means nothing is shown.
# Runs on Linux and macOS (bash 3.2, BSD tools).

DIR="$HOME/.cache/claude-background-tasks"
PREFIX="Waiting for: "
SERVER='\b(ninja-(start|server|run|debug)|webpack-(start|dev|watch)|webpack(-cli)? (serve\b|[^|;&]*--watch)|webpack-dev-server|--run (dev|start|serve)\b|(npm|pnpm|yarn)( run)? (dev|start|serve)\b|http\.server|http-server|server\.py|storybook dev|port-forward|tail -[fF])'
WATCH='^(watch|restart the watcher)\b'

# macOS has no timeout command.
command -v timeout >/dev/null 2>&1 || timeout() { shift; "$@"; }

# The Claude process this script was started by (the nearest one: a headless
# `claude -p` inside a session must not report for that session's terminal).
claude_pid() {
  local p=$PPID comm
  while [ "${p:-0}" -gt 1 ]; do
    comm=$(ps -o comm= -p "$p") # macOS prints the full path
    [ "${comm##*/}" = claude ] && { echo "$p"; return; }
    p=$(ps -o ppid= -p "$p" | tr -d ' ')
  done
}

# Tell Herdr with the status report Claude Code itself uses (OSC 7501).
report() { # session, claude pid
  local file="$DIR/$1.json" term state msg waits tty want=
  [ -s "$file" ] && [ -n "$HC_TERMINAL_ID" ] && [ -n "$2" ] || return
  term=$(timeout 2 hc get "$HC_TERMINAL_ID" --json) || return
  # Only for the program in front in this terminal.
  [ "$(jq -r '.foreground.pid // empty' <<< "$term")" = "$2" ] || return
  # Herdr holds one record per running shell; a missing one has ended.
  waits=$(jq -r --argjson t "$term" '
    [ .[] | select(.kind == "wait") | .id as $id
      | select(.type != "shell" or ($t.records // {} | has($id))) | .label ]
    | if length == 0 then "" else .[0] + (if length > 1 then " +\(length - 1)" else "" end) end' "$file")
  IFS=$'\x1f' read -r state msg <<< "$(jq -r '[.status.state // "", .status.msg // ""] | join("\u001f")' <<< "$term")"
  if [ -n "$waits" ]; then
    case "$state" in idle | done) want=working; msg="$PREFIX$waits" ;; esac
  elif [ "$state" = working ] && [ "${msg#"$PREFIX"}" != "$msg" ]; then
    want=idle; msg=
  fi
  [ -n "$want" ] || return
  tty=$(ps -o tty= -p "$2" | tr -d ' ')
  [ -c "/dev/$tty" ] || return
  printf '\033]7501;state=%s:app=claude-code%s\033\\' "$want" \
    "${msg:+:msg=$(printf '%s' "$msg" | base64 | tr -d '\n')}" > "/dev/$tty"
}

{
  if [ "$1" = report ]; then
    [[ "$2" =~ ^[A-Za-z0-9_-]+$ ]] && report "$2" "$(claude_pid)"
    exit 0
  fi

  input=$(cat)
  IFS=$'\t' read -r event session <<< "$(jq -r '[.hook_event_name, .session_id] | @tsv' <<< "$input")"
  [[ "$session" =~ ^[A-Za-z0-9_-]+$ ]] || exit 0
  file="$DIR/$session.json"
  if [ "$event" != Stop ]; then rm -f "$file"; exit 0; fi

  mkdir -p "$DIR"
  old=$(cat "$file" 2>/dev/null); [ -n "$old" ] || old='[]'
  tmp=$(mktemp "$DIR/.tmp.XXXXXX")
  # since: when the task was first seen here (the hook gets no start time).
  jq -c --argjson old "$old" --arg server "$SERVER" --arg watch "$WATCH" '
    [ .background_tasks[]?
      | select(.status | IN("completed", "failed", "killed", "stopped") | not)
      | .id as $id
      | { id, type, label: (.description // .command // .type // "task"),
          kind: (if (.command // "" | test($server; "i")) then "server"
                 elif .type == "monitor" or (.description // "" | test($watch; "i")) then "watch"
                 else "wait" end),
          since: (([$old[] | select(.id == $id) | .since][0]) // (now | floor)) } ]
  ' <<< "$input" > "$tmp" && mv -f "$tmp" "$file"
  rm -f "$tmp"
  # Claude Code reports idle just after this hook returns, so go after it.
  pid=$(claude_pid)
  ( sleep 1.5; report "$session" "$pid" ) </dev/null &
  disown
} >/dev/null 2>&1
exit 0
