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
| Status pill | Project, what Claude is doing right now (`Thinking`, `Bash · Run test suite`, `Edit · app.swift`, `github: create issue`, `Needs you · Approve Bash`, `Done 3:12`, `Stopped · rate limit`) and the turn timer. `+N` when other sessions are busy too. Orange while working, yellow and pulsing when it needs you, green when done. |
| Slash commands | Swipe to scroll. **Tap** types the command and presses Return. Commands that take arguments (shown with `…`) and **long-press** only type it, so you can add text. Order: pinned, then the ones you use most (Claude Code's own usage counters), then your skills, commands and plugins, then built-ins. |
| `CTX` | Context window used by the current session. |
| `5H` / `WEEK` | Plan limits (Pro / Max), from Claude Code's status line data. |
| `TODAY` | Tokens used today across every session and subagent (input + output + cache). |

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
- **Today's tokens** come from incrementally tailing `~/.claude/projects/**/*.jsonl` files touched today. Each API
  response counts once (message id + request id).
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

## Limits

- **5H / WEEK need a terminal session.** They come from the status line, which the Claude desktop app does not
  run. They appear after a terminal `claude` session gets its first reply and stay until the window resets.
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
tests/simulate.sh                                       # feeds a fake Claude turn through the hook, 18 checks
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
