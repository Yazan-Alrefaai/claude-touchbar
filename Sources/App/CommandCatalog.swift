import Foundation

struct SlashCommand: Equatable {
    enum Source: String { case builtin, user, project, plugin, config }
    let name: String        // "/simplify"
    let submits: Bool       // tap runs it; false = type it and wait for arguments
    let source: Source
}

/// Finds every slash command the way Claude Code does: built-ins, ~/.claude/commands + skills,
/// project .claude/commands + skills (walking up from the session's cwd), and enabled plugins.
enum CommandCatalog {
    /// name, runs without arguments
    static let builtins: [(String, Bool)] = [
        ("/clear", true), ("/compact", true), ("/context", true), ("/usage", true), ("/model", true),
        ("/resume", true), ("/rewind", true), ("/simplify", true), ("/code-review", true),
        ("/security-review", true), ("/init", true), ("/memory", true), ("/mcp", true), ("/agents", true),
        ("/hooks", true), ("/permissions", true), ("/status", true), ("/cost", true), ("/doctor", true),
        ("/export", true), ("/config", true), ("/skills", true), ("/plugin", true), ("/run", true),
        ("/verify", true), ("/loop", false), ("/add-dir", false), ("/batch", false), ("/debug", false),
        ("/help", true),
    ]

    static func build(config: AppConfig, cwd: String?) -> [SlashCommand] {
        let fm = FileManager.default
        var discovered: [SlashCommand] = []

        // user level
        discovered += commands(in: CTBPaths.claudeDir.appendingPathComponent("commands"), prefix: nil, source: .user)
        discovered += skills(in: CTBPaths.claudeDir.appendingPathComponent("skills"), prefix: nil, source: .user)

        // project level: cwd and its parents, stopping at $HOME
        if let cwd, !cwd.isEmpty {
            var dir = URL(fileURLWithPath: cwd).standardizedFileURL
            let home = CTBPaths.home.standardizedFileURL.path
            var hops = 0
            while dir.path != home && dir.path != "/" && hops < 12 {
                let dot = dir.appendingPathComponent(".claude")
                if fm.fileExists(atPath: dot.path) {
                    discovered += commands(in: dot.appendingPathComponent("commands"), prefix: nil, source: .project)
                    discovered += skills(in: dot.appendingPathComponent("skills"), prefix: nil, source: .project)
                }
                dir = dir.deletingLastPathComponent()
                hops += 1
            }
        }

        // enabled plugins
        var pluginCommands: [SlashCommand] = []
        for (name, root) in enabledPlugins() {
            pluginCommands += commands(in: root.appendingPathComponent("commands"), prefix: name, source: .plugin)
            pluginCommands += skills(in: root.appendingPathComponent("skills"), prefix: name, source: .plugin)
        }

        var known: [String: SlashCommand] = [:]
        for (n, s) in builtins { known[n] = SlashCommand(name: n, submits: s, source: .builtin) }
        for c in discovered + pluginCommands where known[c.name] == nil || known[c.name]?.source == .builtin {
            known[c.name] = c
        }

        var ordered: [SlashCommand] = []
        var seen = Set<String>()
        let hidden = config.hiddenSet
        func add(_ c: SlashCommand) {
            guard !hidden.contains(c.name), seen.insert(c.name).inserted else { return }
            ordered.append(c)
        }
        for p in config.pinnedList {
            add(known[p] ?? SlashCommand(name: p, submits: true, source: .config))
        }
        // Everything else: yours first (skills, commands, plugins, extras), then built-ins,
        // with the ones you actually use (Claude Code's own usage counts) floating to the front.
        var rest: [SlashCommand] = []
        rest += discovered.sorted(by: { $0.name < $1.name }).map { known[$0.name] ?? $0 }
        rest += pluginCommands.sorted(by: { $0.name < $1.name }).map { known[$0.name] ?? $0 }
        rest += (config.extra ?? []).map { SlashCommand(name: normalizeCommand($0), submits: true, source: .config) }
        rest += builtins.compactMap { known[$0.0] }
        let usage = usageCounts()
        let ranked = rest.enumerated().sorted { a, b in
            let ua = usage[String(a.element.name.dropFirst())] ?? 0
            let ub = usage[String(b.element.name.dropFirst())] ?? 0
            return ua != ub ? ua > ub : a.offset < b.offset
        }
        for (_, c) in ranked { add(c) }
        return ordered
    }

