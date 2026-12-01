import AppKit
import ObjectiveC

/// Bridge to the private API that lets an app own the whole Touch Bar no matter which app is frontmost
/// (the same DFRFoundation / NSTouchBar calls Pock and MTMR rely on). Everything is looked up at runtime,
/// so a macOS update that removes a call degrades to a no-op instead of a crash.
enum PrivateTouchBar {
    private static let dfr = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_LAZY)

    private static let presentSelectors = [
        "presentSystemModalTouchBar:placement:systemTrayItemIdentifier:",      // macOS 10.14+
        "presentSystemModalFunctionBar:placement:systemTrayItemIdentifier:",   // 10.12.2 – 10.13
    ]

    static var isAvailable: Bool {
        presentSelectors.contains { class_getClassMethod(NSTouchBar.self, NSSelectorFromString($0)) != nil }
    }

    static var report: String {
        func has(_ cls: AnyClass, _ sel: String) -> String {
            class_getClassMethod(cls, NSSelectorFromString(sel)) != nil ? "yes" : "NO"
        }
        func sym(_ name: String) -> String { (dfr.flatMap { dlsym($0, name) }) != nil ? "yes" : "NO" }
        return """
        DFRFoundation loaded: \(dfr != nil ? "yes" : "NO")
        DFRElementSetControlStripPresenceForIdentifier: \(sym("DFRElementSetControlStripPresenceForIdentifier"))
        DFRSystemModalShowsCloseBoxWhenFrontMost: \(sym("DFRSystemModalShowsCloseBoxWhenFrontMost"))
        +[NSTouchBarItem addSystemTrayItem:]: \(has(NSTouchBarItem.self, "addSystemTrayItem:"))
        +[NSTouchBar presentSystemModalTouchBar:placement:systemTrayItemIdentifier:]: \(has(NSTouchBar.self, presentSelectors[0]))
        +[NSTouchBar minimizeSystemModalTouchBar:]: \(has(NSTouchBar.self, "minimizeSystemModalTouchBar:"))
        +[NSTouchBar dismissSystemModalTouchBar:]: \(has(NSTouchBar.self, "dismissSystemModalTouchBar:"))
        """
    }

    static func setControlStripPresence(_ identifier: NSTouchBarItem.Identifier, _ present: Bool) {
        guard let dfr, let sym = dlsym(dfr, "DFRElementSetControlStripPresenceForIdentifier") else { return }
        typealias Fn = @convention(c) (CFString, Bool) -> Void
        unsafeBitCast(sym, to: Fn.self)(identifier.rawValue as CFString, present)
    }

    static func setShowsCloseBox(_ show: Bool) {
        guard let dfr, let sym = dlsym(dfr, "DFRSystemModalShowsCloseBoxWhenFrontMost") else { return }
        typealias Fn = @convention(c) (Bool) -> Void
        unsafeBitCast(sym, to: Fn.self)(show)
    }

    static func addSystemTrayItem(_ item: NSTouchBarItem) {
        callClass(NSTouchBarItem.self, "addSystemTrayItem:", item)
    }

    static func removeSystemTrayItem(_ item: NSTouchBarItem) {
        callClass(NSTouchBarItem.self, "removeSystemTrayItem:", item)
    }

    /// placement 0 keeps the Control Strip visible on the right; 1 takes the full width.
    static func present(_ bar: NSTouchBar, placement: Int64, trayIdentifier: NSTouchBarItem.Identifier) {
        for name in presentSelectors {
            let sel = NSSelectorFromString(name)
            guard let m = class_getClassMethod(NSTouchBar.self, sel) else { continue }
            typealias Fn = @convention(c) (AnyObject, Selector, NSTouchBar, Int64, NSString) -> Void
            unsafeBitCast(method_getImplementation(m), to: Fn.self)(NSTouchBar.self, sel, bar, placement, trayIdentifier.rawValue as NSString)
            return
        }
    }

    static func minimize(_ bar: NSTouchBar) {
        if !callClass(NSTouchBar.self, "minimizeSystemModalTouchBar:", bar) {
            callClass(NSTouchBar.self, "minimizeSystemModalFunctionBar:", bar)
        }
    }

    static func dismiss(_ bar: NSTouchBar) {
        if !callClass(NSTouchBar.self, "dismissSystemModalTouchBar:", bar) {
            callClass(NSTouchBar.self, "dismissSystemModalFunctionBar:", bar)
        }
    }

    @discardableResult
    private static func callClass(_ cls: AnyClass, _ name: String, _ arg: AnyObject) -> Bool {
        let sel = NSSelectorFromString(name)
        guard let m = class_getClassMethod(cls, sel) else { return false }
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        unsafeBitCast(method_getImplementation(m), to: Fn.self)(cls, sel, arg)
        return true
    }
}
