import AppKit
import ObjectiveC
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// A tab of Wink's, dragged by its row: its id, a kind of thing no other app
    /// and no page takes (Resources/Info.plist.in declares it).
    static let winkTab = UTType(exportedAs: "app.wink.browser.tab")
}

/// A tab dragged by its row, in the sidebar or the tab strip. Along its own
/// window's list it moves as it goes (SwiftUI's own drag and drop). Dropped on
/// another window's list, it moves into that window, there. Let go of anywhere
/// else, it goes where it was let go of: over one of Wink's windows, into that
/// one (over its own, it stays); outside Wink, into a window of its own, there,
/// as in Safari and Chrome (a window's only tab takes its window along).
@MainActor
enum TabDrag {
    struct Dragged {
        let tabID: UUID
        var taken = false  // a list of Wink's took it in
        /// Where the pointer held it in its window when the drag began, from
        /// the window's top left.
        var grab: NSPoint?
    }

    /// The tab being dragged, from when its row hands it over until the drag ends.
    private(set) static var dragged: Dragged?

    /// What a row hands SwiftUI when it is dragged: the tab's id, as Wink's own
    /// kind of thing only (a tab dropped into another app or a page is no text).
    static func provider(for tab: Tab) -> NSItemProvider {
        dragged = Dragged(tabID: tab.id)
        let id = Data(tab.id.uuidString.utf8)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.winkTab.identifier, visibility: .all) { done in
            done(id, nil)
            return nil
        }
        return provider
    }

    /// The tab being dragged, and the window it's in now.
    static var draggedTab: (tab: Tab, window: BrowserWindowController)? {
        guard let dragged else { return nil }
        for window in AppDelegate.shared?.windows ?? [] {
            if let tab = window.state.tabs.first(where: { $0.id == dragged.tabID }) { return (tab, window) }
        }
        return nil
    }

    /// A list of Wink's took the tab in: it was dropped on a tab's row.
    static func taken() {
        dragged?.taken = true
    }

    /// The drag began at `point` (on the screen), in `window`.
    static func began(at point: NSPoint, in window: NSWindow?) {
        guard let frame = window?.frame else { return }
        dragged?.grab = NSPoint(x: point.x - frame.minX, y: frame.maxY - point.y)
    }

    /// The drag is over: let go of at `point` (on the screen), and taken by
    /// nothing (`operation` empty) unless a list of Wink's took it in. With the
    /// button still down it was given up (Esc), and the tab stays as it is.
    /// `over` is Wink's window in front at that point, if one of Wink's is.
    static func ended(at point: NSPoint, operation: NSDragOperation, givenUp: Bool, over: BrowserWindowController?) {
        defer { dragged = nil }
        guard let current = dragged, !current.taken, operation.isEmpty, !givenUp,
              let found = draggedTab else { return }
        found.window.tabLetGo(found.tab, at: point, over: over, grab: current.grab)
    }

    /// Whether Wink hears when a tab's drag ends, and keeps a tab's picture
    /// from sliding back to its row when nothing takes it (see watch).
    private(set) static var listening = false
    private(set) static var steady = false
    private static var watched = Set<ObjectIdentifier>()

    /// SwiftUI's hosting view is the source of the drags it starts, and is told
    /// when each one begins and where it ended; its methods can't be overridden
    /// from outside SwiftUI, so for the hosting views that show tabs Wink adds
    /// its own step after SwiftUI's. Only a drag of Wink's tab kind counts there.
    static func watch(_ host: NSView) {
        let kind: AnyClass = type(of: host)
        guard watched.insert(ObjectIdentifier(kind)).inserted else { return }
        let tabKind = NSPasteboard.PasteboardType(UTType.winkTab.identifier)

        let begins = #selector(NSDraggingSource.draggingSession(_:willBeginAt:))
        if let method = class_getInstanceMethod(kind, begins) {
            typealias Begins = @convention(c) (NSObject, Selector, NSDraggingSession, NSPoint) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Begins.self)
            let begun: @convention(block) (NSObject, NSDraggingSession, NSPoint) -> Void = { host, session, point in
                original(host, begins, session, point)
                guard session.draggingPasteboard.types?.contains(tabKind) == true else { return }
                // Let go of where nothing takes it, a tab goes there at once:
                // its picture doesn't first slide back to the row it came from.
                session.animatesToStartingPositionsOnCancelOrFail = false
                let window = (host as? NSView)?.window
                MainActor.assumeIsolated { TabDrag.began(at: point, in: window) }
            }
            // (On this class only: added here if it was the superclass's.)
            class_replaceMethod(kind, begins, imp_implementationWithBlock(begun), method_getTypeEncoding(method))
            steady = true
        }

        let ends = #selector(NSDraggingSource.draggingSession(_:endedAt:operation:))
        guard let method = class_getInstanceMethod(kind, ends) else { return }
        typealias Ended = @convention(c) (NSObject, Selector, NSDraggingSession, NSPoint, NSDragOperation) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Ended.self)
        let ended: @convention(block) (NSObject, NSDraggingSession, NSPoint, NSDragOperation) -> Void = {
            host, session, point, operation in
            original(host, ends, session, point, operation)
            guard session.draggingPasteboard.types?.contains(tabKind) == true else { return }
            let givenUp = NSEvent.pressedMouseButtons & 1 != 0
            MainActor.assumeIsolated {
                TabDrag.ended(at: point, operation: operation, givenUp: givenUp,
                              over: AppDelegate.shared?.browserWindow(at: point))
            }
        }
        class_replaceMethod(kind, ends, imp_implementationWithBlock(ended), method_getTypeEncoding(method))
        listening = true
    }
}

