import AppKit
import Darwin

// Subprocess pipes and local sockets can close early; fail the write instead of terminating the app.
signal(SIGPIPE, SIG_IGN)

MainActor.assumeIsolated {
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    // Before anything reads a setting: bring them over from the identifier Side Eye used to have.
    LegacySettings.migrateIfNeeded()
    let delegate = AppDelegate()
    application.delegate = delegate
    withExtendedLifetime(delegate) { application.run() }
}
