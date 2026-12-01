import Foundation

struct TokenTotals: Equatable {
    var input = 0, output = 0, cacheWrite = 0, cacheRead = 0, messages = 0
    /// What these tokens would cost at API list prices (subscriptions don't pay this; it's a value gauge).
    var cost: Double = 0
    var total: Int { input + output + cacheWrite + cacheRead }
}

/// A plan limit Claude Code ran into today (recorded in the transcript when a request is rejected).
struct LimitHit: Equatable {
    var type: String        // five_hour, seven_day, ...
    var resetsAt: Date
    var at: Date
}

struct TodayStats: Equatable {
    var totals = TokenTotals()
    var costBySession: [String: Double] = [:]
    var limitHit: LimitHit?
}

/// API list prices, USD per million tokens (cache writes: 5-minute = 1.25x input, 1-hour = 2x input).
private struct Price { let input: Double, output: Double, cacheRead: Double }

private func apiPrice(_ model: String?) -> Price? {
    guard let m = model?.lowercased(), m != "<synthetic>" else { return nil }
    if m.contains("fable-5-2") || m.contains("mythos-5-2") { return Price(input: 8, output: 40, cacheRead: 0.20) }
    if m.contains("fable") || m.contains("mythos") { return Price(input: 10, output: 50, cacheRead: 1.0) }
    if m.contains("opus-5-5") { return Price(input: 4, output: 20, cacheRead: 0.20) }
    if m.contains("opus-5") || m.contains("opus-4-8") || m.contains("opus-4-7") || m.contains("opus-4-6") || m.contains("opus-4-5") {
        return Price(input: 5, output: 25, cacheRead: 0.50)
    }
    if m.contains("opus") { return Price(input: 15, output: 75, cacheRead: 1.50) }
    if m.contains("sonnet-5-5") { return Price(input: 2, output: 10, cacheRead: 0.10) }
    if m.contains("sonnet-5") { return Price(input: 2, output: 10, cacheRead: 0.20) }
    if m.contains("sonnet") { return Price(input: 3, output: 15, cacheRead: 0.30) }
    if m.contains("haiku-5-5") { return Price(input: 0.10, output: 0.50, cacheRead: 0.01) }
    if m.contains("haiku-4-5") { return Price(input: 1, output: 5, cacheRead: 0.10) }
    if m.contains("haiku") { return Price(input: 0.80, output: 4, cacheRead: 0.08) }
    return nil
}

private func apiCost(model: String?, usage u: [String: Any]) -> Double {
    guard let p = apiPrice(model) else { return 0 }
    var write5m = Double(int(u["cache_creation_input_tokens"])), write1h = 0.0
    if let cc = u["cache_creation"] as? [String: Any] {
        write1h = Double(int(cc["ephemeral_1h_input_tokens"]))
        write5m = Double(int(cc["ephemeral_5m_input_tokens"]))
    }
    var usd = Double(int(u["input_tokens"])) * p.input
        + Double(int(u["output_tokens"])) * p.output
        + Double(int(u["cache_read_input_tokens"])) * p.cacheRead
        + write5m * p.input * 1.25 + write1h * p.input * 2
    if (u["speed"] as? String) == "fast" { usd *= 2 }
    return usd / 1_000_000
}

struct RateWindow: Equatable {
    var percent: Double
    var resetsAt: Date?
}

struct ContextInfo: Equatable {
    var percent: Double
    var used: Int
    var window: Int
    var model: String?
    var fromStatusline: Bool
}

/// One status line JSON as saved by `ctb-hook statusline`.
struct StatusSnapshot {
    var sessionId: String
    var modified: Date
    var contextPercent: Double?
    var contextWindow: Int?
    var contextUsed: Int?
    var modelName: String?
    var modelId: String?
    var costUSD: Double?
    var fiveHour: RateWindow?
    var sevenDay: RateWindow?
}

