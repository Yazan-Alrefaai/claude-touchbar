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
event() { # name, extra json
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"/tmp/demo","hook_event_name":"%s"%s}' \
    "$SID" "$TRANSCRIPT" "$1" "${2:-}" | __CFBundleIdentifier=com.apple.Terminal "$HOOK" event
}
pill() { "$BAR" --snapshot | sed -n 's/^pill: //p'; }
expect() { # label, pattern
  local got; got=$(pill)
  if [[ "$got" == *"$2"* ]]; then echo "ok   $1: $got"; else echo "FAIL $1: expected '*$2*', got '$got'"; fail=1; fi
}

event SessionStart ',"source":"startup","model":"claude-opus-5-5"';           expect "session start" "demo  Ready"
event UserPromptSubmit ',"prompt":"run the tests"';                             expect "prompt"        "Thinking"
event PreToolUse ',"tool_name":"Bash","tool_input":{"command":"npm test","description":"Run test suite"}'
expect "bash tool" "Bash"
pill | grep -q "Run test suite" && echo "ok   bash detail" || { echo "FAIL bash detail"; fail=1; }
event PostToolUse ',"tool_name":"Bash"';                                        expect "after tool"    "Thinking"
event PreToolUse ',"tool_name":"mcp__github__create_issue","tool_input":{"title":"x"}'
expect "mcp tool" "github: create issue"
event PermissionRequest ',"tool_name":"Edit","tool_input":{"file_path":"/x/src/app.swift"}'
expect "permission" "Needs you"
event PostToolUse ',"tool_name":"Edit"';                                        expect "approved"      "Thinking"
event SubagentStart ',"agent_id":"a1","agent_type":"Explore"';                 expect "subagent"      "1 agent running"
event SubagentStop ',"agent_id":"a1","agent_type":"Explore"'
event Stop ',"last_assistant_message":"done"';                                  expect "stop"          "Done"
event UserPromptSubmit ',"prompt":"again"'
event StopFailure ',"error":"rate_limit"';                                      expect "stop failure"  "Stopped  rate limit"

# Async hooks can land out of order: an older event must never overwrite a newer one.
event UserPromptSubmit ',"prompt":"race"'
for i in $(seq 1 30); do
  event PreToolUse ',"tool_name":"Read","tool_input":{"file_path":"/a/b.txt"}' &
  event PostToolUse ',"tool_name":"Read"' &
done
wait
event Stop
expect "after race" "Done"

snap=$("$BAR" --snapshot)
echo "$snap" | grep -E '^(context|today):'
echo "$snap" | grep -q "^context: 24.0% (240k / 1.00M) source=transcript" && echo "ok   context from transcript" || { echo "FAIL context"; fail=1; }
echo "$snap" | grep -q "^today: total=243k " && echo "ok   today tokens (deduped)" || { echo "FAIL today tokens"; fail=1; }
echo "$snap" | grep -q "host=com.apple.Terminal" && echo "ok   host app recorded" || { echo "FAIL host"; fail=1; }

event SessionEnd ',"reason":"prompt_input_exit"'
[ ! -f "$CTB_CLAUDE_DIR/touchbar/sessions/$SID.json" ] && echo "ok   session end removes state" || { echo "FAIL session end"; fail=1; }

# Status line tap: snapshot saved, original command still renders
mkdir -p "$CTB_CLAUDE_DIR/touchbar"
printf '{"session_id":"%s","context_window":{"used_percentage":12,"context_window_size":1000000},"rate_limits":{"five_hour":{"used_percentage":37.5,"resets_at":%d}}}' \
  "$SID" $(( $(date +%s) + 3600 )) | "$HOOK" statusline
[ -f "$CTB_CLAUDE_DIR/touchbar/statusline/$SID.json" ] && echo "ok   status line snapshot" || { echo "FAIL status line"; fail=1; }
"$BAR" --snapshot | grep -q "^5h: 37.5%" && echo "ok   5h limit read" || { echo "FAIL 5h"; fail=1; }

exit $fail
