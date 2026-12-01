import Foundation

// Shared between the Touch Bar app and the `ctb-hook` helper.

enum CTBPaths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    /// CTB_CLAUDE_DIR points everything at another directory (used by the tests).
    static let claudeDir: URL = {
        if let custom = ProcessInfo.processInfo.environment["CTB_CLAUDE_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return home.appendingPathComponent(".claude", isDirectory: true)
    }()
    static let root = claudeDir.appendingPathComponent("touchbar", isDirectory: true)
    static let sessions = root.appendingPathComponent("sessions", isDirectory: true)
    static let statusline = root.appendingPathComponent("statusline", isDirectory: true)
    static let bin = root.appendingPathComponent("bin", isDirectory: true)
    static let config = root.appendingPathComponent("config.json")
    static let passthrough = root.appendingPathComponent("statusline-passthrough")
    static let statuslineScript = root.appendingPathComponent("statusline.sh")
    static let projects = claudeDir.appendingPathComponent("projects", isDirectory: true)
    static let settings = claudeDir.appendingPathComponent("settings.json")
    static let installedPlugins = claudeDir.appendingPathComponent("plugins/installed_plugins.json")
}

/// What one Claude Code session is doing right now. Written by `ctb-hook event`, read by the app.
struct SessionState: Codable, Equatable {
    var v: Int = 1
    var sessionId: String
    var cwd: String?
    var transcriptPath: String?
    /// Bundle id of the app hosting the session (Terminal, iTerm2, VS Code, Claude desktop, ...).
    var host: String?
    var entrypoint: String?
    var model: String?
    var title: String?
    var state: String = SessionPhase.idle.rawValue
    var prevState: String?
    var event: String = ""
    var tool: String?
    var detail: String?
    var message: String?
    var updatedAt: Double = 0
    var stateSince: Double = 0
    var turnStartedAt: Double?
    var lastTurnSeconds: Double?
    var subagents: Int = 0
    var permissionMode: String?
    // v1.1 (all optional so older state files still decode)
    var effort: String?
    /// First line of Claude's last reply (Stop hook).
    var lastMessage: String?
    var turnTools: Int?
    var sessionTools: Int?
    var linesAdded: Int?
    var linesRemoved: Int?
    /// Claude's task list (TodoWrite, or the desktop app's plan tool).
    var tasks: [TaskItem]?

    var phase: SessionPhase { SessionPhase(rawValue: state) ?? .idle }
    var tasksDone: Int { tasks?.filter { $0.status == "completed" }.count ?? 0 }
    var currentTask: TaskItem? { tasks?.first { $0.status == "in_progress" } }
    var projectName: String {
        guard let cwd, !cwd.isEmpty else { return "claude" }
        return (cwd as NSString).lastPathComponent
    }
}

struct TaskItem: Codable, Equatable {
    var content: String
    var status: String          // pending | in_progress | completed
    var activeForm: String?     // "Building the app" (TodoWrite)
}

/// Lines added/removed by an edit: drop the common leading and trailing lines, count the rest.
func lineDelta(old: String, new: String) -> (added: Int, removed: Int) {
    let a = old.isEmpty ? [] : old.components(separatedBy: "\n")
    let b = new.isEmpty ? [] : new.components(separatedBy: "\n")
    var start = 0
    while start < a.count && start < b.count && a[start] == b[start] { start += 1 }
    var endA = a.count, endB = b.count
    while endA > start && endB > start && a[endA - 1] == b[endB - 1] { endA -= 1; endB -= 1 }
    return (endB - start, endA - start)
}

enum SessionPhase: String {
    case idle, thinking, tool, waiting, done, error, compacting
    var isWorking: Bool { self == .thinking || self == .tool || self == .compacting }
}

extension String {
    var nilIfBlank: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// First line, whitespace-collapsed, cut to `max` characters with an ellipsis.
    func oneLine(max: Int) -> String {
        let first = split(whereSeparator: \.isNewline).first.map(String.init) ?? self
        let collapsed = first.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
        return collapsed.count > max ? String(collapsed.prefix(max - 1)) + "…" : collapsed
    }
}

/// Atomic replace via a temp file in the same directory + rename(2), plain POSIX. Foundation's atomic writes
/// (Data.write(.atomic), FileManager.createFile) stage through a system temp dir that sandboxed shells
/// cannot reach; readers must never see a half-written file.
@discardableResult
func writeAtomically(_ data: Data, to url: URL, mode: mode_t = 0o600) -> Bool {
    let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(getpid()).tmp").path
    let fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, mode)
    guard fd >= 0 else { return false }
    let written = data.withUnsafeBytes { buf -> Bool in
        var off = 0
        while off < buf.count {
            let n = write(fd, buf.baseAddress! + off, buf.count - off)
            if n <= 0 { return false }
            off += n
        }
        return true
    }
    close(fd)
    guard written, rename(tmp, url.path) == 0 else {
        unlink(tmp)
        return false
    }
    return true
}

/// Session ids become file names: keep [A-Za-z0-9_-] only.
func safeFileComponent(_ s: String) -> String? {
    let kept = s.unicodeScalars.filter { c in
        (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || (c >= "0" && c <= "9") || c == "-" || c == "_"
    }
    let r = String(String.UnicodeScalarView(kept))
    return r.isEmpty ? nil : String(r.prefix(128))
}

/// "mcp__github__create_issue" -> "github: create issue"; plain tool names pass through.
func prettyToolName(_ name: String) -> String {
    guard name.hasPrefix("mcp__") else { return name }
    let parts = name.dropFirst(5).components(separatedBy: "__")
    guard parts.count >= 2 else { return name }
    let server = parts[0]
    let tool = parts.dropFirst().joined(separator: " ").replacingOccurrences(of: "_", with: " ")
    // Servers registered under a UUID are noise on a 30pt-tall screen.
    let looksLikeId = server.count >= 32 && server.filter({ $0 == "-" }).count >= 4
    return looksLikeId ? tool : "\(server.replacingOccurrences(of: "_", with: " ")): \(tool)"
}

/// Short human description of a tool call for the status pill.
func describeTool(_ name: String, _ input: [String: Any]?) -> String? {
    guard let input else { return nil }
    func s(_ k: String) -> String? { (input[k] as? String)?.nilIfBlank }
    func file(_ p: String?) -> String? { p.map { ($0 as NSString).lastPathComponent } }
    func host(_ u: String?) -> String? {
        guard let u else { return nil }
        return URL(string: u)?.host ?? u
    }
    let out: String?
    switch name {
    case "Bash": out = s("description") ?? s("command")
    case "Read", "Write", "Edit", "MultiEdit": out = file(s("file_path"))
    case "NotebookEdit": out = file(s("notebook_path"))
    case "Grep", "Glob": out = s("pattern")
    case "WebFetch": out = host(s("url"))
    case "WebSearch": out = s("query")
    case "Task", "Agent": out = s("description") ?? s("subagent_type")
    case "Skill": out = s("skill") ?? s("command")
    case "TodoWrite": out = "updating todos"
    default:
        out = s("description") ?? s("command") ?? s("query") ?? s("prompt") ?? file(s("file_path")) ?? host(s("url"))
    }
    return out?.oneLine(max: 90)
}
