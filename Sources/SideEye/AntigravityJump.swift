import AppKit
import ApplicationServices

/// Opens one chat in Antigravity.
///
/// Antigravity has no link, launch option or command that opens a chat. Its sidebar does list its chats
/// as links, each holding the chat's name in its address, and macOS Accessibility lets another app
/// press one. Side Eye does that if you have allowed it to; otherwise it brings Antigravity forward and
/// you pick the chat yourself. A chat Antigravity does not show in its sidebar cannot be pressed.
enum AntigravityJump {
    static var isAllowed: Bool { AXIsProcessTrusted() }

    /// Asks for the permission. macOS shows its own request only while it has no entry for Side Eye, and
    /// it keeps an entry it no longer honours: one left by a build with another signature, such as an
    /// ad-hoc build from before releases were signed, shows as switched on in Privacy settings while
    /// Side Eye is refused. So Side Eye's own entry is cleared first, and macOS asks afresh.
    @MainActor
    static func askForAccess() {
        guard !isAllowed else { return }
        if let id = Bundle.main.bundleIdentifier {
            let reset = Process()
            reset.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            reset.arguments = ["reset", "Accessibility", id]
            reset.standardOutput = FileHandle.nullDevice
            reset.standardError = FileHandle.nullDevice
            if (try? reset.run()) != nil { reset.waitUntilExit() }
        }
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    /// Brings Antigravity forward and, where Side Eye may, shows `chat` in it. False if Antigravity is
    /// not installed.
    @MainActor
    static func open(_ chat: String) -> Bool {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: AntigravityStore.bundleID) else { return false }
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        guard isAllowed, AntigravityStore.isChatID(chat) else { return true }
        queue.async {
            wanted.chat = chat
            press(chat, attempt: 0)
        }
        return true
    }

    /// The chat a sidebar link leads to: its address ends in `/c/` and the chat's name.
    static func chat(of link: URL) -> String? {
        let parts = link.pathComponents
        guard parts.count >= 2, parts[parts.count - 2] == "c" else { return nil }
        let id = parts[parts.count - 1].lowercased()
        return AntigravityStore.isChatID(id) ? id : nil
    }

    // MARK: Pressing the row

    private final class Wanted: @unchecked Sendable { var chat: String? }
    /// The chat asked for last. Only read and written on `queue`.
    private static let wanted = Wanted()
    private static let queue = DispatchQueue(label: "SideEye.antigravity-jump", qos: .userInitiated)
    /// How long to wait before looking again while Antigravity has no chat rows to show: it is starting,
    /// or opening its window.
    private static let waits: [TimeInterval] = [0.3, 0.6, 1.2, 2.4]

    private static func press(_ chat: String, attempt: Int) {
        // A newer request takes over, so an old one never pulls Antigravity back to its chat.
        guard wanted.chat == chat else { return }
        let rows = NSRunningApplication.runningApplications(withBundleIdentifier: AntigravityStore.bundleID).first
            .map { self.rows(in: $0.processIdentifier) } ?? []
        if let row = rows.first(where: { $0.chat == chat.lowercased() }) {
            AXUIElementPerformAction(row.element, kAXPressAction as CFString)
        } else if rows.isEmpty, attempt < waits.count {
            queue.asyncAfter(deadline: .now() + waits[attempt]) { press(chat, attempt: attempt + 1) }
        }
    }

    /// Every chat row in Antigravity's windows.
    private static func rows(in process: pid_t) -> [(chat: String, element: AXUIElement)] {
        let app = AXUIElementCreateApplication(process)
        AXUIElementSetMessagingTimeout(app, 0.6)
        // Antigravity's window is a web page, which describes itself to Accessibility only once asked.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var windows: CFTypeRef?
        AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
        var found: [(chat: String, element: AXUIElement)] = []
        var left = 8_000
        func walk(_ element: AXUIElement, depth: Int) {
            guard depth < 80, left > 0 else { return }
            left -= 1
            var values: CFArray?
            let names = [kAXURLAttribute, kAXChildrenAttribute] as CFArray
            guard AXUIElementCopyMultipleAttributeValues(element, names, [], &values) == .success,
                  let values = values as? [Any], values.count == 2 else { return }
            if let link = values[0] as? URL, let chat = chat(of: link) { found.append((chat, element)) }
            for child in values[1] as? [AXUIElement] ?? [] { walk(child, depth: depth + 1) }
        }
        for window in windows as? [AXUIElement] ?? [] { walk(window, depth: 0) }
        return found
    }
}
