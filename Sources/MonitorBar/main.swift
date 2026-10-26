import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = MenuBarController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        MonitorViewModel.forceEnableDisplay(DisplayScanner.persistedBuiltinID)
    }
}

// Also restore built-in display on SIGTERM / SIGINT so launchd restarts or logouts never leave it disabled
signal(SIGTERM) { _ in
    MonitorViewModel.forceEnableDisplay(DisplayScanner.persistedBuiltinID)
    exit(0)
}
signal(SIGINT) { _ in
    MonitorViewModel.forceEnableDisplay(DisplayScanner.persistedBuiltinID)
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
