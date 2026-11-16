import Foundation

/// Whether Henge is in front. SwiftUI's scenePhase and the app delegate write it; the download
/// queue reads it, because a transfer that finishes while Henge is hidden must not start the
/// macOS restore by itself.
enum AppActivity {
    private static let lock = NSLock()
    private static var active = true

    static var isActive: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return active
        }
        set {
            lock.lock()
            active = newValue
            lock.unlock()
        }
    }
}
