import AppKit

let arguments = CommandLine.arguments

if arguments.contains("--probe") {
    print(PrivateTouchBar.report)
    exit(PrivateTouchBar.isAvailable ? 0 : 1)
}

if arguments.contains("--snapshot") {
    print(Diagnostics.snapshot())
    exit(0)
}

if arguments.contains("--parse-usage") {
    print(Diagnostics.parseUsage(FileHandle.standardInput.readDataToEndOfFile()))
    exit(0)
}

// Testing aid: `ClaudeTouchBar --post details|hide|present` pokes the running instance.
if let i = arguments.firstIndex(of: "--post"), i + 1 < arguments.count {
    DistributedNotificationCenter.default().postNotificationName(debugNotification, object: arguments[i + 1],
                                                                  userInfo: nil, deliverImmediately: true)
    exit(0)
}

// One instance only (a second launch from Finder/login just exits).
if let id = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0 != NSRunningApplication.current }) {
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
