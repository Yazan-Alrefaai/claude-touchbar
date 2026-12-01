import Foundation

/// Live 5-hour / weekly plan usage from Anthropic's OAuth usage endpoint (the numbers /usage shows),
/// authenticated with the login token Claude Code keeps in the macOS Keychain.
///
/// Opt-in (`planUsageFromKeychain` in config.json). The token is read for each request, sent only to
/// api.anthropic.com, never logged or stored, and never refreshed: when it has expired the bar waits
/// for Claude Code to refresh it, so it can never log you out.
final class PlanUsageClient {
    enum Status: Equatable {
        case off, ok, tokenMissing, tokenExpired
        case failed(String)
    }

    struct Snapshot {
        var fiveHour: RateWindow?
        var sevenDay: RateWindow?
        /// Other windows the endpoint reports (e.g. seven_day_opus), already sorted by name.
        var extra: [(name: String, window: RateWindow)]
        var fetchedAt: Date
    }

    private(set) var status: Status = .off
    private(set) var snapshot: Snapshot?
    private var lastAttempt = Date.distantPast
    private var inFlight = false

    /// Every 5 minutes while it works, every 10 when the token is missing or expired; `force` (details opened)
    /// still waits at least a minute between requests.
    func refreshIfDue(force: Bool = false, completion: @escaping () -> Void) {
        guard !inFlight else { return }
        let since = Date().timeIntervalSince(lastAttempt)
        let interval: TimeInterval = force ? 60 : (status == .ok || status == .off ? 300 : 600)
        guard since >= interval else { return }
        lastAttempt = Date()
        inFlight = true
        DispatchQueue.global(qos: .utility).async {
            let (status, snapshot) = Self.fetch()
            DispatchQueue.main.async {
                self.inFlight = false
                self.status = status
                if let snapshot { self.snapshot = snapshot }
                Log.info("plan usage: \(status)")
                completion()
            }
        }
    }

    func disable() {
        status = .off
        snapshot = nil
    }

    // MARK: -

    /// Through /usr/bin/security, which Claude Code itself uses to store the item, so no extra prompt.
    private static func readToken() -> (token: String?, expired: Bool) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { return (nil, false) }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let oauth = o["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty else { return (nil, false) }
        if let exp = (oauth["expiresAt"] as? NSNumber)?.doubleValue, exp / 1000 < Date().timeIntervalSince1970 + 30 {
            return (nil, true)
        }
        return (token, false)
    }

    private static func fetch() -> (Status, Snapshot?) {
        let (token, expired) = readToken()
        if expired { return (.tokenExpired, nil) }
        guard let token else { return (.tokenMissing, nil) }

        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        req.timeoutInterval = 15
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("claude-touchbar/1.1", forHTTPHeaderField: "User-Agent")

        let done = DispatchSemaphore(value: 0)
        var result: (Status, Snapshot?) = (.failed("no response"), nil)
        URLSession.shared.dataTask(with: req) { data, response, error in
            defer { done.signal() }
            if let error { result = (.failed(error.localizedDescription), nil); return }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 { result = (.tokenExpired, nil); return }
            guard code == 200, let data, let parsed = parse(data) else { result = (.failed("HTTP \(code)"), nil); return }
            result = (.ok, parsed)
        }.resume()
        done.wait()
        return result
    }

    /// `{"five_hour": {"utilization": 37.0, "resets_at": "2026-12-01T09:59:59.94+00:00"}, "seven_day": {...}, ...}`
    static func parse(_ data: Data) -> Snapshot? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func window(_ v: Any?) -> RateWindow? {
            guard let d = v as? [String: Any], let u = (d["utilization"] as? NSNumber)?.doubleValue else { return nil }
            return RateWindow(percent: u, resetsAt: (d["resets_at"] as? String).flatMap(parseFlexibleISO))
        }
        var s = Snapshot(fiveHour: window(o["five_hour"]), sevenDay: window(o["seven_day"]), extra: [], fetchedAt: Date())
        for key in o.keys.sorted() where key != "five_hour" && key != "seven_day" {
            if let w = window(o[key]) { s.extra.append((key, w)) }
        }
        return s.fiveHour == nil && s.sevenDay == nil ? nil : s
    }
}

/// ISO-8601 with any number of fractional digits and a numeric offset ("2026-12-01T09:59:59.943648+00:00").
func parseFlexibleISO(_ s: String) -> Date? {
    let stripped = s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: stripped)
}

/// "seven_day_opus" -> "opus week"
func prettyWindowName(_ key: String) -> String {
    var k = key.replacingOccurrences(of: "_", with: " ")
    if k.hasPrefix("seven day ") { k = String(k.dropFirst(10)) + " week" }
    if k.hasPrefix("five hour ") { k = String(k.dropFirst(10)) + " 5h" }
    return k
}
