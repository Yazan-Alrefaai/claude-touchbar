import Foundation

/// Reads the per-session state files written by `ctb-hook event`.
final class SessionStore {
    private(set) var sessions: [SessionState] = []
    private var signature = ""

    /// Re-reads ~/.claude/touchbar/sessions. Returns true when something changed.
    @discardableResult
    func reload() -> Bool {
        let fm = FileManager.default
        let dir = CTBPaths.sessions
        let now = Date().timeIntervalSince1970
        var list: [SessionState] = []
        let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in names where name.hasSuffix(".json") && !name.hasPrefix(".") {
            let url = dir.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let s = try? JSONDecoder().decode(SessionState.self, from: data) else { continue }
            let age = now - s.updatedAt
            if age > 7 * 86_400 {   // sessions that never sent SessionEnd (crash, kill -9)
                try? fm.removeItem(at: url)
                try? fm.removeItem(at: dir.appendingPathComponent(".\(name.dropLast(5)).lock"))
                continue
            }
            if age > 12 * 3_600 { continue }
            list.append(s)
        }
        list.sort { $0.updatedAt > $1.updatedAt }
        let sig = list.map { "\($0.sessionId):\($0.updatedAt)" }.joined(separator: "|")
        let changed = sig != signature
        signature = sig
        sessions = list
        return changed
    }

    /// The phase to display, aging out states whose session went quiet (closed terminal, crash).
    static func effectivePhase(_ s: SessionState, now: Double) -> SessionPhase {
        let age = now - s.updatedAt
        switch s.phase {
        case .thinking, .tool, .compacting: return age > 45 * 60 ? .idle : s.phase
        case .waiting: return age > 60 * 60 ? .idle : .waiting
        case .done, .error: return age > 20 * 60 ? .idle : s.phase
        case .idle: return .idle
        }
    }

    private static func rank(_ p: SessionPhase) -> Int {
        switch p {
        case .waiting: return 0
        case .thinking, .tool, .compacting: return 1
        case .error: return 2
        case .done: return 3
        case .idle: return 4
        }
    }

    /// Most relevant first: needs-you, then working, then just finished; newest wins ties.
    func ranked(now: Double) -> [SessionState] {
        sessions.sorted { a, b in
            let ra = Self.rank(Self.effectivePhase(a, now: now)), rb = Self.rank(Self.effectivePhase(b, now: now))
            return ra != rb ? ra < rb : a.updatedAt > b.updatedAt
        }
    }

    func primary(now: Double) -> SessionState? { ranked(now: now).first }

    func activeCount(now: Double) -> Int {
        sessions.filter {
            let p = Self.effectivePhase($0, now: now)
            return p.isWorking || p == .waiting
        }.count
    }
}
