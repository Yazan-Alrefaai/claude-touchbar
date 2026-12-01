#!/bin/bash
# Feeds a fake Claude Code turn through ctb-hook against a scratch dir and checks what the Touch Bar would show.
# Usage: tests/simulate.sh [path/to/ClaudeTouchBar.app]
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${1:-build/ClaudeTouchBar.app}"
HOOK="$APP/Contents/MacOS/ctb-hook"
BAR="$APP/Contents/MacOS/ClaudeTouchBar"

export CTB_CLAUDE_DIR="${TMPDIR:-/tmp}/ctb-sim-$$/.claude"
mkdir -p "$CTB_CLAUDE_DIR/projects/-tmp-demo"
trap 'rm -rf "${CTB_CLAUDE_DIR%/.claude}"' EXIT

SID="11111111-2222-3333-4444-555555555555"
TRANSCRIPT="$CTB_CLAUDE_DIR/projects/-tmp-demo/$SID.jsonl"
TODAY=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
# two lines for the same response (Claude Code writes one per content block) + one sidechain reply
cat > "$TRANSCRIPT" <<EOF
{"type":"user","timestamp":"$TODAY","message":{"role":"user","content":"hi"}}
{"type":"assistant","isSidechain":false,"timestamp":"$TODAY","requestId":"req_1","message":{"id":"msg_1","model":"claude-opus-5-5","usage":{"input_tokens":10,"cache_creation_input_tokens":40000,"cache_read_input_tokens":200000,"output_tokens":1500}}}
{"type":"assistant","isSidechain":false,"timestamp":"$TODAY","requestId":"req_1","message":{"id":"msg_1","model":"claude-opus-5-5","usage":{"input_tokens":10,"cache_creation_input_tokens":40000,"cache_read_input_tokens":200000,"output_tokens":1500}}}
{"type":"assistant","isSidechain":true,"timestamp":"$TODAY","requestId":"req_2","message":{"id":"msg_2","model":"claude-haiku-5-5","usage":{"input_tokens":5,"cache_creation_input_tokens":0,"cache_read_input_tokens":1000,"output_tokens":100}}}
EOF

fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }
event() { # name, extra json
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"/tmp/demo","hook_event_name":"%s","effort":{"level":"max"}%s}' \
    "$SID" "$TRANSCRIPT" "$1" "${2:-}" | __CFBundleIdentifier=com.apple.Terminal "$HOOK" event
}
snap() { "$BAR" --snapshot; }
expect() { # label, line prefix (pill|pill2|session|today|...), substring
  local got; got=$(snap | grep "^$2" | head -1)
  if [[ "$got" == *"$3"* ]]; then ok "$1: ${got:0:110}"; else bad "$1: expected '*$3*' in '$got'"; fi
}

event SessionStart ',"source":"startup","model":"claude-opus-5-5"';      expect "session start" "pill:" "] Ready"
event UserPromptSubmit ',"prompt":"run the tests"';                        expect "prompt" "pill:" "] Thinking"
event PreToolUse ',"tool_name":"Bash","tool_input":{"command":"npm test","description":"Run test suite"}'
expect "bash tool" "pill:" "] Bash"
expect "bash detail" "pill:" "Run test suite"
event PostToolUse ',"tool_name":"Bash"';                                   expect "after tool" "pill:" "] Thinking"
event PreToolUse ',"tool_name":"mcp__github__create_issue","tool_input":{"title":"x"}'
expect "mcp tool" "pill:" "github: create issue"
event PermissionRequest ',"tool_name":"Edit","tool_input":{"file_path":"/x/src/app.swift"}'
expect "permission" "pill:" "] Needs you"
expect "permission reason" "pill:" "Approve Edit"
event PostToolUse ',"tool_name":"Edit"';                                   expect "approved" "pill:" "] Thinking"
event SubagentStart ',"agent_id":"a1","agent_type":"Explore"';            expect "subagent" "pill:" "1 agent running"
event SubagentStop ',"agent_id":"a1","agent_type":"Explore"'

