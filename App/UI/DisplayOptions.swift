import AppKit
import Observation

/// The Mac's Increase Contrast, Reduce Transparency and Differentiate Without
/// Colour (System Settings › Accessibility › Display), which Wink's own
/// surfaces follow as Apple's do: with Increase Contrast its faint lines and
/// fills grow firm and the tab in front is outlined; with Reduce Transparency
/// what it lets show through goes solid; with Differentiate Without Colour
/// what it says by colour it also says by shape. AppKit's materials and
/// controls follow by themselves, and pages do too (`prefers-contrast`,
/// `prefers-reduced-transparency`: Chromium reads the same settings).
@MainActor @Observable
final class DisplayOptions {
    static let shared = DisplayOptions()

    private(set) var increaseContrast: Bool
    private(set) var reduceTransparency: Bool
    private(set) var differentiateWithoutColor: Bool
    @ObservationIgnored private var observer: NSObjectProtocol?

    private init() {
        let workspace = NSWorkspace.shared
        increaseContrast = workspace.accessibilityDisplayShouldIncreaseContrast
        reduceTransparency = workspace.accessibilityDisplayShouldReduceTransparency
        differentiateWithoutColor = workspace.accessibilityDisplayShouldDifferentiateWithoutColor
        observer = workspace.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { DisplayOptions.shared.update() }
        }
    }

    private func update() {
        let workspace = NSWorkspace.shared
        // (Each only when it changed: a view redraws for what it reads.)
        if increaseContrast != workspace.accessibilityDisplayShouldIncreaseContrast {
            increaseContrast.toggle()
        }
        if reduceTransparency != workspace.accessibilityDisplayShouldReduceTransparency {
            reduceTransparency.toggle()
        }
        if differentiateWithoutColor != workspace.accessibilityDisplayShouldDifferentiateWithoutColor {
            differentiateWithoutColor.toggle()
        }
    }
}
