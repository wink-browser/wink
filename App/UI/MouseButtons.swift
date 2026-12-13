import AppKit
import SwiftUI

/// The mouse's other buttons, as in Chrome, Firefox and Arc: the middle button closes the tab it is pressed
/// on, opens Back's or Forward's page in a new tab (and a link in one, which is the engine's own doing), and a
/// mouse's Back and Forward buttons go back and forward from anywhere in the window.
@MainActor
enum MouseButtons {
    /// AppKit's numbers for them (the left button is 0, the right 1).
    static let middle = 2, back = 3, forward = 4

    /// Back and Forward over Wink's own parts of the window: the sidebar, the bar along the top, the tabs.
    /// Over the page itself they are the engine's, which goes back or forward when the page lets the button
    /// be (as in Chrome); over Wink's parts nothing else would answer them. They act as the button comes up.
    static func start() {
        NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown, .otherMouseUp]) { event in
            MainActor.assumeIsolated {
                guard event.buttonNumber == back || event.buttonNumber == forward,
                      let controller = event.window?.windowController as? BrowserWindowController,
                      !controller.pageIsUnder(event) else { return event }
                if event.type == .otherMouseUp {
                    if event.buttonNumber == back { controller.goBack() } else { controller.goForward() }
                }
                return nil
            }
        }
    }
}

extension NSEvent {
    /// Whether what is being chosen now (a menu item, a row of a list) was chosen with ⌘ held, which opens it
    /// in a new tab, as in Safari and Chrome. Only the click or key press that chose it counts: AppKit leaves an
    /// item chosen without one (by VoiceOver, Voice Control or AppleScript) whatever event came last, maybe a
    /// ⌘-click from long before. That press is a moment old; an older one chose nothing here.
    @MainActor static var choosingWithCommand: Bool {
        guard let event = NSApp.currentEvent,
              [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .keyDown]
                .contains(event.type),
              ProcessInfo.processInfo.systemUptime - event.timestamp < 1 else { return false }
        return event.modifierFlags.contains(.command)
    }
}

extension View {
    /// The middle button on this tab closes it, as in Chrome, Firefox and Arc.
    func closesOnMiddleClick(_ tab: Tab, controller: BrowserWindowController) -> some View {
        overlay(MiddleClickArea { controller.closeTab(tab) })
    }
}

/// A view laid over a tab that answers to the middle button only: to every other click its hit test says
/// "not here", so the tab beneath takes it as before (a select, a drag, its menu).
struct MiddleClickArea: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> ClickView { ClickView() }

    func updateNSView(_ view: ClickView, context: Context) { view.action = action }

    final class ClickView: NSView {
        var action: (() -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, event.buttonNumber == MouseButtons.middle,
                  [.otherMouseDown, .otherMouseUp, .otherMouseDragged].contains(event.type) else { return nil }
            return super.hitTest(point)
        }

        override func otherMouseDown(with event: NSEvent) {
            guard event.buttonNumber == MouseButtons.middle, let window else { return super.otherMouseDown(with: event) }
            // As in Chrome: it closes when the button comes up still on the tab it went down on.
            while let next = window.nextEvent(matching: [.otherMouseUp, .otherMouseDragged]) {
                guard next.type == .otherMouseUp, next.buttonNumber == MouseButtons.middle else { continue }
                if bounds.contains(convert(next.locationInWindow, from: nil)) { action?() }
                return
            }
        }
    }
}
