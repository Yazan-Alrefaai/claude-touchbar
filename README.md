# Claude Touch Bar

Live Claude Code status, one-tap slash commands, and usage (context, 5-hour and weekly plan limits,
tokens today) on the MacBook Pro Touch Bar.

![Main bar: esc, live status pill, slash commands, context and today's tokens](docs/touchbar.png)

Tap the status pill or the gauges for details:

![Details bar: sessions, context tokens, today's token breakdown](docs/details.png)

Unofficial community tool, not affiliated with Anthropic.

## What's on the bar

| Part | What it does |
| --- | --- |
| `esc` | Sends Escape to the focused app (the global bar covers the hardware esc). Interrupts Claude. |
| Status pill, line 1 | What Claude is doing right now and the turn timer: `Thinking` (spinning), `Bash · Run test suite`, `Edit · app.swift`, `github: create issue` (pulsing while a tool runs), `Needs you · Approve Bash` (yellow), `Done 3:12`, `Stopped · rate limit`. |
| Status pill, line 2 | Claude's task list (`✓3/7 Building the details bar`), project and git branch, lines changed (`+412 −96`), tools this turn, model and effort. When done, the first line of Claude's reply. Colored dots on the right: your other sessions (orange working, yellow needs you, green done). |
| Slash commands | Swipe to scroll. **Tap** types the command and presses Return. Commands that take arguments (shown with `…`) and **long-press** only type it, so you can add text. Purple = your skills and commands, blue = plugins, gray = built-in. Order: pinned, then the ones you use most (Claude Code's own usage counters), then the rest. |
| `CTX` | Context window used by the current session (turns yellow at 60%, red at 85%). |
| `5H` / `WEEK` | Plan limits (Pro / Max). Shown when known; `MAX` with a reset countdown after you hit one. |
| `TODAY` | Tokens used today across every session and subagent (input + output + cache). |
| `API $` | What today's tokens would cost at API list prices: a value gauge, not your bill. |

**Tap** the pill or the gauges for the details bar: every session (tap one to jump to its window), tasks,
context tokens, plan limits with reset times, API value today and for this session, token breakdown, lines and
tools, model / effort / permission mode, branch, and Claude's last reply. **Long-press** the pill to jump
straight to the session's window.

Works with Claude Code in any terminal, VS Code, and the Claude desktop app. With several sessions open it
shows the one that needs you first, then the busiest, then the most recent.

## Install

Needs macOS 13+, a Touch Bar MacBook Pro, Xcode or the Command Line Tools (`swiftc`), and Claude Code.

```bash
git clone https://github.com/Yazan-Alrefaai/claude-touchbar.git && cd claude-touchbar && ./install.sh
```

`install.sh` builds a universal app (Apple silicon + Intel), copies it to `~/Applications`, wires Claude Code
up (below), and launches it. On the first tap of a command macOS asks for **Accessibility** permission:
turn on *Claude Touch Bar* in System Settings › Privacy & Security › Accessibility. It is used only to type
commands and esc into the focused window.

`ctb-hook install` changes `~/.claude/settings.json` (backup saved next to it, keys get sorted):

- **Hooks**: 15 events (`UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `PermissionRequest`, `Notification`,
  `Stop`, ...) run `~/.claude/touchbar/bin/ctb-hook event` with `"async": true`, so Claude never waits on them.
  Each writes a small JSON file per session to `~/.claude/touchbar/sessions/`.
- **Status line**: `statusLine` now runs `~/.claude/touchbar/statusline.sh`, which saves the status JSON
  (exact context %, plan limits) and then runs your previous status line command (kept in
  `~/.claude/touchbar/statusline-passthrough`). Your status line looks the same as before.

Running CLI sessions pick the hooks up as soon as settings change.

## How it works

- **The bar** uses the private DFRFoundation / `NSTouchBar` system-modal API (same as Pock and MTMR), looked up
  at runtime so a missing call degrades instead of crashing. `ClaudeTouchBar --probe` reports what your macOS
  exposes.
- **Context** comes from the session's status line JSON when it is fresh, otherwise from the last reply in its
  transcript (input + cache tokens, the formula Claude Code uses).
- **Today's tokens and API value** come from incrementally tailing `~/.claude/projects/**/*.jsonl` files touched
  today. Each API response counts once (message id + request id), priced per model with 5-minute and 1-hour cache
  writes told apart.
- **Plan limits** come from, newest first: the status line (terminal sessions), the usage endpoint (opt-in, below),
  or a limit Claude Code ran into today (recorded in the transcript with its reset time).
- **Tasks, lines, tools, effort, last reply** come from the hooks: `TodoWrite` / the desktop app's plan tool,
  Claude Code's exact edit patches, and the `Stop` hook's `last_assistant_message`.
- **Typing** uses Unicode key events, so it works whatever keyboard layout is active (Arabic included). If the
  focused app is not a terminal, editor or the Claude app, it first brings up the app hosting the session
  (recorded by the hook from `__CFBundleIdentifier`). With nothing to target, it refuses rather than typing
  into a random window.

## Config

`~/.claude/touchbar/config.json` (created on first launch, reloaded live):

| Key | Default | |
| --- | --- | --- |
| `pinned` | `/clear /compact /context /usage /model /resume /rewind /simplify /code-review` | Shown first, in order |
| `hidden` | `/exit /quit /logout /login` | Never shown |
| `extra` | `[]` | Extra entries, e.g. `"/compact keep the API notes"` |
| `autoSubmit` | `true` | `false`: taps only type, never press Return |
| `hideControlStrip` | `true` | `false` keeps brightness/volume visible but leaves ~160pt for commands |
| `showMenuBarIcon` | `true` | The ✳ menu: show/hide, full width, permissions, hooks, config, open at login |
| `statusWidth`, `commandsWidth` | auto | Widths in points |
| `targetApps` | `[]` | Bundle ids of other apps you run Claude Code in |
| `gauges` | `ctx 5h week today cost` | Which gauges to show, in order |
| `planUsageFromKeychain` | `false` | Live 5H/WEEK % everywhere (see below) |

### Plan usage everywhere (opt-in)

The Claude desktop app doesn't run status lines, so by default 5H/WEEK only update from terminal sessions.
Turn on `planUsageFromKeychain` (or *Plan Usage via Claude Code Login* in the ✳ menu) and every 5 minutes the bar
reads Claude Code's login token from the macOS Keychain (`Claude Code-credentials`, via `/usr/bin/security`) and
asks `api.anthropic.com/api/oauth/usage`, the data `/usage` shows. The token is never logged, stored or
refreshed: when it has expired the bar says so and waits until the `claude` CLI refreshes it, so it can't
log you out.

## Limits

- **5H / WEEK need a fresh source**: a terminal session's status line, or the opt-in usage endpoint with a
  current CLI login. Desktop-app-only users see them after hitting a limit, or after running `claude` once.
- **API $ is an estimate** from a built-in price table (Dec 2026). Subscriptions don't pay it.
- **After you approve a permission prompt** the pill keeps saying "Needs you" until that tool finishes: no hook
  fires on approval.
- **Ad-hoc signed.** Rebuilding changes the signature and macOS drops the Accessibility grant: remove the app from
  the list and add it again, or build with `SIGN_IDENTITY="Apple Development: ..." ./build.sh`.
- **No Control Strip icon on macOS 26**: the system ignores third-party Control Strip items. Use the ✳ menu bar
  icon to bring the bar back. Holding Fn still shows the function keys.
- **Private API**: a future macOS could remove it.

## Develop

```bash
ARCHS=arm64 ./build.sh                                  # faster single-arch build
tests/simulate.sh                                       # feeds a fake Claude turn through the hook, 28 checks
build/ClaudeTouchBar.app/Contents/MacOS/ClaudeTouchBar --snapshot   # what the bar would show, as text
screencapture -b touchbar.png                           # screenshot the real Touch Bar
```

Logs: `~/.claude/touchbar/app.log`.

## Uninstall

```bash
./uninstall.sh
```

Removes the hooks, restores your original status line, and deletes the app. `~/.claude/touchbar` stays.

## License

MIT