private func num(_ v: Any?) -> Double? {
    if let n = v as? NSNumber { return n.doubleValue }
    if let s = v as? String { return Double(s) }
    return nil
}

private func int(_ v: Any?) -> Int { Int(num(v) ?? 0) }

private let assistantNeedle = Data(#""type":"assistant""#.utf8)
private let assistantNeedleSpaced = Data(#""type": "assistant""#.utf8)   // pretty-printed JSON

private func isAssistantLine(_ line: Data) -> Bool {
    line.range(of: assistantNeedle) != nil || line.range(of: assistantNeedleSpaced) != nil
}
private let usageNeedle = Data(#""usage""#.utf8)
private let limitNeedle = Data(#""rate_limit_info""#.utf8)

private let isoFractional: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()
private let isoPlain = ISO8601DateFormatter()

private func parseISO(_ s: String) -> Date? { isoFractional.date(from: s) ?? isoPlain.date(from: s) }

// MARK: - status line snapshots (context %, 5h / weekly limits)

enum StatuslineReader {
    static func all() -> [StatusSnapshot] {
        let fm = FileManager.default
        let dir = CTBPaths.statusline
        let urls = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var out: [StatusSnapshot] = []
        for url in urls where url.pathExtension == "json" {
            let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(mod) > 7 * 86_400 { try? fm.removeItem(at: url); continue }
            guard let data = try? Data(contentsOf: url),
                  let snap = parse(data, sessionId: url.deletingPathExtension().lastPathComponent, modified: mod) else { continue }
            out.append(snap)
        }
        return out.sorted { $0.modified > $1.modified }
    }

    static func parse(_ data: Data, sessionId: String, modified: Date) -> StatusSnapshot? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var s = StatusSnapshot(sessionId: sessionId, modified: modified)
        if let cw = o["context_window"] as? [String: Any] {
            s.contextPercent = num(cw["used_percentage"])
            s.contextWindow = num(cw["context_window_size"]).map { Int($0) }
            if let cu = cw["current_usage"] as? [String: Any] {
                s.contextUsed = int(cu["input_tokens"]) + int(cu["cache_creation_input_tokens"]) + int(cu["cache_read_input_tokens"])
            } else if let t = num(cw["total_input_tokens"]) {
                s.contextUsed = Int(t)
            }
        }
        if let m = o["model"] as? [String: Any] {
            s.modelName = m["display_name"] as? String
            s.modelId = m["id"] as? String
        }
        if let c = o["cost"] as? [String: Any] { s.costUSD = num(c["total_cost_usd"]) }
        if let rl = o["rate_limits"] as? [String: Any] {
            s.fiveHour = window(rl["five_hour"])
            s.sevenDay = window(rl["seven_day"])
        }
        return s
    }

    private static func window(_ v: Any?) -> RateWindow? {
        guard let d = v as? [String: Any], let p = num(d["used_percentage"]) else { return nil }
        let reset = num(d["resets_at"]).map { Date(timeIntervalSince1970: $0) }
        if let reset, reset < Date() { return nil }   // window already rolled over: number is stale
        return RateWindow(percent: p, resetsAt: reset)
    }
}

// MARK: - transcript tail (context for sessions without a status line, e.g. the desktop app)

enum TranscriptReader {
    struct LastUsage { var used: Int; var model: String?; var at: Date? }

    static func lastMainUsage(path: String) -> LastUsage? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        var span: UInt64 = 256 * 1024
        while true {
            let start = size > span ? size - span : 0
            try? h.seek(toOffset: start)
            let data = (try? h.readToEnd()) ?? Data()
            var lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
            if start > 0, !lines.isEmpty { lines.removeFirst() }   // partial line
            for line in lines.reversed() {
                if let u = parse(line) { return u }
            }
            if start == 0 || span >= 16 * 1024 * 1024 { return nil }
            span *= 4
        }
    }

    private static func parse(_ line: Data) -> LastUsage? {
        guard isAssistantLine(line), line.range(of: usageNeedle) != nil,
              let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              o["type"] as? String == "assistant",
              (o["isSidechain"] as? Bool) != true,
              let msg = o["message"] as? [String: Any],
              let u = msg["usage"] as? [String: Any] else { return nil }
        let used = int(u["input_tokens"]) + int(u["cache_creation_input_tokens"]) + int(u["cache_read_input_tokens"])
        guard used > 0 else { return nil }   // synthetic / error messages
        return LastUsage(used: used, model: msg["model"] as? String, at: (o["timestamp"] as? String).flatMap(parseISO))
    }
}

/// Context window for a model id when no status line told us. Current Claude models run 1M;
/// older generations (and Haiku 4.5) 200k.
func guessContextWindow(model: String?, used: Int) -> Int {
    let m = (model ?? "").lowercased()
    var window = 1_000_000
    let older = ["claude-3", "claude-2", "haiku-4-5", "sonnet-4-5", "opus-4-5", "opus-4-1", "opus-4-0", "sonnet-4-0",
                 "opus-4-2025", "sonnet-4-2025"]
    if older.contains(where: { m.contains($0) }) && !m.contains("[1m]") { window = 200_000 }
    while used > window { window *= 5 }
    return window
}

// MARK: - tokens used today, across every session and subagent

/// Incrementally tails every transcript touched today; each API response is counted once.
final class TodayTokenCounter {
    private var day = Calendar.current.startOfDay(for: Date())
    private var offsets: [String: UInt64] = [:]
    private var remainders: [String: Data] = [:]
    private var byMessage: [String: (usage: TokenTotals, session: String)] = [:]
    private var limitHit: LimitHit?

    func scan() -> TodayStats {
        let start = Calendar.current.startOfDay(for: Date())
        if start != day {
            day = start; offsets = [:]; remainders = [:]; byMessage = [:]; limitHit = nil
        }
        for (url, size) in candidates(since: start) { consume(url, size: size, since: start) }
        var stats = TodayStats()
        for (v, session) in byMessage.values {
            stats.totals.input += v.input; stats.totals.output += v.output
            stats.totals.cacheWrite += v.cacheWrite; stats.totals.cacheRead += v.cacheRead
            stats.totals.cost += v.cost
            stats.costBySession[session, default: 0] += v.cost
        }
        stats.totals.messages = byMessage.count
        if let hit = limitHit, hit.resetsAt > Date() { stats.limitHit = hit }
        return stats
    }

    /// .../<project>/<session>.jsonl, or .../<project>/<session>/subagents/agent-x.jsonl for subagents.
    private static func sessionId(for url: URL) -> String {
        let parent = url.deletingLastPathComponent()
        if parent.lastPathComponent == "subagents" { return parent.deletingLastPathComponent().lastPathComponent }
        return url.deletingPathExtension().lastPathComponent
    }

    private func candidates(since start: Date) -> [(URL, UInt64)] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey]
        guard let e = FileManager.default.enumerator(at: CTBPaths.projects, includingPropertiesForKeys: keys,
                                                     options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var out: [(URL, UInt64)] = []
        for case let url as URL in e {
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if v.isDirectory == true {
                let n = url.lastPathComponent
                if n == "tool-results" || n == "memory" { e.skipDescendants() }
                continue
            }
            guard url.pathExtension == "jsonl", let mod = v.contentModificationDate, mod >= start else { continue }
            out.append((url, UInt64(v.fileSize ?? 0)))
        }
        return out
    }

    private func consume(_ url: URL, size: UInt64, since start: Date) {
        let key = url.path
        var offset = offsets[key] ?? 0
        if size < offset { offset = 0; remainders[key] = nil }   // rewritten
        guard size > offset, let h = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? h.close() }
        try? h.seek(toOffset: offset)
        guard let chunk = try? h.read(upToCount: Int(size - offset)), !chunk.isEmpty else { return }
        offsets[key] = offset + UInt64(chunk.count)

        var buf = remainders[key] ?? Data()
        buf.append(chunk)
        let session = Self.sessionId(for: url)
        var lineStart = buf.startIndex
        while let nl = buf[lineStart...].firstIndex(of: 0x0A) {
            handle(buf[lineStart..<nl], since: start, session: session)
            lineStart = buf.index(after: nl)
        }
        remainders[key] = lineStart < buf.endIndex ? Data(buf[lineStart...]) : nil
    }

    private func handle(_ line: Data, since start: Date, session: String) {
        guard line.count > 64 else { return }
        let hasLimit = line.range(of: limitNeedle) != nil
        let hasUsage = isAssistantLine(line) && line.range(of: usageNeedle) != nil
        guard hasLimit || hasUsage,
              let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let ts = (o["timestamp"] as? String).flatMap(parseISO), ts >= start else { return }

        if hasLimit,
           let info = (o["apiErrorParams"] as? [String: Any])?["rate_limit_info"] as? [String: Any],
           (info["status"] as? String) == "rejected", let reset = num(info["resetsAt"]) {
            let hit = LimitHit(type: (info["rateLimitType"] as? String) ?? "limit",
                               resetsAt: Date(timeIntervalSince1970: reset), at: ts)
            if limitHit.map({ hit.at > $0.at }) ?? true { limitHit = hit }
        }

        guard hasUsage, o["type"] as? String == "assistant",
              let msg = o["message"] as? [String: Any],
              let u = msg["usage"] as? [String: Any] else { return }
        let id = (msg["id"] as? String) ?? (o["uuid"] as? String) ?? UUID().uuidString
        let key = id + "|" + ((o["requestId"] as? String) ?? "")
        let usage = TokenTotals(input: int(u["input_tokens"]), output: int(u["output_tokens"]),
                                cacheWrite: int(u["cache_creation_input_tokens"]),
                                cacheRead: int(u["cache_read_input_tokens"]), messages: 1,
                                cost: apiCost(model: msg["model"] as? String, usage: u))
        byMessage[key] = (usage, session)
    }
}

