import Foundation

// ctb-hook — tiny helper that Claude Code runs as a hook / status line.
//
//   ctb-hook event        Claude Code hook (stdin = hook JSON). Updates ~/.claude/touchbar/sessions/<id>.json
//   ctb-hook statusline   Status line tap (stdin = status JSON). Saves ~/.claude/touchbar/statusline/<id>.json
//   ctb-hook install      Copy itself to ~/.claude/touchbar/bin and wire hooks + status line into settings.json
//   ctb-hook uninstall    Remove the hooks and restore your original status line
//
// It never prints to stdout in hook mode: for UserPromptSubmit / SessionStart / PreCompact,
// stdout would be fed back to Claude.

let version = "1.0.0"

let hookEvents = [
    "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure",
    "PermissionRequest", "PermissionDenied", "Notification", "Stop", "StopFailure",
    "SubagentStart", "SubagentStop", "PreCompact", "PostCompact", "SessionEnd",
]
let hookMarker = "touchbar/bin/ctb-hook"
let hookCommand = #"[ -x "$HOME/.claude/touchbar/bin/ctb-hook" ] && "$HOME/.claude/touchbar/bin/ctb-hook" event || true"#
let statuslineMarker = "touchbar/statusline.sh"
let statuslineCommand = #"sh "$HOME/.claude/touchbar/statusline.sh""#

let statuslineScript = #"""
#!/bin/sh
# Claude Touch Bar status line tap (written by `ctb-hook install`).
# Saves Claude Code's status JSON for the Touch Bar (context %, 5h/weekly limits),
# then runs your original status line command, so your status line looks exactly as before.
DIR="$HOME/.claude/touchbar"
INPUT=$(cat)
if [ -x "$DIR/bin/ctb-hook" ]; then
  printf '%s' "$INPUT" | "$DIR/bin/ctb-hook" statusline >/dev/null 2>&1
fi
if [ -s "$DIR/statusline-passthrough" ]; then
  printf '%s' "$INPUT" | /bin/sh -c "$(cat "$DIR/statusline-passthrough")"
