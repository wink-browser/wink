import AppKit
import Observation

/// The Mac's Reduce Motion (System Settings › Accessibility › Display), which
/// Wink's own movement follows, as Apple's apps do: the aurora around an
/// agent's tab holds still, the eye stops blinking, the agent's cursor appears
/// where it acts instead of gliding there, and what would grow, sweep or slide
/// in fades in instead. Pages follow it themselves (`prefers-reduced-motion`).
@MainActor @Observable
final class Motion {
    static let shared = Motion()
    /// Posted when `reduced` changes, for the layers that move outside SwiftUI.
    nonisolated static let didChange = Notification.Name("WinkMotionDidChange")

    /// Whether Wink holds its movement back now.
    private(set) var reduced: Bool
    /// Development (DebugDriver `reduce-motion on|off|system`): stands in for
    /// the Mac's setting, which a test never changes. nil follows the Mac.
    @ObservationIgnored var override: Bool? {
        didSet { update() }
    }
    @ObservationIgnored private var observer: NSObjectProtocol?

    private init() {
        reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { Motion.shared.update() }
        }
    }

    private func update() {
        let now = override ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard now != reduced else { return }
        reduced = now
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}
