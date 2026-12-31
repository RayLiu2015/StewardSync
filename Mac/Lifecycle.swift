import SwiftUI
import AppKit

@MainActor final class Lifecycle: NSObject, NSApplicationDelegate {
    var prepareForExit: (() -> Void)?
    var showHome: (() -> Void)?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        prepareForExit?()
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Login starts the receiver without a window. SwiftUI has not created
        // an NSWindow yet, so ordering an existing window is insufficient.
        if let showHome {
            DispatchQueue.main.async { showHome() }
            return false
        }
        return true
    }
}