# tasks: TodoWrite (CLI) and the desktop app's plan tool (full list, then a delta)
event PreToolUse ',"tool_name":"TodoWrite","tool_input":{"todos":[{"content":"Plan","status":"completed","activeForm":"Planning"},{"content":"Build app","status":"in_progress","activeForm":"Building the app"},{"content":"Test","status":"pending","activeForm":"Testing"}]}'
expect "todo progress" "pill2:" "✓1/3 Building the app"
event PreToolUse ',"tool_name":"mcp__ccd_turn__update_plan","tool_input":{"items":[{"content":"Write code","status":"in_progress"},{"content":"Ship it","status":"pending"}]}'
event PreToolUse ',"tool_name":"mcp__ccd_turn__update_plan","tool_input":{"advance":true}'
expect "plan tool advance" "pill2:" "✓1/2 Ship it"

# lines: heuristic for Edit input, exact counts from Claude Code's structuredPatch
event PostToolUse ',"tool_name":"Edit","tool_input":{"file_path":"/x/a.txt","old_string":"a\nb\nc","new_string":"a\nB\nc\nd"}'
event PostToolUse ',"tool_name":"Write","tool_input":{"file_path":"/x/b.txt","content":"x"},"tool_response":{"structuredPatch":[{"lines":["+x","+y","-z"," k"]}]}'
expect "lines changed" "session" "lines=+5/-3"
expect "effort" "session" "effort=max"
expect "tool count" "session" "tools=5/"

event Stop ',"last_assistant_message":"**Done.** Fixed `auth` bug\nMore text"'
expect "stop" "pill:" "] Done"
expect "last reply" "pill2:" "“Done. Fixed auth bug”"
event UserPromptSubmit ',"prompt":"again"'
event StopFailure ',"error":"rate_limit"';                                 expect "stop failure" "pill:" "] Stopped"
expect "stop reason" "pill:" "rate limit"

# Async hooks can land out of order: an older event must never overwrite a newer one.
event UserPromptSubmit ',"prompt":"race"'
for i in $(seq 1 30); do
  event PreToolUse ',"tool_name":"Read","tool_input":{"file_path":"/a/b.txt"}' &
  event PostToolUse ',"tool_name":"Read"' &
done
wait
event Stop
expect "after race" "pill:" "] Done"

s=$(snap)
echo "$s" | grep -E '^(context|today):'
echo "$s" | grep -q "^context: 24.0% (240k / 1.00M) source=transcript" && ok "context from transcript" || bad "context"
echo "$s" | grep -q "^today: total=243k " && ok "today tokens (deduped)" || bad "today tokens"
echo "$s" | grep -q "cost=0.27 " && ok "API value (opus 5.5 + haiku 5.5 prices)" || bad "cost"
echo "$s" | grep -q "host=com.apple.Terminal" && ok "host app recorded" || bad "host"

event SessionEnd ',"reason":"prompt_input_exit"'
[ ! -f "$CTB_CLAUDE_DIR/touchbar/sessions/$SID.json" ] && ok "session end removes state" || bad "session end"

# Status line tap: snapshot saved and plan limits read
mkdir -p "$CTB_CLAUDE_DIR/touchbar"
printf '{"session_id":"%s","context_window":{"used_percentage":12,"context_window_size":1000000},"rate_limits":{"five_hour":{"used_percentage":37.5,"resets_at":%d}}}' \
  "$SID" $(( $(date +%s) + 3600 )) | "$HOOK" statusline
[ -f "$CTB_CLAUDE_DIR/touchbar/statusline/$SID.json" ] && ok "status line snapshot" || bad "status line"
"$BAR" --snapshot | grep -q "^5h: 37.5%" && ok "5h limit from status line" || bad "5h"

# Usage endpoint parser (fractional seconds of any length, null resets, extra windows)
u=$(printf '{"five_hour":{"utilization":37.0,"resets_at":"2099-01-01T00:00:00.123456+00:00"},"seven_day":{"utilization":41.5,"resets_at":"2099-01-02T00:00:00+00:00"},"seven_day_opus":{"utilization":3.0,"resets_at":null},"other":null}' | "$BAR" --parse-usage)
[[ "$u" == "5h: 37.0% resets "*"week: 41.5% resets "*"extra: opus week=3.0%" ]] && ok "usage endpoint parser: $u" || bad "usage parser: $u"

exit $fail