/// A tab's row: it can be dragged (see TabDrag), and a dragged tab can be
/// dropped on it, to go before it; so can a link, words or a file, to open
/// there (see LinkDrop).
struct TabDragging: ViewModifier {
    let tab: Tab
    let controller: BrowserWindowController
    let list: TabList
    @State private var linkOver = false

    func body(content: Content) -> some View {
        content
            .modifier(DropRing(shown: linkOver))
            .onDrag { TabDrag.provider(for: tab) }
            .onDrop(of: [.winkTab] + LinkDrop.kinds,
                    delegate: TabDropDelegate(target: tab, controller: controller, linkOver: $linkOver))
            .modifier(TabRowFrame(id: tab.id, list: list))
    }
}

/// The two lists a window can show its tabs in (Settings › Tabs).
enum TabList { case sidebar, strip }

struct TabDropDelegate: DropDelegate {
    let target: Tab
    let controller: BrowserWindowController
    @Binding var linkOver: Bool

    func validateDrop(info: DropInfo) -> Bool {
        if LinkDrop.carries(info) { return controller.canTakeDrop(on: target) }
        guard let dragged = TabDrag.draggedTab else { return false }
        return dragged.window === controller || controller.canTakeIn(dragged.tab, from: dragged.window)
    }

    func dropEntered(info: DropInfo) {
        if LinkDrop.carries(info) { linkOver = true; return }
        // Along its own window's list, as it goes.
        guard let dragged = TabDrag.draggedTab, dragged.window === controller, dragged.tab.id != target.id else { return }
        withAnimation(.easeOut(duration: 0.15)) { controller.moveTab(dragged.tab, before: target) }
    }

    func dropExited(info: DropInfo) { linkOver = false }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: LinkDrop.carries(info) ? .copy : .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        if LinkDrop.carries(info) {
            linkOver = false
            let target = target, controller = controller
            LinkDrop.items(of: info) { items in controller.openDropped(items, on: target) }
            return true
        }
        guard let dragged = TabDrag.draggedTab else { return false }
        if dragged.window !== controller {
            guard controller.canTakeIn(dragged.tab, from: dragged.window) else { return false }
            controller.takeIn(dragged.tab, from: dragged.window, before: target)
        }
        TabDrag.taken()
        return true
    }
}

/// Where each tab's row is, for a test run's stand-in drags (DebugDriver's
/// "tab-drop"). Off, and nothing measured, unless the debug driver runs.
@MainActor
enum TabRowFrames {
    static let enabled = ProcessInfo.processInfo.environment["WINK_DEBUG_DIR"] != nil
    /// For each list (every window has both, one of them hidden), in SwiftUI's
    /// global space: the window's, with its top left at 0, 0.
    static var frames: [TabList: [UUID: CGRect]] = [:]
}

struct TabRowFrame: ViewModifier {
    let id: UUID
    let list: TabList

    func body(content: Content) -> some View {
        if TabRowFrames.enabled {
            content.background(GeometryReader { proxy in
                let frame = proxy.frame(in: .global)
                Color.clear
                    .onAppear { TabRowFrames.frames[list, default: [:]][id] = frame }
                    .onChange(of: frame) { _, now in TabRowFrames.frames[list, default: [:]][id] = now }
            })
        } else {
            content
        }
    }
}
