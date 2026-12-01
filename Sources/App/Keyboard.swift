import AppKit
import ApplicationServices

/// Types into whatever has keyboard focus, via synthetic key events (needs Accessibility permission).
enum Keyboard {
    private static let queue = DispatchQueue(label: "ctb.keyboard")

    static func isTrusted(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }

    /// Unicode events, one character each: independent of the active keyboard layout (Arabic included).
    static func type(_ text: String, thenReturn: Bool) {
        queue.async {
            let src = CGEventSource(stateID: .hidSystemState)
            for ch in text {
                let units = Array(String(ch).utf16)
                for down in [true, false] {
                    guard let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down) else { continue }
                    e.flags = []
                    units.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
                    e.post(tap: .cghidEventTap)
                }
                usleep(2_000)
            }
            if thenReturn {
                usleep(60_000)   // let the TUI's slash menu catch up before Return
                postKey(36)
            }
        }
    }

    static func press(_ key: CGKeyCode) {
        queue.async { postKey(key) }
    }

    private static func postKey(_ key: CGKeyCode) {
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down) else { continue }
            e.flags = []
            e.post(tap: .cghidEventTap)
        }
    }
}

/// Apps that can host a Claude Code session (terminals, editors, the Claude desktop app).
enum HostApps {
    static let known: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders",
        "com.vscodium", "com.todesktop.230313mzl4w4u92", "com.exafunction.windsurf", "dev.warp.Warp-Stable",
        "dev.warp.Warp", "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty",
        "com.github.wez.wezterm", "co.zeit.hyper", "dev.zed.Zed", "com.anthropic.claudefordesktop",
        "com.cmuxterm.app", "com.raphaelamorim.rio", "org.tabby",
    ]

    static func isHost(_ bundleId: String?, extra: Set<String>) -> Bool {
        guard let id = bundleId else { return false }
        return known.contains(id) || extra.contains(id) || id.hasPrefix("com.jetbrains.") || id.hasPrefix("com.google.android.studio")
    }

    /// Brings `bundleId` to the front, then runs `then` once it has focus (or right away if it already does).
    static func focus(_ bundleId: String, then: @escaping () -> Void) {
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleId { then(); return }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first,
              let url = app.bundleURL else { then(); return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: then)
        }
    }
}
