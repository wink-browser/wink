import AppKit
import ObjectiveC
import os

/// Development (DebugDriver `display-option`): stands in for the Mac's
/// Accessibility › Display settings (Increase Contrast, Reduce Transparency…)
/// inside this copy of Wink only. AppKit's getters are where both Wink and
/// Chromium read them, so a test sees what Wink and a page make of a setting
/// without changing the Mac's; the change is then announced as the Mac
/// announces its own.
enum DisplayOptionsStandIn {
    /// The getters stood in for, and what they say (none: the Mac's).
    private static let values = OSAllocatedUnfairLock(initialState: [String: Bool]())
    private static let installed = OSAllocatedUnfairLock(initialState: Set<String>())

    /// The names a test uses, and the getter each stands for.
    static let getters = [
        "contrast": "accessibilityDisplayShouldIncreaseContrast",
        "transparency": "accessibilityDisplayShouldReduceTransparency",
        "differentiate": "accessibilityDisplayShouldDifferentiateWithoutColor",
        "invert": "accessibilityDisplayShouldInvertColors",
        "motion": "accessibilityDisplayShouldReduceMotion",
    ]

    /// `value` nil follows the Mac again.
    @MainActor static func set(_ name: String, _ value: Bool?) {
        guard let getter = getters[name] else { return }
        install(getter)
        values.withLock { $0[getter] = value }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                   object: NSWorkspace.shared)
    }

    private static func install(_ getter: String) {
        let selector = NSSelectorFromString(getter)
        guard installed.withLock({ $0.insert(getter).inserted }),
              let method = class_getInstanceMethod(NSWorkspace.self, selector) else { return }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        let original = unsafeBitCast(method_getImplementation(method), to: Getter.self)
        let replacement: @convention(block) (AnyObject) -> Bool = { workspace in
            values.withLock { $0[getter] } ?? original(workspace, selector)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }
}
