import Foundation

/// ~/.claude/touchbar/config.json — every key is optional; missing keys use the defaults below.
struct AppConfig: Codable, Equatable {
    /// Commands shown first, in this order. Unknown names are still shown (handy for aliases).
    var pinned: [String]?
    /// Commands never shown.
    var hidden: [String]?
    /// Extra entries appended after discovered commands, e.g. "/compact keep the API notes".
    var extra: [String]?
    /// Tap = type the command and press Return. Commands that take arguments are only typed.
    var autoSubmit: Bool?
    /// Take the full Touch Bar width (default). false keeps the Control Strip, leaving ~160pt for commands.
    var hideControlStrip: Bool?
    var showMenuBarIcon: Bool?
    /// Width overrides in points (the Touch Bar is 1085pt wide).
    var statusWidth: Double?
    var commandsWidth: Double?
    /// Extra bundle ids that host Claude Code sessions (terminals/editors not in the built-in list).
    var targetApps: [String]?
    /// Live 5h/weekly plan % from Anthropic's usage endpoint, using Claude Code's login token from the
    /// Keychain. Off unless you turn it on (the token is never refreshed or stored by the bar).
    var planUsageFromKeychain: Bool?
    /// Gauges, left to right: any of "ctx", "5h", "week", "today", "cost".
    var gauges: [String]?

    static let defaultGauges = ["ctx", "5h", "week", "today", "cost"]
    var planUsageEnabled: Bool { planUsageFromKeychain ?? false }
    var gaugeList: [String] { (gauges ?? Self.defaultGauges).map { $0.lowercased() } }

    static let defaultPinned = ["/clear", "/compact", "/context", "/usage", "/model", "/resume", "/rewind", "/simplify", "/code-review"]
    static let defaultHidden = ["/exit", "/quit", "/logout", "/login"]

    var pinnedList: [String] { (pinned ?? Self.defaultPinned).map(normalizeCommand) }
    var hiddenSet: Set<String> { Set((hidden ?? Self.defaultHidden).map(normalizeCommand)) }
    var submitsByDefault: Bool { autoSubmit ?? true }
    var fullWidth: Bool { hideControlStrip ?? true }
    var menuBarIcon: Bool { showMenuBarIcon ?? true }

    static var lastError: String?

    static func load() -> AppConfig {
        lastError = nil
        guard let d = try? Data(contentsOf: CTBPaths.config) else { return AppConfig() }
        do { return try JSONDecoder().decode(AppConfig.self, from: d) } catch {
            lastError = "config.json: \(error.localizedDescription)"
            return AppConfig()
        }
    }

    static func writeDefaultIfMissing() {
        guard !FileManager.default.fileExists(atPath: CTBPaths.config.path) else { return }
        save(AppConfig(pinned: defaultPinned, hidden: defaultHidden, extra: [], autoSubmit: true,
                       hideControlStrip: true, showMenuBarIcon: true, targetApps: [],
                       planUsageFromKeychain: false, gauges: defaultGauges))
    }

    static func save(_ c: AppConfig) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let d = try? enc.encode(c) { writeAtomically(d, to: CTBPaths.config) }
    }
}

func normalizeCommand(_ s: String) -> String {
    let t = s.trimmingCharacters(in: .whitespaces)
    return t.hasPrefix("/") ? t : "/" + t
}

enum Log {
    private static let url = CTBPaths.root.appendingPathComponent("app.log")
    private static let queue = DispatchQueue(label: "ctb.log")

    static func info(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        queue.async {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? Int, size > 256_000 {
                try? FileManager.default.removeItem(at: url)
            }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}