// MARK: - formatting

func compactTokens(_ n: Int) -> String {
    let d = Double(n)
    switch n {
    case ..<1_000: return "\(n)"
    case ..<10_000: return String(format: "%.1fk", d / 1e3)
    case ..<1_000_000: return String(format: "%.0fk", d / 1e3)
    case ..<10_000_000: return String(format: "%.2fM", d / 1e6)
    case ..<100_000_000: return String(format: "%.1fM", d / 1e6)
    case ..<1_000_000_000: return String(format: "%.0fM", d / 1e6)
    default: return String(format: "%.2fB", d / 1e9)
    }
}

func compactDollars(_ usd: Double) -> String {
    switch usd {
    case ..<10: return String(format: "$%.2f", usd)
    case ..<1_000: return String(format: "$%.0f", usd)
    default: return String(format: "$%.1fk", usd / 1_000)
    }
}

func compactDuration(_ seconds: Double) -> String {
    let s = Int(max(0, seconds))
    if s < 60 { return "\(s)s" }
    if s < 3_600 { return String(format: "%d:%02d", s / 60, s % 60) }
    return String(format: "%dh %02dm", s / 3_600, (s % 3_600) / 60)
}

func untilString(_ date: Date?) -> String? {
    guard let date else { return nil }
    let s = date.timeIntervalSinceNow
    if s <= 0 { return "now" }
    if s < 3_600 { return "in \(Int(s / 60))m" }
    if s < 86_400 { return "in \(Int(s / 3_600))h \(Int(s.truncatingRemainder(dividingBy: 3_600) / 60))m" }
    let f = DateFormatter()
    f.dateFormat = "EEE HH:mm"
    return f.string(from: date)
}