    /// `skillUsage.<name>.usageCount` from ~/.claude.json (Claude Code's own counters).
    private static func usageCounts() -> [String: Int] {
        let url = CTBPaths.claudeDir.deletingLastPathComponent().appendingPathComponent(".claude.json")
        guard let d = try? Data(contentsOf: url),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let usage = o["skillUsage"] as? [String: Any] else { return [:] }
        var out: [String: Int] = [:]
        for (k, v) in usage {
            if let n = (v as? [String: Any])?["usageCount"] as? Int { out[k] = n }
        }
        return out
    }

    // MARK: discovery

    private static func enabledPlugins() -> [(String, URL)] {
        guard let sData = try? Data(contentsOf: CTBPaths.settings),
              let settings = (try? JSONSerialization.jsonObject(with: sData)) as? [String: Any],
              let enabled = settings["enabledPlugins"] as? [String: Any],
              let iData = try? Data(contentsOf: CTBPaths.installedPlugins),
              let installed = (try? JSONSerialization.jsonObject(with: iData)) as? [String: Any],
              let plugins = installed["plugins"] as? [String: Any] else { return [] }
        var out: [(String, URL)] = []
        for (key, on) in enabled where (on as? Bool) == true {
            guard let entries = plugins[key] as? [[String: Any]],
                  let path = entries.first?["installPath"] as? String else { continue }
            let name = String(key.split(separator: "@").first ?? Substring(key))
            out.append((name, URL(fileURLWithPath: path)))
        }
        return out
    }

    /// commands/foo.md -> /foo, commands/git/push.md -> /git:push (plugin: /plugin:foo)
    private static func commands(in dir: URL, prefix: String?, source: SlashCommand.Source) -> [SlashCommand] {
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles]) else { return [] }
        var out: [SlashCommand] = []
        let root = dir.standardizedFileURL.resolvingSymlinksInPath().path
        for case let url as URL in e where url.pathExtension.lowercased() == "md" {
            let full = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard full.hasPrefix(root + "/") else { continue }
            let rel = String(full.dropFirst(root.count + 1).dropLast(3))
            let base = rel.replacingOccurrences(of: "/", with: ":")
            guard !base.isEmpty else { continue }
            let (fm, body) = frontmatter(url)
            if fm["user-invocable"]?.lowercased() == "false" { continue }
            let needsArgs = fm["argument-hint"]?.nilIfBlank != nil || body.contains("$ARGUMENTS") || body.contains("$1")
            let name = "/" + (prefix.map { "\($0):" } ?? "") + base
            out.append(SlashCommand(name: name, submits: !needsArgs, source: source))
        }
        return out
    }

    /// skills/<dir>/SKILL.md -> /<name> (plugin: /plugin:<name>)
    private static func skills(in dir: URL, prefix: String?, source: SlashCommand.Source) -> [SlashCommand] {
        let fmgr = FileManager.default
        guard let entries = try? fmgr.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return [] }
        var out: [SlashCommand] = []
        for e in entries {
            let file = e.appendingPathComponent("SKILL.md")
            guard fmgr.fileExists(atPath: file.path) else { continue }
            let (fm, _) = frontmatter(file)
            if fm["user-invocable"]?.lowercased() == "false" { continue }
            let base = fm["name"]?.nilIfBlank ?? e.lastPathComponent
            let needsArgs = fm["argument-hint"]?.nilIfBlank != nil
            let name = "/" + (prefix.map { "\($0):" } ?? "") + base
            out.append(SlashCommand(name: name, submits: !needsArgs, source: source))
        }
        return out
    }

    /// Top-level `key: value` pairs of a YAML front matter block, plus the start of the body.
    private static func frontmatter(_ url: URL) -> ([String: String], String) {
        guard let h = try? FileHandle(forReadingFrom: url) else { return ([:], "") }
        defer { try? h.close() }
        let data = (try? h.read(upToCount: 16_384)) ?? Data()
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        guard text.hasPrefix("---") else { return ([:], text) }
        var out: [String: String] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst() {
            if line.trimmingCharacters(in: .whitespaces) == "---" { break }
            guard let first = line.first, first != " ", first != "\t", let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let q = value.first, (q == "\"" || q == "'"), value.last == q {
                value = String(value.dropFirst().dropLast())
            }
            out[key] = value
        }
        return (out, text)
    }
}