fi
"""#

func stderr(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

/// Claude's task list: TodoWrite (CLI) sends the whole list; the desktop app's plan tool sends either
/// the whole list (`items`) or deltas (`advance`, `done`, `start`).
func applyTaskUpdate(_ name: String, _ input: [String: Any]?, _ s: inout SessionState) {
    guard let input else { return }
    func items(_ raw: [[String: Any]]) -> [TaskItem] {
        raw.compactMap { t in
            guard let c = (t["content"] as? String)?.nilIfBlank else { return nil }
            return TaskItem(content: c.oneLine(max: 80), status: (t["status"] as? String) ?? "pending",
                            activeForm: (t["activeForm"] as? String)?.nilIfBlank?.oneLine(max: 80))
        }
    }
    if name == "TodoWrite", let todos = input["todos"] as? [[String: Any]] {
        s.tasks = items(todos)
        return
    }
    guard name.hasSuffix("update_plan") else { return }
    if let raw = input["items"] as? [[String: Any]] {
        s.tasks = items(raw)
        return
    }
    guard var tasks = s.tasks, !tasks.isEmpty else { return }
    if (input["advance"] as? Bool) == true {
        if let i = tasks.firstIndex(where: { $0.status == "in_progress" }) {
            tasks[i].status = "completed"
            if let j = tasks[(i + 1)...].firstIndex(where: { $0.status == "pending" }) { tasks[j].status = "in_progress" }
        } else if let j = tasks.firstIndex(where: { $0.status == "pending" }) {
            tasks[j].status = "in_progress"
        }
    }
    for n in (input["done"] as? [Int]) ?? [] where n >= 1 && n <= tasks.count { tasks[n - 1].status = "completed" }
    if let n = input["start"] as? Int, n >= 1, n <= tasks.count { tasks[n - 1].status = "in_progress" }
    s.tasks = tasks
}

/// Lines added/removed by a successful edit. Prefers the exact patch Claude Code reports.
func editDelta(_ name: String, _ input: [String: Any]?, _ response: Any?) -> (added: Int, removed: Int) {
    if let r = response as? [String: Any], let patch = r["structuredPatch"] as? [[String: Any]], !patch.isEmpty {
        var a = 0, d = 0
        for hunk in patch {
            for line in (hunk["lines"] as? [String]) ?? [] {
                if line.hasPrefix("+") { a += 1 } else if line.hasPrefix("-") { d += 1 }
            }
        }
        return (a, d)
    }
    guard let input else { return (0, 0) }
    switch name {
    case "Edit":
        return lineDelta(old: input["old_string"] as? String ?? "", new: input["new_string"] as? String ?? "")
    case "MultiEdit":
        var a = 0, d = 0
        for e in (input["edits"] as? [[String: Any]]) ?? [] {
            let x = lineDelta(old: e["old_string"] as? String ?? "", new: e["new_string"] as? String ?? "")
            a += x.added; d += x.removed
        }
        return (a, d)
    case "Write":
        let c = input["content"] as? String ?? ""
        return (c.isEmpty ? 0 : c.components(separatedBy: "\n").count, 0)
    default:
        return (0, 0)
    }
}

/// "**Done.** Fixed `auth`" -> "Done. Fixed auth"
func plainText(_ s: String) -> String {
    var t = s
    for token in ["**", "__", "`", "### ", "## ", "# "] { t = t.replacingOccurrences(of: token, with: "") }
    return t
}

// MARK: - hook event

func runEvent() {
    let now = Date().timeIntervalSince1970   // captured before anything else: async hooks may race
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let rawSid = obj["session_id"] as? String, let sid = safeFileComponent(rawSid),
          let event = obj["hook_event_name"] as? String else { return }

    let fm = FileManager.default
    try? fm.createDirectory(at: CTBPaths.sessions, withIntermediateDirectories: true)
    let file = CTBPaths.sessions.appendingPathComponent("\(sid).json")
    let lockPath = CTBPaths.sessions.appendingPathComponent(".\(sid).lock").path

    let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
    if fd >= 0 { flock(fd, LOCK_EX) }
    defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }

    if event == "SessionEnd" {
        try? fm.removeItem(at: file)
        unlink(lockPath)
        return
    }

    var s: SessionState
    if let d = try? Data(contentsOf: file), let old = try? JSONDecoder().decode(SessionState.self, from: d) {
        if old.updatedAt > now { return }   // a newer event already landed
        s = old
    } else {
        s = SessionState(sessionId: rawSid)
        s.stateSince = now
    }

    let env = ProcessInfo.processInfo.environment
    if let b = env["__CFBundleIdentifier"]?.nilIfBlank { s.host = b }
    if let e = env["CLAUDE_CODE_ENTRYPOINT"]?.nilIfBlank { s.entrypoint = e }
    if let v = obj["cwd"] as? String { s.cwd = v }
    if let v = obj["transcript_path"] as? String { s.transcriptPath = v }
    if let v = obj["permission_mode"] as? String { s.permissionMode = v }
    if let v = (obj["effort"] as? [String: Any])?["level"] as? String { s.effort = v }
    s.event = event

    let toolName = obj["tool_name"] as? String
    let toolInput = obj["tool_input"] as? [String: Any]

    func set(_ p: SessionPhase) {
        guard s.state != p.rawValue else { return }
        s.prevState = s.state
        s.state = p.rawValue
        s.stateSince = now
    }
    func endTurn() {
        if let t = s.turnStartedAt { s.lastTurnSeconds = max(0, now - t) }
        s.turnStartedAt = nil
        s.tool = nil
        s.detail = nil
        s.subagents = 0
    }

    switch event {
    case "SessionStart":
        set(.idle)
        s.tool = nil; s.detail = nil; s.message = nil; s.subagents = 0; s.turnStartedAt = nil
        if let m = obj["model"] as? String { s.model = m }
        if let t = (obj["session_title"] as? String)?.nilIfBlank { s.title = t }
        if let source = obj["source"] as? String, source == "startup" || source == "clear" {
            s.tasks = nil; s.linesAdded = nil; s.linesRemoved = nil; s.sessionTools = nil
            s.turnTools = nil; s.lastMessage = nil
        }
    case "UserPromptSubmit":
        set(.thinking)
        s.turnStartedAt = now
        s.tool = nil; s.detail = nil; s.message = nil; s.lastTurnSeconds = nil
        s.turnTools = 0
    case "PreToolUse":
        set(.tool)
        s.tool = toolName
        s.detail = describeTool(toolName ?? "", toolInput)
        s.message = nil
        if s.turnStartedAt == nil { s.turnStartedAt = now }
        s.turnTools = (s.turnTools ?? 0) + 1
        s.sessionTools = (s.sessionTools ?? 0) + 1
        applyTaskUpdate(toolName ?? "", toolInput, &s)
    case "PostToolUse", "PostToolUseFailure", "PermissionDenied":
        set(.thinking)
        s.tool = nil; s.detail = nil
        s.message = event == "PostToolUse" ? nil : (event == "PermissionDenied" ? "denied" : "tool failed")
        if event == "PostToolUse", let name = toolName {
            let d = editDelta(name, toolInput, obj["tool_response"])
            if d.added + d.removed > 0 {
                s.linesAdded = (s.linesAdded ?? 0) + d.added
                s.linesRemoved = (s.linesRemoved ?? 0) + d.removed
            }
        }
    case "PermissionRequest":
        set(.waiting)
        s.tool = toolName
        s.detail = describeTool(toolName ?? "", toolInput)
        s.message = "Approve \(prettyToolName(toolName ?? "tool"))"
    case "Notification":
        let type = obj["notification_type"] as? String ?? ""
        let msg = (obj["message"] as? String)?.nilIfBlank
        switch type {
        case "permission_prompt", "elicitation_dialog", "elicitation_url_dialog", "agent_needs_input":
            set(.waiting)
            s.message = msg?.oneLine(max: 90) ?? "Needs your input"
        case "idle_prompt":
            if s.phase != .done && s.phase != .error { set(.idle) }
        case "elicitation_complete", "elicitation_response":
            if s.phase == .waiting { set(.thinking) }
        default:
            break
        }
    case "Stop":
        set(.done)
        s.message = nil
        if let m = (obj["last_assistant_message"] as? String)?.nilIfBlank {
            s.lastMessage = plainText(m).oneLine(max: 160)
        }
        endTurn()
    case "StopFailure":
        set(.error)
        let err = (obj["error"] as? String)?.nilIfBlank ?? "error"
        s.message = err.replacingOccurrences(of: "_", with: " ")
        endTurn()
    case "SubagentStart":
        s.subagents += 1
        if !s.phase.isWorking && s.phase != .waiting { set(.thinking) }
    case "SubagentStop":
        s.subagents = max(0, s.subagents - 1)
    case "PreCompact":
        set(.compacting)
        s.tool = nil
        s.detail = (obj["trigger"] as? String) == "auto" ? "auto-compact" : nil
    case "PostCompact":
        set(s.turnStartedAt != nil ? .thinking : .idle)
        s.detail = nil
    default:
        break
    }

    s.updatedAt = now
    if let out = try? JSONEncoder().encode(s) {
        writeAtomically(out, to: file)
    }
}

// MARK: - status line tap

func runStatusline() {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let rawSid = obj["session_id"] as? String, let sid = safeFileComponent(rawSid) else { return }
    try? FileManager.default.createDirectory(at: CTBPaths.statusline, withIntermediateDirectories: true)
    writeAtomically(data, to: CTBPaths.statusline.appendingPathComponent("\(sid).json"))
}

// MARK: - install / uninstall

func loadSettings() -> [String: Any]? {
    guard let d = try? Data(contentsOf: CTBPaths.settings) else { return [:] }   // no file yet
    if d.isEmpty { return [:] }
    return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
}

/// Removes our hook from every group of every event; drops groups/events left empty.
func strippingOurHooks(_ hooks: [String: Any]) -> [String: Any] {
    var out: [String: Any] = [:]
    for (event, value) in hooks {
        guard let groups = value as? [[String: Any]] else { out[event] = value; continue }
        var kept: [[String: Any]] = []
        for var g in groups {
            if let hs = g["hooks"] as? [[String: Any]] {
                let filtered = hs.filter { !(($0["command"] as? String) ?? "").contains(hookMarker) }
                if filtered.isEmpty { continue }
                g["hooks"] = filtered
            }
            kept.append(g)
        }
        if !kept.isEmpty { out[event] = kept }
    }
    return out
}

func writeSettings(_ root: [String: Any], dryRun: Bool) -> Int32 {
    guard let out = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
        stderr("could not encode settings"); return 1
    }
    if dryRun {
        print(String(decoding: out, as: UTF8.self))
        return 0
    }
    let fm = FileManager.default
    if fm.fileExists(atPath: CTBPaths.settings.path) {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backup = CTBPaths.settings.deletingLastPathComponent().appendingPathComponent("settings.json.touchbar-backup-\(stamp)")
        do { try fm.copyItem(at: CTBPaths.settings, to: backup) } catch {
            stderr("could not back up settings.json: \(error.localizedDescription)"); return 1
        }
        print("Backed up settings to \(backup.path)")
    }
    guard writeAtomically(out + Data("\n".utf8), to: CTBPaths.settings) else {
        stderr("could not write \(CTBPaths.settings.path)"); return 1
    }
    return 0
}

/// skipSettings: install the helper, status line script and passthrough, but leave settings.json to you.
func runInstall(dryRun: Bool, skipSettings: Bool = false) -> Int32 {
    let fm = FileManager.default
    guard var root = loadSettings() else {
        stderr("\(CTBPaths.settings.path) is not valid JSON. Fix it first; nothing was changed.")
        return 1
    }

    if !dryRun {
        do {
            try fm.createDirectory(at: CTBPaths.bin, withIntermediateDirectories: true)
            try fm.createDirectory(at: CTBPaths.sessions, withIntermediateDirectories: true)
            try fm.createDirectory(at: CTBPaths.statusline, withIntermediateDirectories: true)
            // Copy ourselves to the stable path the hooks call.
            let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
            let dest = CTBPaths.bin.appendingPathComponent("ctb-hook")
            if me.standardizedFileURL.path != dest.standardizedFileURL.path {
                try? fm.removeItem(at: dest)
                try fm.copyItem(at: me, to: dest)
            }
            guard writeAtomically(Data(statuslineScript.utf8), to: CTBPaths.statuslineScript) else {
                stderr("could not write \(CTBPaths.statuslineScript.path)"); return 1
            }
            chmod(CTBPaths.statuslineScript.path, 0o755)
        } catch {
            stderr("install failed: \(error.localizedDescription)"); return 1
        }
    }

    var hooks = strippingOurHooks(root["hooks"] as? [String: Any] ?? [:])
    for event in hookEvents {
        var h: [String: Any] = ["type": "command", "command": hookCommand]
        if event == "SessionEnd" { h["timeout"] = 5 } else { h["async"] = true }
        var groups = hooks[event] as? [[String: Any]] ?? []
        groups.append(["hooks": [h]])
        hooks[event] = groups
    }
    root["hooks"] = hooks

    var sl = root["statusLine"] as? [String: Any] ?? [:]
    let current = (sl["command"] as? String) ?? ""
    if !current.contains(statuslineMarker) {
        if !dryRun {
            guard writeAtomically(Data(current.utf8), to: CTBPaths.passthrough) else {
                stderr("could not save your status line command to \(CTBPaths.passthrough.path)"); return 1
            }
        }
        sl["type"] = "command"
        sl["command"] = statuslineCommand
        root["statusLine"] = sl
    }

    if skipSettings {
        print("Installed helper + status line script. Add the hooks to settings.json yourself (see README).")
        return 0
    }
    let rc = writeSettings(root, dryRun: dryRun)
    if rc == 0 && !dryRun {
        print("Installed: \(hookEvents.count) hooks + status line tap. Your previous status line still renders.")
        print("New Claude Code sessions pick this up automatically; restart running CLI sessions to include them.")
    }
    return rc
}

func runUninstall(dryRun: Bool) -> Int32 {
    guard var root = loadSettings() else {
        stderr("\(CTBPaths.settings.path) is not valid JSON. Fix it first; nothing was changed.")
        return 1
    }
    let hooks = strippingOurHooks(root["hooks"] as? [String: Any] ?? [:])
    if hooks.isEmpty { root.removeValue(forKey: "hooks") } else { root["hooks"] = hooks }

    if var sl = root["statusLine"] as? [String: Any], ((sl["command"] as? String) ?? "").contains(statuslineMarker) {
        let original = ((try? String(contentsOf: CTBPaths.passthrough, encoding: .utf8)) ?? "").nilIfBlank
        if let original {
            sl["command"] = original
            root["statusLine"] = sl
        } else {
            root.removeValue(forKey: "statusLine")
        }
    }
    let rc = writeSettings(root, dryRun: dryRun)
    if rc == 0 && !dryRun { print("Removed Claude Touch Bar hooks and restored your status line.") }
    return rc
}

// MARK: - main

let args = Array(CommandLine.arguments.dropFirst())
let dryRun = args.contains("--dry-run")
switch args.first ?? "event" {
case "event": runEvent()
case "statusline": runStatusline()
case "install": exit(runInstall(dryRun: dryRun, skipSettings: args.contains("--skip-settings")))
case "uninstall": exit(runUninstall(dryRun: dryRun))
case "version", "--version": print("ctb-hook \(version)")
default:
    stderr("usage: ctb-hook [event|statusline|install|uninstall] [--dry-run]")
}
exit(0)
