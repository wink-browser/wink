import AppKit
import ObjectiveC

/// A headless Wink (DebugDriver.isHeadless) shows no window: the engine's own
/// windows (Chromium's picture-in-picture window, a `NativeWidgetMac…`
/// window) are clear and let the pointer through from the moment they are
/// ordered in, and stay so whatever alpha Chromium gives them later. Wink's
/// own windows are made so where they're made.
///
/// Wink's own windows still count as seen, as a window on screen does. The
/// Mac takes a clear window for unseen once it's reordered (and every window
/// while the display sleeps), and Chromium then holds its pages hidden: a page
/// loaded there never draws, and Chromium drops a page's clicks and keys until
/// it has drawn once.
extension NSWindow {
    private static var keepingClear = false

    static func keepEngineWindowsClear() {
        guard !keepingClear else { return }
        keepingClear = true
        swap(#selector(NSWindow.order(_:relativeTo:)), #selector(NSWindow.wink_order(_:relativeTo:)))
        swap(#selector(setter: NSWindow.alphaValue), #selector(NSWindow.wink_setAlphaValue(_:)))
        swap(#selector(getter: NSWindow.occlusionState), #selector(getter: NSWindow.wink_occlusionState))
    }

    private static func swap(_ original: Selector, _ replacement: Selector) {
        guard let from = class_getInstanceMethod(NSWindow.self, original),
              let to = class_getInstanceMethod(NSWindow.self, replacement) else { return }
        method_exchangeImplementations(from, to)
    }

    private var isEngineWindow: Bool { NSStringFromClass(type(of: self)).hasPrefix("NativeWidgetMac") }

    /// (Swapped with `order(_:relativeTo:)`: calling it calls AppKit's.)
    @objc private dynamic func wink_order(_ place: NSWindow.OrderingMode, relativeTo other: Int) {
        if place != .out, isEngineWindow {
            wink_setAlphaValue(0)
            ignoresMouseEvents = true
        }
        wink_order(place, relativeTo: other)
    }

    /// (Swapped with the `alphaValue` setter: calling it calls AppKit's.)
    @objc private dynamic func wink_setAlphaValue(_ value: CGFloat) {
        wink_setAlphaValue(isEngineWindow ? 0 : value)
    }

    /// (Swapped with the `occlusionState` getter: reading it reads AppKit's.)
    @objc private dynamic var wink_occlusionState: NSWindow.OcclusionState {
        isEngineWindow ? wink_occlusionState : .visible
    }
}
