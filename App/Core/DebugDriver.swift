import AppKit
import MediaPlayer
import SwiftUI
import CoreGraphics
import UniformTypeIdentifiers
import WinkEngine

/// Development-only automation hooks, enabled with WINK_DEBUG_DIR=<dir>.
///   kill -USR1 <pid>  → writes window snapshots to <dir>/window-N.png
///   kill -USR2 <pid>  → runs commands listed in <dir>/commands.txt (and removes the file: read)
/// Never active in normal launches.
@MainActor
final class DebugDriver {
    static let shared = DebugDriver()

    /// An invisible instance that never activates or shows windows: a private
    /// headless browser for an agent (WINK_HEADLESS=1, started by
    /// `wink-mcp --headless`), or a test instance (WINK_DEBUG_HEADLESS=1 with
    /// WINK_DEBUG_DIR) running next to the user's own Wink.
    nonisolated static let isHeadless: Bool = isAgentHeadless || {
        let env = ProcessInfo.processInfo.environment
        return env["WINK_DEBUG_DIR"] != nil && env["WINK_DEBUG_HEADLESS"] == "1"
    }()

    /// A private headless Wink that `wink-mcp --headless` started for one agent:
    /// a throwaway profile nobody watches, so its prompts answer themselves.
    nonisolated static let isAgentHeadless: Bool = ProcessInfo.processInfo.environment["WINK_HEADLESS"] == "1"
    private var sources: [DispatchSourceSignal] = []
    private var directory: URL?
    /// The menu item a key press last set off, to say which item took it ("key", "menu-key", "menu-chars").
    private var performedItem = ""

    private static let copiesPasteboard = "app.wink.browser.test.copies-\(getpid())"
    /// The button a test picks in the next question a headless Wink would have asked ("alert-answer").
    private var alertAnswer: String?
    /// For a hidden Wink: the app that opens each kind of link ("other-app kind=Name").
    private var otherApps: [String: String] = [:]

    /// Stands in for showing an alert in a headless Wink: the question lands in
    /// alert.txt, and the answer is the button a test named, else the last one.
    func answer(_ alert: NSAlert) -> String {
        let titles = alert.buttons.map(\.title)
        let chosen = alertAnswer.flatMap { wanted in titles.first { $0 == wanted } } ?? titles.last ?? ""
        alertAnswer = nil
        write(([alert.messageText, alert.informativeText] + titles.map { "[\($0)]" } + ["answer=\(chosen)"])
            .joined(separator: "\n"), to: "alert.txt")
        return chosen
    }

    /// A drag brought over a tab's row (or, for "new", the New Tab row; for
    /// "address", the address bar on screen) and let go of there, through the window's own drop handling: AppKit's drop
    /// methods, called as a drag calls them, on the view AppKit would pick
    /// (SwiftUI gives each part of a list that takes drops a view of its own),
    /// with a stand-in for the drag. What it carries is on `items`: the tab being
    /// dragged (TabDrag), or links, words and files (LinkDrop). No drag session
    /// starts, so nothing takes the Mac's mouse, and the stand-in's pasteboard is
    /// one of this copy's own.
    private func standInDrop(on title: String, in window: BrowserWindowController, carrying items: [NSPasteboardItem],
                             fromThatBar: Bool = false, then report: @escaping (String) -> Void) {
        guard let shown = window.window, let content = shown.contentView else { return report("no window") }
        guard !items.isEmpty else { return report("nothing dragged") }
        let point: NSPoint
        var addressBar: AddressBarView?
        if title == "address" {
            // The address bar of the tabs' placement, the one on screen.
            func bars(in view: NSView) -> [AddressBarView] {
                ((view as? AddressBarView).map { [$0] } ?? []) + view.subviews.flatMap(bars)
            }
            guard let bar = bars(in: content.superview ?? content).first(where: {
                $0.placement == WinkSettings.shared.tabPlacement && !$0.isHiddenOrHasHiddenAncestor
            }) else { return report("no address bar") }
            addressBar = bar
            point = bar.convert(NSPoint(x: bar.bounds.midX, y: bar.bounds.midY), to: nil)
        } else {
            let place = title == "new" ? window.newTabRowID : window.state.tabs.last(where: { $0.displayTitle == title })?.id
            guard let place, let row = TabRowFrames.frames[window.root.tabList]?[place] else { return report("no row") }
            point = content.convert(NSPoint(x: row.midX, y: content.isFlipped ? row.midY : content.bounds.height - row.midY), to: nil)
        }
        // (The whole window, titlebar too: whatever is in front there gets it, as with AppKit's own drags.)
        let host = content.superview ?? content
        // As AppKit picks a drag's destination: the frontmost, deepest view under
        // the point that is signed up for one of the drag's kinds (or one they belong to).
        let kinds = Set(items.flatMap(\.types).compactMap { UTType($0.rawValue) })
        func takes(_ registered: NSPasteboard.PasteboardType) -> Bool {
            guard let type = UTType(registered.rawValue) else { return false }
            return kinds.contains { $0.conforms(to: type) }
        }
        func destinations(in view: NSView) -> [NSView] {
            var found: [NSView] = []
            if !view.isHiddenOrHasHiddenAncestor, view.convert(view.bounds, to: nil).contains(point),
               view.registeredDraggedTypes.contains(where: takes) { found.append(view) }
            for sub in view.subviews { found += destinations(in: sub) }
            return found
        }
        let found = destinations(in: host)
        // (Which views were under the point, front last, and where: for when a drop lands somewhere unexpected.)
        write(found.map { "\(type(of: $0)) \(NSStringFromRect($0.convert($0.bounds, to: nil)))" }.joined(separator: "\n")
              + "\npoint \(NSStringFromPoint(point))", to: "drop-views.txt")
        guard let destination = found.last as? NSDraggingDestination else {
            return report("nothing there takes it (Wink's tab kind declared: \(UTType(UTType.winkTab.identifier) != nil))")
        }
        // (A pasteboard of its own for each drag: what was dropped is read from it after the drop.)
        let board = NSPasteboard(name: NSPasteboard.Name("app.wink.browser.debug.drag-" + UUID().uuidString))
        board.clearContents()
        board.writeObjects(items)
        let drag = StandInDrag(window: shown, location: point, pasteboard: board)
        if fromThatBar { drag.source = addressBar }  // (dragged out of that same bar: its own page's link)
        let entered = destination.draggingEntered?(drag) ?? []
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {  // (it lingers over the row a moment)
            let updated = destination.draggingUpdated?(drag) ?? []
            var taken = false
            if updated.isEmpty {
                destination.draggingExited?(drag)  // (refused: AppKit doesn't let go of it there)
            } else {
                taken = (destination.prepareForDragOperation?(drag) ?? true) && (destination.performDragOperation?(drag) ?? false)
                destination.concludeDragOperation?(drag)
            }
            destination.draggingEnded?(drag)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { board.releaseGlobally() }
            report("entered=\(entered.rawValue) updated=\(updated.rawValue) taken=\(taken)")
        }
    }

    /// What a stand-in drag carries for "link-drop": "url <address>" (a link,
    /// as a page's is dragged: the address, and as text), "text <words>",
    /// "file <path>" (as Finder gives it), "pagefile <path>" (a page's link to a file of the Mac's,
    /// as Chromium gives it: the file's kind too, and its mark on a drag a page
    /// started), or several of one kind, separated by " | ".
    private func carried(_ argument: String) -> [NSPasteboardItem] {
        let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return [] }
        return parts[1].components(separatedBy: " | ").map { value in
            let item = NSPasteboardItem()
            switch parts[0] {
            case "url":
                item.setString(value, forType: .URL)
                item.setString(value, forType: .string)
            case "file":  // (as Finder gives it: the file's reference, file:///.file/id=…, where it has one)
                let file = NSURL(fileURLWithPath: value)
                let reference = file.perform(#selector(NSURL.fileReferenceURL))?.takeUnretainedValue() as? NSURL
                item.setString(reference?.absoluteString ?? file.absoluteString ?? value, forType: .fileURL)
            case "pagefile":
                let address = URL(fileURLWithPath: value).absoluteString
                item.setString(address, forType: .fileURL)
                item.setString(address, forType: .URL)
                item.setString(address, forType: .string)
                item.setData(Data(), forType: NSPasteboard.PasteboardType(LinkDrop.pageMark.identifier))
            default:
                item.setString(value, forType: .string)
            }
            return item
        }
    }

    /// What an accessibility element says to that question ("accessibilityRole"), asked as AppKit asks it, by
    /// its selector: SwiftUI's elements answer without declaring the protocol. (Nil if it doesn't answer.)
    private func said(_ object: NSObject, _ question: String) -> Any? {
        object.responds(to: NSSelectorFromString(question)) ? object.value(forKey: question) : nil
    }

    /// A window's controls as VoiceOver finds them: AppKit's own, and what SwiftUI's hosting views hold
    /// (SwiftUI makes its elements only while the app's AXEnhancedUserInterface is on, as VoiceOver sets it:
    /// see "ax"). Never a page's: Chromium turns its accessibility on, for good, once anything asks its view,
    /// so the walk goes down the views themselves (asking nothing) until it reaches a hosting view.
    private func accessibleControls(in window: NSWindow) -> [NSObject] {
        var found: [NSObject] = []
        var seen = Set<ObjectIdentifier>()
        func views(_ view: NSView) {
            if view is WinkWebView || view.isHidden { return }
            // (An AppKit control's element is its cell: the view itself is no element.)
            if view is NSControl, let element = NSAccessibility.unignoredDescendant(of: view) as? NSObject,
               seen.insert(ObjectIdentifier(element)).inserted {
                found.append(element)
            } else if !(view is NSControl), view.isAccessibilityElement(), seen.insert(ObjectIdentifier(view)).inserted {
                found.append(view)  // (a view that is an element itself: the lock at the start of the address)
            }
            if NSStringFromClass(type(of: view)).contains("HostingView") {
                nodes(view, depth: 0)
            } else {
                view.subviews.forEach(views)
            }
        }
        func holdsPage(_ view: NSView) -> Bool { view is WinkWebView || view.subviews.contains(where: holdsPage) }
        func nodes(_ object: NSObject, depth: Int) {
            guard depth < 80 else { return }
            for child in said(object, "accessibilityChildren") as? [Any] ?? [] {
                guard let child = child as? NSObject, seen.insert(ObjectIdentifier(child)).inserted else { continue }
                if let view = child as? NSView, holdsPage(view) {
                    views(view)  // (a page inside: down the views again, asking nothing)
                } else {
                    found.append(child)
                    nodes(child, depth: depth + 1)
                }
            }
        }
        if let frame = window.contentView?.superview { views(frame) }
        return found
    }

    /// "button "Page a" value="Playing sound" selected actions=Close Tab,Mute Tab": an element as VoiceOver reads
    /// it ("subrole=AXCloseButton" for the window's own buttons, which VoiceOver names by that).
    private func spoken(_ object: NSObject, texts: Bool = false) -> (role: String, name: String, line: String)? {
        guard let role = said(object, "accessibilityRole") as? String else { return nil }
        var roles = ["AXButton": "button", "AXCheckBox": "checkbox", "AXRadioButton": "radio", "AXPopUpButton": "popup",
                     "AXMenuButton": "menubutton", "AXLink": "link", "AXTextField": "textfield", "AXComboBox": "combobox",
                     "AXImage": "image", "AXDisclosureTriangle": "disclosure"]
        if texts { roles["AXStaticText"] = "text" }  // (a window of words, the Privacy Report's: what it says too)
        guard let kind = roles[role] else { return nil }
        let name = (said(object, "accessibilityLabel") as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (said(object, "accessibilityTitle") as? String) ?? ""
        var line = "\(kind) \"\(name)\""
        if let value = said(object, "accessibilityValue") as? String, !value.isEmpty { line += " value=\"\(value)\"" }
        if (said(object, "isAccessibilitySelected") as? Bool) == true { line += " selected" }
        if let subrole = said(object, "accessibilitySubrole") as? String, ["AXCloseButton", "AXMinimizeButton", "AXZoomButton",
            "AXFullScreenButton"].contains(subrole) { line += " subrole=\(subrole)" }
        let actions = (said(object, "accessibilityCustomActions") as? [NSAccessibilityCustomAction] ?? []).map(\.name)
        if !actions.isEmpty { line += " actions=\(actions.joined(separator: ","))" }
        return (kind, name, line)
    }

    private func write(_ text: String, to name: String) {
        guard let directory else { return }
        try? text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    /// A mouse event at a point of the window (from its top-left), through the
    /// app's own event dispatch, as the window server would hand it over.
    private func mouse(_ type: NSEvent.EventType, at numbers: [Double], clicks: Int = 1,
                       modifiers: NSEvent.ModifierFlags = [], button: Int? = nil, in controller: BrowserWindowController?) {
        guard let controller, let browserWindow = controller.window, numbers.count >= 2 else { return }
        // Like the window server: a child window over the spot (the address
        // bar's suggestions, the command bar) gets the event, else the window.
        let screen = browserWindow.convertPoint(toScreen: controller.root.convert(NSPoint(x: numbers[0], y: numbers[1]), to: nil))
        let target = (browserWindow.childWindows ?? []).last { $0.isVisible && $0.frame.contains(screen) } ?? browserWindow
        let moving = type == .mouseMoved || type == .leftMouseDragged
        if let event = NSEvent.mouseEvent(with: type, location: target.convertPoint(fromScreen: screen), modifierFlags: modifiers,
                                          timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: target.windowNumber, context: nil,
                                          eventNumber: 0, clickCount: moving ? 0 : clicks, pressure: type == .leftMouseUp || moving ? 0 : 1) {
            // (AppKit makes no other-button event but the middle one: the button's number is set on the
            // engine's copy of the event, and the event made again from that, never posted to the Mac.)
            if let button, let copy = event.cgEvent {
                copy.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
                if let other = NSEvent(cgEvent: copy) { NSApp.postEvent(other, atStart: false) }
                return
            }
            NSApp.postEvent(event, atStart: false)
        }
    }

    func startIfRequested() {
        guard let path = ProcessInfo.processInfo.environment["WINK_DEBUG_DIR"] else { return }
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        directory = dir
        NotificationCenter.default.addObserver(forName: NSMenu.didSendActionNotification, object: nil, queue: nil) { [weak self] note in
            let title = (note.userInfo?["MenuItem"] as? NSMenuItem)?.title ?? "?"
            MainActor.assumeIsolated { self?.performedItem = title }
        }
        // A test's "Copy Link" must not land on the clipboard of whoever is at this Mac.
        if Self.isHeadless {
            WinkWebView.copyPasteboardName = Self.copiesPasteboard
            // ...and the list under Back or Forward lands in held.txt, not on a screen.
            HistoryButton.present = { [weak self] menu, button in
                let name = (button.toolTip ?? "").components(separatedBy: " ").first ?? ""
                let rows = menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
                self?.write(([name] + rows).joined(separator: "\n"), to: "held.txt")
            }
            // ...and a link to another app opens nothing on this Mac: it lands in opened.txt.
            // Which app opens which kind of link is the test's to say ("other-app"), not this Mac's.
            ExternalLinks.open = { [weak self] url in self?.write(url.absoluteString, to: "opened.txt") }
            ExternalLinks.appName = { [weak self] url in self?.otherApps[url.scheme?.lowercased() ?? ""] }
            // ...and neither Look Up's panel nor Translate's popover shows: the words Look Up would
            // show, and whether over the page's own, land in lookup.txt; Translate's are in the state.
            PageWords.lookUp = { [weak self] view, info in
                let range = view.lookUpRange(of: info.selectionText)
                let over = range.location == NSNotFound ? "no" : "\(range.length) characters"
                self?.write(info.selectionText + "\nover the words: " + over, to: "lookup.txt")
            }
            PageWords.showsTranslation = false
            // ...and the Share picker isn't shown: what would have been shared, and what the picker
            // would have pointed at, land in shared.txt.
            Sharing.present = { [weak self] items, subject, view, rect in
                let things = items.map { item -> String in
                    switch item {
                    case let url as URL: return "link " + url.absoluteString
                    case let image as NSImage: return "picture \(Int(image.size.width))x\(Int(image.size.height))"
                    default: return "\(type(of: item))"
                    }
                }
                let place = view is WinkWebView ? "page" : view is AddressBarView ? "address bar" : "window"
                let middle = view.isFlipped ? rect.midY : view.bounds.height - rect.midY  // (from the top)
                self?.write((things + ["subject: \(subject ?? "-")", "from: \(place) at \(Int(rect.midX.rounded())),\(Int(middle.rounded()))"])
                    .joined(separator: "\n"), to: "shared.txt")
            }
        }
        for (sig, handler) in [(SIGUSR1, snapshot), (SIGUSR2, runCommands)] as [(Int32, () -> Void)] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { handler() } }
            source.resume()
            sources.append(source)
        }
        try? "\(getpid())".write(to: dir.appendingPathComponent("pid"), atomically: true, encoding: .utf8)
        NSLog("[wink] debug driver active at %@", dir.path)
    }

    /// CGWindowListCreateImage is unavailable to new code in the macOS 26 SDK
    /// but still works for an app's own windows; resolve it at runtime.
    private typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    private lazy var createImage: CreateImage? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(symbol, to: CreateImage.self)
    }()

    /// Draws a view the way a popover would show it, into `<name>.png`.
    private func render(_ view: some View, name: String, in window: BrowserWindowController?) {
        guard let directory else { return }
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        let panel = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 10, height: 10), styleMask: [.borderless],
                             backing: .buffered, defer: false)
        panel.appearance = window?.window?.effectiveAppearance
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        panel.setContentSize(size)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?
                .write(to: directory.appendingPathComponent(name + ".png"))
            panel.contentView = nil
        }
    }

    /// The card on top that the card commands answer: in the window commands go to, if it shows one, or else in
    /// the first window that does.
    private func cardOnTop(_ window: BrowserWindowController?) -> PromptRequest? {
        if let card = window?.state.shownPrompts.first { return card }
        return AppDelegate.shared?.windows.first { !$0.state.shownPrompts.isEmpty }?.state.shownPrompts.first
    }

    private func snapshot() {
        if Self.isHeadless || CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
            Task { await captureOffscreen() }
            return
        }
        // Occluded windows aren't painted (Chromium pauses them too), so bring
        // ours to the front visually, without taking keyboard focus.
        NSApp.windows.filter { $0.isVisible }.forEach { $0.orderFrontRegardless() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.capture() }
    }

    /// Display asleep: render the UI layer tree directly and composite a
    /// Chromium screenshot of the active tab into the content card.
    private func captureOffscreen() async {
        guard let directory else { return }
        var index = 0
        for controller in AppDelegate.shared?.windows ?? [] {
            let root = controller.root
            let bounds = root.bounds
            let scale: CGFloat = 2
            guard let context = CGContext(data: nil, width: Int(bounds.width * scale), height: Int(bounds.height * scale),
                                          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { continue }
            context.scaleBy(x: scale, y: scale)
            root.effectiveAppearance.performAsCurrentDrawingAppearance {
                context.setFillColor(NSColor.underPageBackgroundColor.cgColor)
            }
            context.fill(CGRect(origin: .zero, size: bounds.size))
            context.saveGState()
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
            // render(in:) ignores masks, so the aurora paints itself.
            let outer = controller.root.outerGlow
            outer.layer?.isHidden = true
            root.layer?.render(in: context)
            outer.layer?.isHidden = false
            if outer.isLit {
                context.saveGState()
                context.translateBy(x: outer.frame.minX, y: outer.frame.minY)
                outer.drawSnapshot(in: context)
                context.restoreGState()
            }
            context.restoreGState()
            if let tab = controller.state.activeTab, tab.webView != nil,
               let jpeg = try? await tab.cdp.screenshot(maxWidth: 4000, quality: 85, pixelRatio: 2).data,
               let image = NSImage(data: jpeg)?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                let card = controller.root.content.frame
                let rect = CGRect(x: card.minX, y: bounds.height - card.maxY, width: card.width, height: card.height)
                context.saveGState()
                context.addPath(CGPath(roundedRect: rect, cornerWidth: Theme.contentRadius, cornerHeight: Theme.contentRadius, transform: nil))
                context.clip()
                context.draw(image, in: rect)
                context.restoreGState()
                // Overlays (prompts, glow, find bar) sit above the web content.
                context.saveGState()
                context.translateBy(x: card.minX, y: bounds.height - card.minY)
                context.scaleBy(x: 1, y: -1)
                for overlay in controller.root.content.subviews.first?.subviews ?? [] where !(overlay is WinkWebView) && !overlay.isHidden {
                    context.saveGState()
                    context.translateBy(x: overlay.frame.minX, y: overlay.frame.minY)
                    if let drawing = overlay as? SnapshotDrawing {
                        drawing.drawSnapshot(in: context)
                    } else {
                        overlay.layer?.render(in: context)
                    }
                    context.restoreGState()
                }
                context.restoreGState()
            }
            if let image = context.makeImage(),
               let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                try? data.write(to: directory.appendingPathComponent("window-\(index).png"))
                index += 1
            }
        }
        // Other visible windows (command bar, settings): render their layers.
        let browserWindows = Set((AppDelegate.shared?.windows ?? []).compactMap { $0.window?.windowNumber })
        for window in NSApp.windows where window.isVisible && !browserWindows.contains(window.windowNumber) {
            guard let view = window.contentView, let layer = view.layer else { continue }
            view.layoutSubtreeIfNeeded()
            view.display()  // paint layer-backed AppKit controls even while the display sleeps
            let size = view.bounds.size
            guard size.width > 1, let context = CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2),
                                                          bitsPerComponent: 8, bytesPerRow: 0,
                                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { continue }
            context.scaleBy(x: 2, y: 2)
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                context.setFillColor(NSColor.windowBackgroundColor.cgColor)
            }
            context.fill(CGRect(origin: .zero, size: size))
            if !view.isFlipped {
                layer.render(in: context)
            } else {
                context.translateBy(x: 0, y: size.height)
                context.scaleBy(x: 1, y: -1)
                layer.render(in: context)
            }
            // Prefer AppKit's own drawing path for AppKit windows; SwiftUI
            // content only renders through its layers.
            let isSwiftUI = String(describing: type(of: view)).hasPrefix("NSHostingView")
            if !isSwiftUI, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                if let data = rep.representation(using: .png, properties: [:]) {
                    try? data.write(to: directory.appendingPathComponent("window-\(index).png"))
                    index += 1
                    continue
                }
            }
            if let image = context.makeImage(),
               let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                try? data.write(to: directory.appendingPathComponent("window-\(index).png"))
                index += 1
            }
        }
        try? "\(index)".write(to: directory.appendingPathComponent("snapshot-done"), atomically: true, encoding: .utf8)
    }

    private func capture() {
        guard let directory else { return }
        var index = 0
        for window in NSApp.windows where window.isVisible {
            let id = UInt32(window.windowNumber)
            // .optionIncludingWindow = 1 << 3, .boundsIgnoreFraming = 1 << 0, .bestResolution = 1 << 3
            guard let image = createImage?(.null, 1 << 3, id, (1 << 0) | (1 << 3))?.takeRetainedValue() else { continue }
            let rep = NSBitmapImageRep(cgImage: image)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: directory.appendingPathComponent("window-\(index).png"))
                index += 1
            }
        }
        try? "\(index)".write(to: directory.appendingPathComponent("snapshot-done"), atomically: true, encoding: .utf8)
    }

    private func runCommands() {
        guard let directory else { return }
        let file = directory.appendingPathComponent("commands.txt")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        // Taken: the file goes, so that whoever wrote it knows when to write the next
        // (a busy app reads late, and commands written over unread ones would be lost).
        try? FileManager.default.removeItem(at: file)
        var delay = 0.0
        for line in text.split(separator: "\n").map(String.init) where !line.isEmpty {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            let command = parts[0]
            let argument = parts.count > 1 ? parts[1] : ""
            if command == "wait" { delay += Double(argument) ?? 1; continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.execute(command, argument)
            }
        }
    }

    private func execute(_ command: String, _ argument: String) {
        guard let app = AppDelegate.shared else { return }
        let window = app.activeWindow
        switch command {
        case "open": window?.newTab(url: argument, activate: true)
        case "navigate": window?.open(argument, inNewTab: false)
        case "open-typed": window?.open(argument, inNewTab: true)  // typed text (a bare name, a search) into a new tab
        case "commandbar": if let window { CommandBarController.shared.show(for: window, mode: .newTab) }
        case "type":  // typed into the field being edited (of the key window; a hidden Wink's: the window commands go to)
            if let editor = (NSApp.keyWindow ?? window?.window)?.firstResponder as? NSTextView {
                editor.insertText(argument, replacementRange: editor.selectedRange())
            }
        case "hide-commandbar": CommandBarController.shared.hide()
        case "query": CommandBarController.shared.debugSetQuery(argument)
        case "commandbar-choose": CommandBarController.shared.debugChoose(Int(argument) ?? 0)  // "n": the nth row, as Return
        case "frequent-sites":  // "on|off": Settings › Privacy › Show frequently visited sites
            WinkSettings.shared.frequentSites = argument == "on"
        case "search-suggestions":  // "on|off": Settings › Privacy › Search suggestions while typing
            WinkSettings.shared.searchSuggestions = argument == "on"
            if argument != "on" { SearchSuggestions.shared.forget() }  // (as the switch does)
        case "search-engine":  // Settings › Search engine, by name ("duckDuckGo", "kagi", "brave", …)
            WinkSettings.shared.searchEngine = SearchEngine(rawValue: argument) ?? .duckDuckGo
        case "now-playing":  // what this app tells the Mac's Now Playing (Control Center, media keys), into playing.txt
            let center = MPNowPlayingInfoCenter.default()
            let info = (center.nowPlayingInfo ?? [:]).map { "\($0.key)=\($0.value)" }.sorted()
            write((["state=\(center.playbackState.rawValue)"] + info).joined(separator: "\n"), to: "playing.txt")
        case "answers":  // "path": a file of texts, one a line; the address bar's answer for each (Answers), into answers.txt:
            // "calculation|shown|copied", "conversion|…" or "none", one a line
            let texts = (try? String(contentsOfFile: argument, encoding: .utf8))?.components(separatedBy: "\n") ?? []
            write(texts.map { text in
                Answers.answer(for: text).map { "\($0.kind.rawValue)|\($0.shown)|\($0.copied)" } ?? "none"
            }.joined(separator: "\n"), to: "answers.txt")
        case "answer-locale":  // "en_US", "de_DE": the way answers read and write numbers; "-": the Mac's
            Answers.localeOverride = argument == "-" || argument.isEmpty ? nil : Locale(identifier: argument)
        case "suggest-url":  // where search suggestions are asked instead of the engine ("%s" is the text); empty: the engine
            SearchSuggestions.shared.endpointOverride = argument.isEmpty ? nil : argument
        case "address": window?.focusAddressBar()
        case "address-type": window?.addressEditor.debugType(argument)
        case "address-key": window?.addressEditor.debugKey(argument)
        case "mute": if let tab = window?.state.activeTab { tab.isAudioMuted = argument != "off" }
        case "gesture":  // runs page script as if the user clicked (media may then play)
            if let tab = window?.state.activeTab {
                Task { _ = try? await tab.cdp.send("Runtime.evaluate", ["expression": argument, "userGesture": true]) }
            }
        case "sidebar": window?.toggleSidebar()
        case "tabs": WinkSettings.shared.tabPlacement = TabPlacement(rawValue: argument) ?? .left
        case "pin": if let window, let tab = window.state.activeTab { window.togglePin(tab) }
        case "agent": window?.toggleAgentPanel()
        case "find": window?.showFindBar(); window?.state.findQuery = argument
        case "find-close": window?.closeFindBar()  // the find bar's Done
        case "select": window?.selectTab(atSidebarIndex: Int(argument) ?? 0)
        case "tab-row":  // "title": the middle of that tab's row (or tile) in the list on screen, "x y" in row.txt, for "click"
            if let window, let tab = window.state.tabs.last(where: { $0.displayTitle == argument }),
               let row = TabRowFrames.frames[window.root.tabList]?[tab.id] {
                write("\(Int(row.midX)) \(Int(row.midY))", to: "row.txt")
            } else {
                write("none", to: "row.txt")
            }
        case "tab-menu":
            // "title": that tab's right-click menu, a line an item, into tabmenu.txt ("-" a divider, "(off)" one that
            // can't be chosen); "title | item" chooses that item, as the menu would.
            let parts = argument.components(separatedBy: " | ")
            guard let window, let tab = window.state.tabs.last(where: { $0.displayTitle == parts[0] }) else { break }
            let items = TabMenu.items(for: tab, in: window)
            if parts.count == 2 {
                if let item = items.compactMap({ $0 }).first(where: { $0.title == parts[1] }), item.enabled { item.perform() }
            } else {
                write(items.map { item in item.map { $0.enabled ? $0.title : "\($0.title) (off)" } ?? "-" }
                    .joined(separator: "\n"), to: "tabmenu.txt")
            }
        case "select-title":  // the last tab of that name, or of that address (⌘1…⌘9, which "select" stands for, reach only nine)
            if let window, let tab = window.state.tabs.last(where: { $0.displayTitle == argument })
                ?? window.state.tabs.last(where: { $0.url == argument }) { window.select(tab) }
        case "close": window?.closeActiveTab()
        case "ask": window?.showAgentPanel(); AgentPanelModel.shared.send(argument)
        case "settings":
            if !argument.isEmpty { SettingsNavigation.shared.tab = argument }
            app.showSettings(nil)
        case "private":
            let window = app.makeWindow(isPrivate: true)
            window.newTab(url: argument, activate: true)
        case "new-window": app.makeWindow(isPrivate: false).newTab(url: argument, activate: true)
        case "window-frame":  // "{{x, y}, {w, h}}", or "fill" (its screen, as Window › Zoom would): the frame of the window commands go to
            if let shown = window?.window, let frame = argument == "fill" ? shown.screen?.visibleFrame : NSRectFromString(argument),
               frame.width > 0 {
                shown.setFrame(frame, display: false)
            }
        case "window":  // "n": later commands go to the nth browser window, brought forward as a click on it would
            // (A hidden Wink is never active, so no window of its is ever key; AppKit hands a key press to the
            // window it was last asked to make key.)
            if let index = Int(argument), app.windows.indices.contains(index) {
                app.lastActiveWindow = app.windows[index]
                app.windows[index].window?.makeKeyAndOrderFront(nil)
            }
        case "display-option":  // "contrast|transparency|differentiate|invert|motion on|off|system": as if the Mac's Accessibility › Display setting were so, for Wink and Chromium alike (a test never changes the Mac's)
            let parts = argument.split(separator: " ").map(String.init)
            if parts.count == 2 { DisplayOptionsStandIn.set(parts[0], parts[1] == "on" ? true : parts[1] == "off" ? false : nil) }
        case "reduce-motion":  // "on" / "off": as if the Mac's Reduce Motion were so (a test never changes it); "system" follows it again
            Motion.shared.override = argument == "on" ? true : argument == "off" ? false : nil
        case "motion-clear": window?.root.content.agentOverlay.clearDebugEffects()  // forget the effects drawn so far
        case "network": Connectivity.shared.update(online: argument != "offline")  // as if the Mac's network went or came back
        case "cdp":  // "Method {json}": one DevTools command to the tab in front ("@address Method {json}": to that tab)
            var target = window?.state.activeTab
            var command = argument
            if command.hasPrefix("@") {
                let split = command.dropFirst().split(separator: " ", maxSplits: 1).map(String.init)
                target = window?.state.tabs.last { $0.url == split.first }
                command = split.count > 1 ? split[1] : ""
            }
            let parts = command.split(separator: " ", maxSplits: 1).map(String.init)
            let params = parts.count > 1
                ? (try? JSONSerialization.jsonObject(with: Data(parts[1].utf8))) as? [String: Any] ?? [:] : [:]
            if let tab = target, let method = parts.first {
                Task { @MainActor [directory] in  // the answer, or what went wrong, lands in cdp.txt
                    let text: String
                    do {
                        let answer = try await tab.cdp.send(method, params, timeout: 5)
                        text = "ok " + (String(data: (try? JSONSerialization.data(withJSONObject: answer)) ?? Data(), encoding: .utf8) ?? "")
                    } catch { text = "error \((error as? CDPError)?.message ?? "\(error)")" }
                    try? text.write(to: directory!.appendingPathComponent("cdp.txt"), atomically: true, encoding: .utf8)
                }
            }
        case "processes":  // every tab's frames, the process each is in, and the tabs that process holds: processes.txt
            let tabs = app.windows.flatMap(\.state.tabs)
            Task { @MainActor [directory] in
                var lines: [String] = []
                for tab in tabs {
                    lines.append("tab \(tab.displayTitle) browser=\(tab.webView?.browserIdentifier ?? -1) asleep=\(tab.isAsleep)")
                    guard let webView = tab.webView else { continue }
                    let report: String = await withCheckedContinuation { done in
                        webView.describeProcesses { done.resume(returning: $0) }
                    }
                    lines += report.split(separator: "\n").map { "  " + $0 }
                }
                try? lines.joined(separator: "\n").write(to: directory!.appendingPathComponent("processes.txt"),
                                                          atomically: true, encoding: .utf8)
            }
        case "reopen": app.reopenClosedTabAction(nil)  // ⇧⌘T
        case "menu", "menu-pick":
            // "menu History": that menu of the menu bar as it would open, into menubar.txt
            // ("-" separator, "[…]" heading, "(on)" ticked, "(off)" disabled). "menu-pick History | Page b" chooses an item.
            // A menu within a menu is named on the way: "menu Edit | Spelling and Grammar",
            // "menu-pick Edit | Spelling and Grammar | Check Spelling While Typing".
            var parts = argument.components(separatedBy: " | ")
            var listed = ["(no such menu)"]
            var found = NSApp.mainMenu?.items.first(where: { $0.title == parts[0] })?.submenu
            while let menu = found, parts.count > (command == "menu-pick" ? 2 : 1) {
                menu.delegate?.menuNeedsUpdate?(menu)  // (as it opens: a folder of the Bookmarks menu is there only then)
                guard let inner = menu.items.first(where: { $0.title == parts[1] })?.submenu else { break }
                parts.removeFirst()
                found = inner
            }
            if let menu = found {
                menu.delegate?.menuNeedsUpdate?(menu)  // as when it opens
                menu.update()
                listed = menu.items.filter { !$0.isHidden }.map { item in
                    if item.isSeparatorItem { return "-" }
                    if item.isSectionHeader { return "[\(item.title)]" }
                    return item.title + (item.state == .on ? " (on)" : "") + (item.isEnabled ? "" : " (off)")
                }
                if command == "menu-pick", parts.count == 2,
                   let item = menu.items.first(where: { $0.title == parts[1] && $0.isEnabled && !$0.isSectionHeader }),
                   let action = item.action {
                    NSApp.sendAction(action, to: item.target, from: item)
                }
            }
            if command == "menu" {
                try? listed.joined(separator: "\n").write(to: directory!.appendingPathComponent("menubar.txt"),
                                                           atomically: true, encoding: .utf8)
            }
        case "menu-key":
            // "menu-key tab ctrl [shift]": a key press offered to the menu bar, as the engine offers
            // every press a page didn't want. Whether an item took it lands in menukey.txt.
            // The press is made as the Mac delivers one, a system event with the key's number and
            // the modifiers held, so that AppKit works out its characters itself (with Shift the
            // Tab key is "back tab"). It is never posted: only this app's menu bar sees it.
            // (Only keys that sit in the same place on every keyboard: where "]" is depends on the layout.)
            let words = argument.split(separator: " ").map(String.init)
            var flags: CGEventFlags = []
            if words.contains("cmd") { flags.insert(.maskCommand) }
            if words.contains("ctrl") { flags.insert(.maskControl) }
            if words.contains("shift") { flags.insert(.maskShift) }
            if words.contains("alt") { flags.insert(.maskAlternate) }
            let keys: [String: CGKeyCode] = ["tab": 48]
            var taken = false
            var character = ""
            if let key = keys[words.first ?? ""], let made = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true) {
                made.flags = flags
                if let event = NSEvent(cgEvent: made) {
                    character = (event.charactersIgnoringModifiers ?? "").unicodeScalars
                        .map { String(format: "U+%04X", $0.value) }.joined(separator: " ")
                    taken = NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
                }
            }
            write("taken=\(taken) character=\(character)", to: "menukey.txt")
        case "menu-chars":
            // "menu-chars + cmd [shift] [alt] [ctrl]": a key press that types those characters, offered
            // to the menu bar as with "menu-key", but made from its characters: where "+" or "=" sits
            // is the keyboard layout's to say. Whether an item took it lands in menukey.txt.
            let words = argument.split(separator: " ").map(String.init)
            guard let characters = words.first else { break }
            var modifiers: NSEvent.ModifierFlags = []
            if words.contains("cmd") { modifiers.insert(.command) }
            if words.contains("shift") { modifiers.insert(.shift) }
            if words.contains("alt") { modifiers.insert(.option) }
            if words.contains("ctrl") { modifiers.insert(.control) }
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window?.window?.windowNumber ?? 0, context: nil, characters: characters,
                                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0)
            performedItem = ""
            let taken = event.map { NSApp.mainMenu?.performKeyEquivalent(with: $0) ?? false } ?? false
            write("taken=\(taken) item=\(performedItem) characters=\(characters)", to: "menukey.txt")
        case "clear-data":  // History › Clear Browsing Data…, without its question (an alert would show):
            // everything; or a time as chosen there ("hour", "today", "yesterday", "all"), kept for next
            // time as a choice there is; or "since <seconds since 1970>", for a time of a test's own.
            if argument.hasPrefix("since "), let start = Double(argument.dropFirst(6)) {
                PrivacyActions.clearNow(since: Date(timeIntervalSince1970: start))
            } else if let range = ClearRange(rawValue: argument) {
                PrivacyActions.clear(range)
            } else {
                PrivacyActions.clearNow()
            }
        case "clear-question":  // the question Clear Browsing Data… asks, made but never shown, into clear.txt
            let (alert, choice) = PrivacyActions.clearQuestion()
            let starts = ClearRange.allCases.map { "\($0.rawValue):\($0.start().map { String($0.timeIntervalSince1970) } ?? "-")" }
            write(["message=\(alert.messageText)", "info=\(alert.informativeText)",
                   "choices=\(choice.itemTitles.joined(separator: "|"))", "chosen=\(choice.titleOfSelectedItem ?? "-")",
                   "buttons=\(alert.buttons.map(\.title).joined(separator: "|"))",
                   "accessory=\((alert.accessoryView?.subviews.compactMap { ($0 as? NSTextField)?.stringValue } ?? []).joined(separator: "|"))",
                   "starts=\(starts.joined(separator: " "))"].joined(separator: "\n"), to: "clear.txt")
        case "shields":  // "shields off" / "shields on": the shield's switch for the site in front
            if let host = window?.state.activeTab.map({ Site.host(of: $0.url) }), !host.isEmpty {
                ContentBlockerService.shared.setShields(argument != "off", for: host)
            }
        case "permissions":  // "host": the answers given to that site, for the profile of the tab in front: "origin Kind allowed|blocked"
            if let profile = window?.activeTab?.profile {
                let site = argument.lowercased()
                let answers = SitePermissions.shared.answers(where: { $0 == site || $0.hasSuffix("." + site) }, in: profile)
                let listed = answers.map { "\($0.origin) \(SitePermissions.name(of: $0.kind)) \($0.allowed ? "allowed" : "blocked")" }
                write(listed.isEmpty ? "none" : listed.joined(separator: "\n"), to: "permissions.txt")
            }
        case "permissions-kept":  // what Chromium keeps of those answers in the everyday profile: "name origin,* setting"
            let kept = SitePermissions.kept(in: .default)
            write(kept.isEmpty ? "none" : kept.joined(separator: "\n"), to: "kept.txt")
        case "ask-again":  // the shield's Ask Again, for the tab in front
            if let tab = window?.activeTab { SitePermissions.shared.askAgain(in: tab) }
        case "forget-site":  // the shield's Forget This Site… for the tab in front, without its question
            if let tab = window?.activeTab, !Site.host(of: tab.url).isEmpty {
                ContentBlockerService.shared.forgetNow(site: Site.registrableDomain(Site.host(of: tab.url)), tab: tab)
            }
        case "stop-agents": AgentHub.shared.stopAll(reason: "Stopped by you")
        case "pause-agent": if let tab = window?.state.activeTab { AgentHub.shared.togglePause(for: tab) }
        case "limit": WinkSettings.shared.agentHourlyLimit = Int(argument) ?? 30
        case "confirm-mode": WinkSettings.shared.agentConfirmMode = AgentConfirmMode(rawValue: argument) ?? .oncePerSite
        case "expand-log": window?.state.agentLogExpanded.toggle()
        case "minimize-pill": WinkSettings.shared.agentPillMinimized.toggle()
        case "welcome":
            WelcomeModel.shared.step = Int(argument) ?? 0
            window?.state.welcomeVisible = true
        case "welcome-off": window?.state.welcomeVisible = false
        case "winky-bar":  // as ⌘J ("off": closed, as its field's Escape would: the hidden copy's field never has the focus)
            if argument == "off" { window?.state.winkyBarVisible = false } else { window?.toggleWinkyBar() }
        case "winky-demo":
            // A finished exchange for visual checks (no model call).
            let model = AgentPanelModel.shared
            model.items.append(TranscriptItem(kind: .user, text: "What does this page offer, and is there a download?"))
            let read = TranscriptItem(kind: .tool, text: "", title: "mcp__wink__read_page"); read.status = .done
            let find = TranscriptItem(kind: .tool, text: "“Download”", title: "mcp__wink__find"); find.status = .done
            model.items.append(read); model.items.append(find)
            model.items.append(TranscriptItem(kind: .assistant, text: "It's the **Practice network** page: eight founders in Luxembourg, each with a **Connect** button.\n\n- No download on this page.\n- Five people are already *Pending*."))
            model.answerHidden = false
        case "winky-running": AgentPanelModel.shared.isRunning.toggle()
        case "import-window": AppDelegate.shared?.showImport(nil)
        case "task-manager": TaskManager.show()  // Window › Task Manager (state: "task manager open=")
        case "privacy-report": PrivacyReportWindow.show()  // Wink › Privacy Report (state: "privacy report open=")
        case "privacy-report-close": PrivacyReportWindow.close()
        case "privacy-report-close-tab":  // ⌘W while the Privacy Report is the key window
            app.closeTab(inFront: PrivacyReportWindow.debugWindow)
        case "privacy-report-show":  // "websites" or "trackers": a click on that half of its switch
            if let showing = PrivacyReportModel.Showing(rawValue: argument) { PrivacyReportWindow.model.showing = showing }
        case "privacy-report-open":  // "w <website>" or "t <tracker>": a click on that row's disclosure triangle
            PrivacyReportWindow.model.opened.insert(argument)
        case "privacy-report-seed":  // "<site> <tracker,tracker|-> <days ago>": as if that site was used then
            let fields = argument.split(separator: " ").map(String.init)
            if fields.count == 3, let days = Double(fields[2]) {
                PrivacyReport.shared.debugSeed(site: fields[0], trackers: fields[1] == "-" ? [] : fields[1].split(separator: ",").map(String.init),
                                               daysAgo: days)
            }
        case "privacy-report-save": PrivacyReport.shared.saveNow()  // (what waits to be written, written now)
        case "privacy-report-clear": PrivacyReport.shared.forget()  // (a section's own start)
        case "privacy-report-appearance":  // "light", "dark", or "-" (the Mac's): the report's window in that (for snapshot-report)
            PrivacyReportWindow.debugWindow?.appearance = argument == "light" ? NSAppearance(named: .aqua)
                : argument == "dark" ? NSAppearance(named: .darkAqua) : nil
        case "snapshot-report":  // the Privacy Report's window as drawn (never shown), into privacy-report.png
            if let view = PrivacyReportWindow.debugWindow?.contentView, let directory {
                let bounds = view.bounds, scale: CGFloat = 2
                if let context = CGContext(data: nil, width: Int(bounds.width * scale), height: Int(bounds.height * scale),
                                           bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                           bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) {
                    context.scaleBy(x: scale, y: scale)
                    view.effectiveAppearance.performAsCurrentDrawingAppearance {
                        context.setFillColor(NSColor.windowBackgroundColor.cgColor)
                    }
                    context.fill(CGRect(origin: .zero, size: bounds.size))
                    context.translateBy(x: 0, y: bounds.height)
                    context.scaleBy(x: 1, y: -1)
                    view.layer?.render(in: context)
                    if let image = context.makeImage() {
                        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                            .write(to: directory.appendingPathComponent("privacy-report.png"))
                    }
                }
            }
        case "network-log":  // the requests the tab in front made, as the engine noted them, into network.txt
            let entries = window?.activeTab?.webView?.recentNetworkEntries() ?? []
            write(entries.map { "\($0.blocked ? "blocked" : "allowed") \($0.resourceType) \($0.statusCode) \($0.url)" }
                .joined(separator: "\n"), to: "network.txt")
        case "history-retention":  // "<days>": Settings › Privacy › Keep history for (0: forever)
            if let days = Int(argument) { WinkSettings.shared.historyRetentionDays = days }
        // View › Listen to Page (⇧⌘U) for the tab in front, or Stop Listening (state: "listening phase=").
        case "listen": app.listenAction(nil)
        case "listen-pause": Listening.shared.pause()
        case "listen-resume": Listening.shared.resume()
        case "listen-next": Listening.shared.next()  // the player's buttons
        case "listen-previous": Listening.shared.previous()
        case "listen-stop": Listening.shared.stop()
        case "listen-speed": if let speed = Double(argument) { Listening.shared.speed = speed }  // "1.5": the player's menu
        case "listen-rate": Listening.shared.testRate = Float(argument)  // "0.9": the synthesizer's own rate, for quick tests; "off"
        case "task-manager-close": TaskManager.close()
        case "task-manager-measure": TaskManager.model.refresh()  // a measure now, as End Process makes
        case "task-manager-close-tab":  // ⌘W while the Task Manager is the key window
            app.closeTab(inFront: TaskManager.debugWindow)
        case "task-manager-end":  // "name": its End Process, with the rows of that name selected
            TaskManager.model.end(Set(TaskManager.model.rows.filter { $0.name == argument }.map(\.id)))
        case "task-manager-show":  // "name": a double-click on that row
            if let row = TaskManager.model.rows.first(where: { $0.name == argument }) { TaskManager.model.show(row.id) }
        case "task-manager-sort":  // "memory", "cpu" or "name": a click on that column's heading (largest first)
            switch argument {
            case "cpu": TaskManager.model.sortOrder = [KeyPathComparator(\.cpu, order: .reverse)]
            case "name": TaskManager.model.sortOrder = [KeyPathComparator(\.name)]
            default: TaskManager.model.sortOrder = [KeyPathComparator(\.memory, order: .reverse)]
            }
        case "bookmarks-import":  // "path": File › Import Bookmarks from File…, the file already chosen; how it went: bookmarksfile.txt
            let asked = window
            BookmarksFile.importFile(URL(fileURLWithPath: argument)) { [weak self] result in
                BookmarksFile.finish(result, in: asked)
                self?.write(BookmarksFile.describe(result), to: "bookmarksfile.txt")
            }
        case "bookmarks-export":  // "path": File › Export Bookmarks…, already told where; how many: bookmarksfile.txt
            write(BookmarksFile.export(to: URL(fileURLWithPath: argument)).map { "exported=\($0)" } ?? "failed", to: "bookmarksfile.txt")
        case "bookmark-all-tabs":
            // "[name]": Bookmarks › Bookmark All Tabs…, its sheet answered with that folder name (none: the one it
            // offers); the folder they went into and how many, or "none": bookmarkalltabs.txt
            let kept = window?.bookmarkAllTabs(inFolder: argument)
            write(kept.map { "folder=\($0.folder) added=\($0.added)" } ?? "none", to: "bookmarkalltabs.txt")
        case "update-check": UpdateCenter.shared.checkInBackground()
        case "update-state":
            try? "updates: \(UpdateCenter.shared.debugSummary) version=\(UpdateCenter.appVersion)"
                .write(to: directory!.appendingPathComponent("update.txt"), atomically: true, encoding: .utf8)
        case "escape", "return":
            // A real Esc or Return key press, through the app's event dispatch.
            let (characters, code): (String, UInt16) = command == "escape" ? ("\u{1b}", 53) : ("\r", 36)
            if let nsWindow = window?.window,
               let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: nsWindow.windowNumber,
                                            context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                            isARepeat: false, keyCode: code) {
                NSApp.postEvent(event, atStart: false)
            }
        case "key":
            // "key w cmd [shift] [alt] [ctrl]": a key press, down then up, handed out in AppKit's order for
            // the key window: first the window's views as a key equivalent (a focused page takes every ⌘
            // key there, to offer it to the page first), then the menu bar, then the focused view as a
            // plain key press. A hidden Wink's windows are never key, and Chromium's view takes a ⌘ key for
            // its page only in the key window: the window answers as key while the press goes through.
            // Made from the key's number with the modifiers held, so AppKit works out its characters for
            // the keyboard layout. Nothing but this app sees it. (Keys by where they sit on a US keyboard.)
            let words = argument.split(separator: " ").map(String.init)
            let codes: [String: CGKeyCode] = [
                "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
                "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
                "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34,
                "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48,
                "space": 49, "left": 123, "right": 124, "down": 125, "up": 126, "return": 36, "escape": 53, "delete": 51]
            guard let name = words.first, let code = codes[name], let nsWindow = window?.window as? BrowserWindow else { break }
            nsWindow.answersAsKey = true
            defer { nsWindow.answersAsKey = false }
            var flags: CGEventFlags = []
            if words.contains("cmd") { flags.insert(.maskCommand) }
            if words.contains("ctrl") { flags.insert(.maskControl) }
            if words.contains("shift") { flags.insert(.maskShift) }
            if words.contains("alt") { flags.insert(.maskAlternate) }
            for down in [true, false] {
                // (As made, not rebuilt from its parts: a rebuilt ⇧⌘T no longer matches a menu item's ⇧⌘T.)
                guard let made = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
                made.flags = flags
                guard let event = NSEvent(cgEvent: made) else { continue }
                if down {
                    performedItem = ""
                    let byView = nsWindow.performKeyEquivalent(with: event)
                    let byMenu = !byView && NSApp.mainMenu?.performKeyEquivalent(with: event) == true
                    write("key=\(name) view=\(byView) menu=\(byMenu) item=\(performedItem) characters=\(event.charactersIgnoringModifiers ?? "")",
                          to: "key.txt")
                    if byView || byMenu { continue }
                }
                nsWindow.sendEvent(event)
            }
        case "menu-target", "menu-do":
            // "menu-target Edit | Paste and Match Style": what would answer that item with this window in
            // front, and whether it would let it be chosen now, into target.txt. AppKit asks the key
            // window's focused view, then up its chain (the window and its controller are on it), then the
            // app and its delegate; a hidden Wink has no key window, so its menus would ask nobody. Nothing
            // is performed. "menu-do …" then chooses it there, if it may be chosen ("done=true"). Its shortcut ends the line.
            let path = argument.components(separatedBy: " | ")
            var menu = NSApp.mainMenu?.items.first(where: { $0.title == path[0] })?.submenu
            for title in path.dropFirst().dropLast() { menu = menu?.items.first(where: { $0.title == title })?.submenu }
            var answer = "item=\(path.last ?? "") target=- valid=false"
            // (An item that names what it does as it's checked is found by the start of its name too: "Undo" is
            // "Undo Delete Bookmark" once asked.)
            let named = path[path.count - 1]
            if path.count > 1, let item = menu?.items.first(where: { $0.title == named })
                ?? menu?.items.first(where: { $0.title.hasPrefix(named + " ") }),
               let action = item.action, let nsWindow = window?.window {
                var chain: [NSObject] = []
                var responder: NSResponder? = nsWindow.firstResponder
                while let next = responder { chain.append(next); responder = next.nextResponder }
                chain.append(NSApp)
                if let delegate = NSApp.delegate as? NSObject { chain.append(delegate) }
                func asks(_ object: NSObject, _ name: String) -> Bool? {
                    let selector = NSSelectorFromString(name)
                    guard object.responds(to: selector) else { return nil }
                    typealias Ask = @convention(c) (NSObject, Selector, NSMenuItem) -> ObjCBool
                    return unsafeBitCast(object.method(for: selector), to: Ask.self)(object, selector, item).boolValue
                }
                if let target = item.target as? NSObject ?? chain.first(where: { $0.responds(to: action) }) {
                    let valid = asks(target, "validateMenuItem:") ?? asks(target, "validateUserInterfaceItem:") ?? true
                    answer = "item=\(item.title) target=\(type(of: target)) valid=\(valid)"
                    if command == "menu-do" {
                        answer += " done=\(valid && NSApp.sendAction(action, to: target, from: item))"
                        _ = asks(target, "validateMenuItem:") ?? asks(target, "validateUserInterfaceItem:")
                    }
                    // (Ticked or not, as the menu would show it on opening: the answering one sets that as it is asked.)
                    answer += " state=\(item.state == .on ? "on" : "off")"
                }
                answer += " focused=\(nsWindow.firstResponder.map { String(describing: type(of: $0)) } ?? "-")"
                // (Its shortcut, as "cmd+;": that it is the item a key press finds, without pressing it.)
                let held = [(NSEvent.ModifierFlags.control, "ctrl"), (.option, "alt"), (.shift, "shift"), (.command, "cmd")]
                    .filter { item.keyEquivalentModifierMask.contains($0.0) }.map(\.1)
                answer += " key=\(item.keyEquivalent.isEmpty ? "-" : (held + [item.keyEquivalent]).joined(separator: "+"))"
            }
            write(answer, to: "target.txt")
        case "ax", "ax-do":
            // "ax": the window's controls as VoiceOver finds them, one a line, into ax.txt (see `spoken`).
            // "ax-do Page a | Close Tab": that action of the control VoiceOver names so, as VoiceOver performs it
            // ("press" for its own), and "done=true" into axdo.txt. (Never "Show Menu": a menu would show.)
            // VoiceOver turns an app's AXEnhancedUserInterface on, and only then does SwiftUI make its elements: it
            // is on for the moment of the walk, and off again after. Chromium takes no notice of it (it watches for
            // VoiceOver itself, and Chrome's own application class, which Wink doesn't use, for this switch).
            let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
            NSApp.accessibilitySetValue(true, forAttribute: enhanced)
            // ("ax privacy-report": the Privacy Report's window instead of the browser window in front.)
            let other = command == "ax" && argument == "privacy-report" ? PrivacyReportWindow.debugWindow : nil
            let target = window
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in
                defer { NSApp.accessibilitySetValue(false, forAttribute: enhanced) }
                let controls = (other ?? target?.window).map { accessibleControls(in: $0) } ?? []
                if command == "ax" {
                    write(controls.compactMap { spoken($0, texts: other != nil)?.line }.joined(separator: "\n"), to: "ax.txt")
                    return
                }
                let parts = argument.components(separatedBy: " | ")
                var done = false
                if parts.count == 2, let control = controls.first(where: { spoken($0)?.name == parts[0] }) {
                    let press = NSSelectorFromString("accessibilityPerformPress")
                    if parts[1] == "press", control.responds(to: press) {
                        typealias Press = @convention(c) (NSObject, Selector) -> ObjCBool
                        done = unsafeBitCast(control.method(for: press), to: Press.self)(control, press).boolValue
                    } else if let action = (said(control, "accessibilityCustomActions") as? [NSAccessibilityCustomAction])?
                        .first(where: { $0.name == parts[1] }) {
                        if let handler = action.handler {
                            done = handler()
                        } else if let receiver = action.target as? NSObject, let selector = action.selector {
                            receiver.perform(selector, with: action)
                            done = true
                        }
                    }
                }
                write("done=\(done)", to: "axdo.txt")
            }
        case "focus-page": window?.state.activeTab?.contentView?.focusContent()  // as a click in the page would
        case "import-window-start": ImportWindow.startForTesting()
        case "import-preview":
            // Counts only, nothing decrypted: argument picks the source ("chrome"), default the first.
            let source = BrowserImport.available.first { argument.isEmpty || $0.id == argument }
            let days = WinkSettings.shared.historyRetentionDays
            Task.detached { [directory] in
                var lines = ["source=\(source?.id ?? "none")"]
                for profile in source.map(BrowserImport.profiles(of:)) ?? [] {
                    let preview = BrowserImport.preview(profile, days: days)
                    lines.append("\(profile.id): history=\(preview.history) bookmarks=\(preview.bookmarks) loginSites=\(preview.loginSites)")
                }
                try? lines.joined(separator: "\n").write(to: directory!.appendingPathComponent("import.txt"), atomically: true, encoding: .utf8)
            }
        case "import":
            // Imports from the first source (the WINK_IMPORT_TEST_ROOT fixture in tests): "logins,history,bookmarks".
            guard let source = BrowserImport.available.first, let profile = BrowserImport.profiles(of: source).first else { break }
            var what: BrowserImport.What = []
            if argument.contains("logins") { what.insert(.logins) }
            if argument.contains("history") { what.insert(.history) }
            if argument.contains("bookmarks") { what.insert(.bookmarks) }
            Task { @MainActor [directory] in
                let report = await BrowserImport.run(what.isEmpty ? .all : what, from: source, profile: profile) { _ in }
                WinkProfile.default.cookieDomains { domains in
                    let lines = ["source=\(source.id) profile=\(profile.id)",
                                 "cookies=\(report.cookies) sites=\(report.sites) trackers=\(report.trackers) history=\(report.history) bookmarks=\(report.bookmarks)",
                                 "problems=\(report.problems)",
                                 "cookie domains: \(domains.sorted().joined(separator: ", "))"]
                    try? lines.joined(separator: "\n").write(to: directory!.appendingPathComponent("import.txt"), atomically: true, encoding: .utf8)
                }
            }
        case "profile-name": Profile.shared.name = argument
        case "takeover":
            // A synthetic click in the middle of the page, as if the user grabbed the mouse.
            if let nsWindow = window?.window, let content = window?.root.content {
                let point = content.convert(NSPoint(x: content.bounds.midX, y: content.bounds.midY), to: nil)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: nsWindow.windowNumber, context: nil, eventNumber: 0,
                                                      clickCount: 1, pressure: 1) {
                        NSApp.postEvent(event, atStart: false)
                    }
                }
            }
        case "click":
            // Real clicks through the app's event dispatch: "x y [count] [cmd] [shift] [alt]",
            // in points from the window's top-left. A count of 2 double-clicks. "middle", "back" or
            // "forward" clicks the mouse's other buttons instead (a mouse's own Back and Forward).
            let words = argument.split(separator: " ")
            let numbers = words.compactMap { Double($0) }
            var modifiers: NSEvent.ModifierFlags = []
            if words.contains("cmd") { modifiers.insert(.command) }
            if words.contains("shift") { modifiers.insert(.shift) }
            if words.contains("alt") { modifiers.insert(.option) }
            let count = numbers.count > 2 ? max(1, Int(numbers[2])) : 1
            mouse(.mouseMoved, at: numbers, in: window)  // a pointer arrives before it presses
            let others = ["middle": MouseButtons.middle, "back": MouseButtons.back, "forward": MouseButtons.forward]
            if let button = words.lazy.compactMap({ others[String($0)] }).first {
                mouse(.otherMouseDown, at: numbers, modifiers: modifiers, button: button, in: window)
                mouse(.otherMouseUp, at: numbers, modifiers: modifiers, button: button, in: window)
                break
            }
            for click in 1...count {
                mouse(.leftMouseDown, at: numbers, clicks: click, modifiers: modifiers, in: window)
                mouse(.leftMouseUp, at: numbers, clicks: click, modifiers: modifiers, in: window)
            }
        case "move":  // "x y": the pointer moves there, pressing nothing (in points from the window's top-left)
            mouse(.mouseMoved, at: argument.split(separator: " ").compactMap { Double($0) }, in: window)
        case "hide-items": window?.toggleHidingItems()  // View › Hide Distracting Items… (again: Done Hiding Items)
        case "show-hidden": window?.showHiddenItems()  // View › Show Hidden Items (the address bar's chip)
        case "press":  // "x y": the mouse button goes down there and stays down
            mouse(.leftMouseDown, at: argument.split(separator: " ").compactMap { Double($0) }, in: window)
        case "drag":  // "x y": the held mouse moves there
            mouse(.leftMouseDragged, at: argument.split(separator: " ").compactMap { Double($0) }, in: window)
        case "release":  // "x y": the button comes up there
            mouse(.leftMouseUp, at: argument.split(separator: " ").compactMap { Double($0) }, in: window)
        // A drag from the address bar at rest, without AppKit's (which would take the Mac's own mouse): never "press" and
        // "drag" more than 2 points there. What it would carry (PageLink) is written as the drag writes it, into a
        // pasteboard of the test's own, and then into drag.txt ("none": a press there is only ever a click).
        case "address-drag":
            let board = NSPasteboard(name: NSPasteboard.Name("app.wink.test.drag"))
            board.clearContents()
            var lines = ["none"]
            if let link = PageLink.of(window?.state.activeTab) {
                board.writeObjects([link.pasteboardItem])
                let image = link.image(icon: window?.state.activeTab?.favicon)
                lines = [NSPasteboard.PasteboardType.URL, PageLink.nameType, .string].map { "\($0.rawValue)=\(board.string(forType: $0) ?? "-")" }
                    + ["image=\(Int(image.size.width))x\(Int(image.size.height)) drawn=\(image.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil)"]
            }
            board.releaseGlobally()
            if let window, let bar = window.addressEditor.bar {  // (its middle, in points from the window's top-left)
                let box = window.root.convert(bar.bounds, from: bar)
                lines.append("bar=\(Int(box.midX)) \(Int(box.midY))")
            }
            write(lines.joined(separator: "\n"), to: "drag.txt")
        // A tab's drag, without AppKit's (which would take the Mac's own mouse): never "press" and "drag" on a tab's row.
        case "tab-drag":  // "title": that tab's row hands over its drag, as SwiftUI asks it to; the kinds it hands over land in dragtypes.txt
            if let window, let tab = window.state.tabs.last(where: { $0.displayTitle == argument }) {
                write(TabDrag.provider(for: tab).registeredTypeIdentifiers.joined(separator: " "), to: "dragtypes.txt")
            }
        case "tab-drop":  // "title": the tab being dragged comes over that tab's row and is let go of there; how it went lands in drop.txt
            guard let window else { write("no window", to: "drop.txt"); break }
            let tab = TabDrag.dragged.map { dragged -> NSPasteboardItem in
                let item = NSPasteboardItem()
                item.setString(dragged.tabID.uuidString, forType: NSPasteboard.PasteboardType(UTType.winkTab.identifier))
                return item
            }
            standInDrop(on: argument, in: window, carrying: tab.map { [$0] } ?? []) { [weak self] in self?.write($0, to: "drop.txt") }
        case "link-drop":  // "title|new|address|address-own url|text|file|pagefile value[ | value…]": a drag of links, words or files let
            // go of on that tab's row (or the New Tab row, or the address bar); how it went lands in drop.txt
            guard let window else { write("no window", to: "drop.txt"); break }
            // (A title with spaces: the words up to the kind.)
            let words = argument.components(separatedBy: " ")
            guard let kind = words.firstIndex(where: { ["url", "text", "file", "pagefile"].contains($0) }), kind > 0 else {
                write("say what: url, text, file or pagefile", to: "drop.txt"); break
            }
            // ("address-own": the address bar, the drag having come out of it: its page's own link, dragged and let go of there.)
            let place = words[..<kind].joined(separator: " ")
            standInDrop(on: place == "address-own" ? "address" : place, in: window, carrying: carried(words[kind...].joined(separator: " ")),
                        fromThatBar: place == "address-own") { [weak self] in
                self?.write($0, to: "drop.txt")
            }
        case "tab-drag-began":  // "x y": as AppKit tells the row's hosting view, the drag began there, on the screen
            let numbers = argument.split(separator: " ").compactMap { Double($0) }
            if numbers.count >= 2 { TabDrag.began(at: NSPoint(x: numbers[0], y: numbers[1]), in: window?.window) }
        case "tab-drag-end":  // "x y [over=n] [held]": the drag ends at that point on the screen, taken by no list:
            // over browser window n (none of Wink's without it); "held": the button still down (given up, with Esc)
            let words = argument.split(separator: " ").map(String.init)
            let numbers = words.compactMap { Double($0) }
            let over = words.first { $0.hasPrefix("over=") }.flatMap { Int($0.dropFirst(5)) }
                .flatMap { app.windows.indices.contains($0) ? app.windows[$0] : nil }
            if numbers.count >= 2 {
                TabDrag.ended(at: NSPoint(x: numbers[0], y: numbers[1]), operation: [], givenUp: words.contains("held"), over: over)
            }
        case "alert-answer": alertAnswer = argument  // the button to pick in the next question (see answer(_:))
        case "other-app":  // "kind=App Name": the app that opens links of that kind, as far as this hidden Wink knows
            let pair = argument.split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2 { otherApps[pair[0].lowercased()] = pair[1] }
        case "export-pdf":  // "path": File › Export as PDF…, already told where; how it went lands in pdf.txt
            if let window, let tab = window.state.activeTab {
                let file = URL(fileURLWithPath: argument)
                window.exportPDF(of: tab, to: file) { [weak self] succeeded in
                    let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
                    self?.write("succeeded=\(succeeded) size=\(size) name=\(window.pdfFileName(for: tab))", to: "pdf.txt")
                }
            }
        case "save-page":  // "path": File › Save Page As…, already told where; how it went lands in savepage.txt
            if let window, let tab = window.state.activeTab {
                let file = URL(fileURLWithPath: argument)
                window.savePage(of: tab, to: file) { [weak self] succeeded in
                    let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
                    self?.write("succeeded=\(succeeded) size=\(size) name=\(window.fileName(for: tab, extension: "mhtml"))",
                                to: "savepage.txt")
                }
            }
        case "open-file": app.open(files: [URL(fileURLWithPath: argument)])  // File › Open File…, already chosen
        // The History view (History › Show All History): what its rows, its search, its Delete key and its menu do.
        case "history-view": app.showAllHistoryAction(nil)  // ⌘Y
        case "history-view-search": window?.history.query = argument
        case "history-view-open":  // "url[ tab|window]": a double-click on its row (with ⌘: "tab"), or Open in New Window
            let parts = argument.split(separator: " ").map(String.init)
            if let history = window?.history, let url = parts.first {
                history.open([url], inNewTab: parts.dropFirst().first == "tab", inNewWindow: parts.dropFirst().first == "window")
            }
        case "history-view-menu":  // "url[ url…][ | item]": the right-click menu of those rows into menu.txt; with an item, chooses it
            let parts = argument.components(separatedBy: " | ")
            if let history = window?.history {
                let items = history.menuItems(for: parts[0].split(separator: " ").map(String.init))
                write(items.map { $0?.title ?? "-" }.joined(separator: "\n"), to: "menu.txt")
                if parts.count > 1, let item = items.compactMap({ $0 }).first(where: { $0.title == parts[1] }) { item.perform() }
            }
        case "history-view-more": window?.history.loadMore()  // (as the list's end comes into view)
        // The Bookmarks view (Bookmarks › Show All Bookmarks): what its rows, its search and its menu do.
        case "bookmarks-view": app.showAllBookmarksAction(nil)  // ⌥⌘B
        case "bookmarks-view-search": window?.bookmarks.query = argument
        case "bookmarks-view-open":  // "url[ tab|window]": a double-click on its row (with ⌘: "tab"), or Open in New Window
            let parts = argument.split(separator: " ").map(String.init)
            if let bookmarks = window?.bookmarks, let url = parts.first {
                bookmarks.open([url], inNewTab: parts.dropFirst().first == "tab", inNewWindow: parts.dropFirst().first == "window")
            }
        case "bookmarks-view-menu":  // "url[ url…][ | item]": the right-click menu of those rows into menu.txt; with an item, chooses it
            let parts = argument.components(separatedBy: " | ")
            if let bookmarks = window?.bookmarks {
                let items = bookmarks.menuItems(for: parts[0].split(separator: " ").map(String.init))
                write(items.map { $0?.title ?? "-" }.joined(separator: "\n"), to: "menu.txt")
                if parts.count > 1, let item = items.compactMap({ $0 }).first(where: { $0.title == parts[1] }) { item.perform() }
            }
        case "bookmarks-view-folder-menu":  // "folder[ | item]" (no folder: Wink's own heading): its right-click menu into menu.txt; with an item, chooses it
            let parts = argument.components(separatedBy: " | ")
            if let bookmarks = window?.bookmarks {
                let items = bookmarks.folderMenuItems(for: parts[0])
                write(items.map { $0?.title ?? "-" }.joined(separator: "\n"), to: "menu.txt")
                if parts.count > 1, let item = items.compactMap({ $0 }).first(where: { $0.title == parts[1] }) { item.perform() }
            }
        case "bookmarks-add":  // "url | title | folder": a bookmark as an import brings one (folder "" for Wink's own), added now
            let parts = argument.components(separatedBy: " | ")
            if parts.count == 3 {
                _ = HistoryStore.shared.importBookmarks([BookmarkEntry(url: parts[0], title: parts[1], folder: parts[2], added: Date())])
            }
        case "history-view-fill":  // "count": that many pages of a made-up site in the history, a minute apart, from an hour ago
            let count = Int(argument) ?? 0
            let start = Date().addingTimeInterval(-3600)
            _ = HistoryStore.shared.importVisits((0..<count).map {
                HistoryEntry(url: "http://wink-history-fill.test/\($0)", title: "Fill \($0)", visitCount: 1,
                             lastVisit: start.addingTimeInterval(-Double($0) * 60))
            })
        case "history-visits":  // "url count days[ title]": that page visited that many times, the last that many days ago
            let parts = argument.split(separator: " ", maxSplits: 3).map(String.init)
            if parts.count >= 3, let count = Int(parts[1]), let days = Double(parts[2]) {
                _ = HistoryStore.shared.importVisits([HistoryEntry(url: parts[0], title: parts.count > 3 ? parts[3] : "",
                                                                   visitCount: count,
                                                                   lastVisit: Date().addingTimeInterval(-days * 86_400))])
            }
        case "history-view-age":  // "url days": that page last visited that many days ago (at this time of day)
            let parts = argument.split(separator: " ").map(String.init)
            if parts.count == 2, let days = Double(parts[1]) {
                HistoryStore.shared.setLastVisit(parts[0], to: Date().addingTimeInterval(-days * 86_400))
                window?.history.reload()
            }
        case "continue-activity":
            // "[other] address": a page handed over from another device (Handoff), as the Mac hands it to Wink, or
            // with "other" an activity of some other kind. Made, never made current. (An activity takes only an
            // http or https address: setting any other raises an exception.)
            let words = argument.split(separator: " ").map(String.init)
            let activity = NSUserActivity(activityType: words.first == "other" ? "app.wink.browser.test.other" : NSUserActivityTypeBrowsingWeb)
            if let url = words.last.flatMap(URL.init(string:)), ["http", "https"].contains(url.scheme ?? "") { activity.webpageURL = url }
            let taken = app.application(NSApp, willContinueUserActivityWithType: activity.activityType)
                && app.application(NSApp, continue: activity, restorationHandler: { _ in })
            write("taken=\(taken)", to: "handoff.txt")
        case "find-board": write("text=\(FindPasteboard.text)", to: "findboard.txt")  // what Find shares with other apps
        case "resize":  // "width height" in points, keeping the window's top-left corner
            let numbers = argument.split(separator: " ").compactMap { Double($0) }
            if let nsWindow = window?.window, numbers.count == 2 {
                let frame = nsWindow.frame
                nsWindow.setFrame(NSRect(x: frame.minX, y: frame.maxY - numbers[1], width: numbers[0], height: numbers[1]),
                                  display: true)
            }
        case "sleep-now", "sleep-keep":
            // Every tab not in front, or "title": only the tabs of that name. "sleep-now" puts them to sleep even if
            // their views go for it (their lists of pages behind and ahead kept as addresses); "sleep-keep" as the
            // sleeper does.
            let keepingHistory = command == "sleep-keep"
            for controller in app.windows {
                for tab in controller.state.tabs where tab.id != controller.state.activeTabID
                    && (argument.isEmpty || tab.displayTitle == argument) { tab.sleep(evenWithoutView: !keepingHistory) }
            }
        case "sleep-sweep":  // the sleeper's own rules, now, as if every tab had been idle long enough; "timed": its
            TabSleeper.shared.sweep(everyIdleTab: argument != "timed")  // minute's sweep, by idle time and pressure
        case "memory-pressure":  // "normal|warning|critical": as if macOS said the Mac's memory pressure is now that
            TabSleeper.shared.memoryPressure(["warning": .warning, "critical": .critical][argument] ?? .normal)
        case "low-power":  // "on|off": as if the Mac went into Low Power Mode, or out of it
            TabSleeper.shared.setLowPower(argument == "on")
        case "tab-idle":  // "minutes title": the tabs of that name last used that many minutes ago, for the sleeper
            let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
            if parts.count == 2, let minutes = Double(parts[0]) {
                for controller in app.windows {
                    for tab in controller.state.tabs where tab.displayTitle == parts[1] {
                        tab.lastActive = Date().addingTimeInterval(-minutes * 60)
                    }
                }
            }
        case "sleep-setting":  // "minutes" (0: never): Settings › Performance, "Put inactive tabs to sleep after"
            if let minutes = Int(argument) { WinkSettings.shared.tabSleepMinutes = minutes }
        case "history-menu":  // "back|forward": what holding that button lists, into history.txt
            let menu = window?.historyMenu(forward: argument == "forward")
            let titles = menu?.items.map { "\($0.title) | \($0.toolTip ?? "")" } ?? []
            try? (titles.isEmpty ? "(empty)" : titles.joined(separator: "\n"))
                .write(to: directory!.appendingPathComponent("history.txt"), atomically: true, encoding: .utf8)
        case "history-pick":  // "back|forward n": picks the nth item of that list
            let words = argument.split(separator: " ").map(String.init)
            if let window, let menu = window.historyMenu(forward: words.first == "forward"),
               let index = words.count > 1 ? Int(words[1]) : 0, menu.items.indices.contains(index) {
                window.historyMenuPicked(menu.items[index])
            }
        case "swipe-setting":
            // "on|off": the Mac's "Swipe between pages" setting, as this Wink alone sees it. Nothing is
            // saved. The Mac reads the setting once, at the first swipe: send this before any.
            let defaults = UserDefaults.standard
            var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
            arguments["AppleEnableSwipeNavigateWithScrolls"] = argument == "on"
            defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
            defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        case "swipe-gesture":
            // "back|forward [far=0.16] [down=0] [picture=/path.png]": a whole two-finger swipe, played
            // as a trackpad would send it. What the recogniser made of it lands in swipegesture.txt.
            let words = argument.split(separator: " ").map(String.init)
            var options: [String: String] = [:]
            for word in words.dropFirst() {
                let pair = word.split(separator: "=", maxSplits: 1).map(String.init)
                if pair.count == 2 { options[pair[0]] = pair[1] }
            }
            guard WinkWebView.swipeNavigationAvailable, let view = window?.state.activeTab?.webView else {
                write("no recogniser", to: "swipegesture.txt")
                break
            }
            view.performSwipeGestureForward(words.first == "forward", far: Double(options["far"] ?? "") ?? 0.16,
                                            down: Double(options["down"] ?? "") ?? 0, picture: options["picture"]) { [weak self] trace in
                self?.write(trace, to: "swipegesture.txt")
            }
        case "context-menu":  // "css selector[ | item to choose]": right-clicks that element; the menu lands in menu.txt
            let parts = argument.components(separatedBy: " | ")
            if let tab = window?.state.activeTab, let view = tab.webView {
                Task { [directory] in
                    var text = "(no menu)"
                    let quoted = String(data: (try? JSONSerialization.data(withJSONObject: [parts[0]])) ?? Data(), encoding: .utf8) ?? "[]"
                    let script = "(() => { const e = document.querySelector(\(quoted)[0]); if (!e) return null; e.scrollIntoView({block: 'center'}); const r = e.getBoundingClientRect(); return [r.left + Math.min(r.width / 2, 20), r.top + r.height / 2]; })()"
                    if let point = (try? await tab.cdp.evaluateInPage(script)) as? [Any], point.count == 2,
                       let x = (point[0] as? NSNumber)?.doubleValue, let y = (point[1] as? NSNumber)?.doubleValue {
                        view.captureNextContextMenuChoosing(parts.count > 1 ? parts[1] : nil)
                        for type in ["mousePressed", "mouseReleased"] {
                            _ = try? await tab.cdp.send("Input.dispatchMouseEvent", [
                                "type": type, "x": x, "y": y, "button": "right", "buttons": type == "mousePressed" ? 2 : 0,
                                "clickCount": 1,
                            ], timeout: 5)
                        }
                        // (Up to 5 s: at the end of a long run, a page can take more than a second to answer.)
                        for _ in 0..<100 where view.capturedContextMenu == nil { try? await Task.sleep(for: .milliseconds(50)) }
                        if let menu = view.capturedContextMenu { text = menu.joined(separator: "\n") }
                    } else {
                        text = "(no such element)"
                    }
                    try? text.write(to: directory!.appendingPathComponent("menu.txt"), atomically: true, encoding: .utf8)
                }
            }
        case "copied":  // what the page menus' copy commands last wrote, into copied.txt
            let board = NSPasteboard(name: NSPasteboard.Name(Self.copiesPasteboard))
            let types = (board.pasteboardItems?.first?.types ?? []).map(\.rawValue).sorted().joined(separator: ",")
            let png = board.data(forType: .png).flatMap { NSBitmapImageRep(data: $0) }
            try? "text=\(board.string(forType: .string) ?? "") types=\(types) picture=\(png.map { "\($0.pixelsWide)x\($0.pixelsHigh)" } ?? "none")"
                .write(to: directory!.appendingPathComponent("copied.txt"), atomically: true, encoding: .utf8)
        case "site-info":  // "close": the site's information goes; "certificate": its Show Certificate button
            if argument == "close" { window?.siteInfo.close() }
            if argument == "certificate" { window?.siteInfo.showCertificate() }
        case "connection":  // how the page in front came over HTTPS (the engine's own account), into connection.txt
            let info = window?.state.activeTab?.webView?.connectionInfo
            let dates = ISO8601DateFormatter()
            let text = info.map {
                "errors=\($0.certificateErrors) status=\(String($0.certificateStatus, radix: 16)) subject=\($0.subject) "
                    + "issuer=\($0.issuer) from=\($0.validFrom.map(dates.string) ?? "-") "
                    + "until=\($0.validUntil.map(dates.string) ?? "-") chain=\($0.chain.count)"
            } ?? "none"
            try? text.write(to: directory!.appendingPathComponent("connection.txt"), atomically: true, encoding: .utf8)
        case "downloads": window?.state.downloadsVisible.toggle()
        case "render":  // draws a piece of interface that lives outside the window into <name>.png
            switch argument {
            case "downloads": render(DownloadsPopover(inPrivateWindow: window?.state.isPrivate == true), name: "downloads", in: window)
            case "website-data": render(WebsiteDataSheet(), name: "website-data", in: window)  // (Settings › Privacy's sheet)
            case "popups":
                if let window, let tab = window.state.activeTab {
                    render(PopupsPopover(tab: tab, controller: window), name: "popups", in: window)
                }
            case "site-info":  // what the lock at the start of the address shows, for the tab in front
                if let tab = window?.state.activeTab, let info = SiteInfo.of(tab) {
                    render(SiteInfoPopover(info: info, showCertificate: {}), name: "site-info", in: window)
                }
            case "shields":  // the privacy shield's popover, for the tab in front
                if let tab = window?.state.activeTab { render(ShieldsPopover(tab: tab), name: "shields", in: window) }
            case "privacy-settings": render(PrivacySettings().frame(width: 560, height: 900), name: "privacy-settings", in: window)
            case "cards":  // the cards over the page (a snapshot can't wait for a page that is itself waiting for an answer)
                if let window {
                    render(HStack(spacing: 10) {
                        PromptStackView(state: window.state, controller: window).frame(width: 440)
                        ForEach(window.state.tabs.filter(\.hasWaitingDialog)) { tab in
                            HStack(spacing: 4) { Text(tab.displayTitle).font(.system(size: 12)); TabAsksMark(tab: tab) }
                        }
                    }.padding(10), name: "cards", in: window)
                }
            case "failure":  // what stands in for a page that didn't load, or stopped working
                if let window {
                    render(PageFailureView(state: window.state, controller: window).frame(width: 720, height: 440),
                           name: "failure", in: window)
                }
            default: NSLog("[wink] nothing to render called %@", argument)
            }
        case "website-data":  // Settings › Privacy › Manage Website Data…: looks again (state: "website-data looks=")
            Task { await WebsiteData.shared.look() }
        case "website-data-remove":  // its Remove, for these sites ("a,b"); "all": its Remove All, unasked
            if argument == "all" {
                Task { await WebsiteData.shared.removeAll() }
            } else {
                Task { await WebsiteData.shared.remove(Set(argument.split(separator: ",").map(String.init))) }
            }
        case "downloads-clear":  // the list's Clear, in the window in front (an everyday one leaves private ones be)
            let inPrivate = window?.state.isPrivate == true
            DownloadManager.shared.clearFinished { inPrivate || !$0.isPrivate }
        case "popup-open":  // "Open" next to that address in the address bar's list of held-back windows
            if let window, let tab = window.state.activeTab { window.openBlockedPopup(argument, from: tab) }
        case "popups-allow":  // "on" or "off": the switch under that list, for the site of the page in front
            if let tab = window?.state.activeTab {
                PopupBlocking.setAllowed(argument == "on", for: tab.popupSite, isPrivate: tab.isPrivate)
            }
        case "close-window": window?.window?.performClose(nil)
        case "failure-details": window?.state.failureDetailsVisible.toggle()
        case "certificate-visit": if let window, let tab = window.state.activeTab { window.visitDespiteCertificateError(tab) }
        case "failure-leave": if let window, let tab = window.state.activeTab { window.leaveFailedPage(tab) }
        case "failure-copy": if let window, let tab = window.state.activeTab { window.openReadingListCopy(tab) }  // its Open Saved Copy
        case "failure-button":  // the failed page's Try Again (or Send Again)
            if let window, let tab = window.state.activeTab, let failure = tab.loadFailure {
                if FailureText.describe(failure).sendsForm { window.sendFormAgain(tab) } else { window.reload() }
            }
        case "back": window?.goBack()
        case "forward": window?.goForward()
        case "reload": window?.reload()
        case "stop": window?.stopLoading()
        case "strict-transport":  // does this host demand HTTPS (HSTS)? The answer lands in strict.txt
            (window?.state.defaultProfile ?? WinkProfile.default).requiresStrictTransport(forHost: argument) { [directory] strict, reason in
                try? "\(argument) strict=\(strict) | \(reason)".write(to: directory!.appendingPathComponent("strict.txt"),
                                                                      atomically: true, encoding: .utf8)
            }
        case "eval":  // runs page script; the result lands in eval.txt
            if let tab = window?.state.activeTab {
                Task { @MainActor [directory] in
                    let text: String
                    do { text = "ok " + String(describing: try await tab.cdp.evaluateInPage(argument) ?? "null") }
                    catch { text = "error \(error)" }
                    try? text.write(to: directory!.appendingPathComponent("eval.txt"), atomically: true, encoding: .utf8)
                }
            }
        case "reader-info":  // the front tab's Reader and its view, into reader.txt
            if let window, let tab = window.state.activeTab, let reader = tab.reader {
                let view = reader.view
                let place = view.window == nil ? "none" : view.window === window.window ? "own" : "other"
                write("on profile=\(view.profile === tab.profile ? "same" : "other") private=\(view.isPrivateBrowsing) "
                      + "window=\(place) hidden=\(view.isHiddenOrHasHiddenAncestor) frame=\(NSStringFromRect(view.frame)) "
                      + "page-hidden=\(tab.webView?.isHidden ?? true) above=\(view.superview.map { $0.subviews.firstIndex(of: view) ?? -1 } ?? -1)"
                      + ">\(tab.webView.flatMap { page in page.superview?.subviews.firstIndex(of: page) } ?? -1) "
                      + "source=\(reader.sourceURL) words=\(reader.article.words) minutes=\(reader.article.minutes) asked=\(reader.asked.rawValue)", to: "reader.txt")
            } else {
                write("off", to: "reader.txt")
            }
        case "reader-html":  // the front tab's Reader page as Wink wrote it, into reader.html
            write(window?.state.activeTab?.reader?.document ?? "(no reader)", to: "reader.html")
        case "reader-eval":  // runs script in the front tab's Reader page (not the page's); the result lands in eval.txt
            if let reader = window?.state.activeTab?.reader {
                Task { @MainActor [directory] in
                    let text: String
                    do { text = "ok " + String(describing: try await reader.evaluate(argument) ?? "null") }
                    catch { text = "error \(error)" }
                    try? text.write(to: directory!.appendingPathComponent("eval.txt"), atomically: true, encoding: .utf8)
                }
            } else {
                write("error no reader", to: "eval.txt")
            }
        case "download":  // "cancel|pause|resume|remove [index]" on the downloads list, newest first
            let words = argument.split(separator: " ").map(String.init)
            let items = DownloadManager.shared.items
            let index = words.count > 1 ? Int(words[1]) ?? 0 : 0
            if let verb = words.first, items.indices.contains(index) {
                let item = items[index]
                switch verb {
                case "cancel": DownloadManager.shared.cancel(item)
                case "pause": if !item.isPaused { DownloadManager.shared.togglePause(item) }
                case "resume": if item.isPaused { DownloadManager.shared.togglePause(item) }
                case "remove": DownloadManager.shared.remove(item)
                case "retry": DownloadManager.shared.retry(item)
                default: break
                }
            }
        case "download-folder":  // "<path>" or "downloads": as if that folder were chosen in Settings (no panel)
            WinkSettings.shared.downloadFolder = argument == "downloads" ? "" : argument
            AppDelegate.shared?.applyProfilePreferences()
        case "engine-pref":  // "<name>": the everyday profile's Chromium preference, as JSON, into pref.txt; "<name> <json>" sets it
            let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
            if parts.count > 1, let data = parts[1].data(using: .utf8),
               let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                var error: NSString?
                let done = WinkProfile.default.setPreference(parts[0], value: value, error: &error)
                write("set=\(done) error=\(error ?? "-")", to: "pref.txt")
            } else if let name = parts.first {
                let value = WinkProfile.default.preferenceValue(forName: name)
                let text = value.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys]) }
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "nil"
                write(text, to: "pref.txt")
            }
        case "translate-languages":  // "<codes, comma separated>": the languages Translate Page takes you to read; "system": the Mac's
            PageTranslator.preferredOverride = argument == "system" ? nil
                : argument.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        case "translate-status":  // "<source> <target>": whether the Mac can translate between them, into translate.txt
            let languages = argument.split(separator: " ").map(String.init)
            if languages.count == 2 {
                Task { @MainActor [weak self] in
                    let status = await PageTranslator.status(from: languages[0], to: languages[1])
                    self?.write(status, to: "translate.txt")
                }
            }
        case "translate-align":  // "<json>": PageTranslator.repaired on {"runs": [[piece|null, words, keep]], "pieces": [[id, keep, styled, original?]], "source"?, "target"?}, into translate.txt
            if let data = argument.data(using: .utf8), let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let runs = value["runs"] as? [[Any]], let pieces = value["pieces"] as? [[Any]] {
                let given = PageTranslator.repaired(
                    runs.map { PageTranslator.Run(piece: $0[0] as? Int, text: $0[1] as? String ?? "", keep: $0[2] as? Bool ?? false) },
                    to: pieces.map { (id: $0[0] as? Int ?? -1, keep: $0[1] as? Bool ?? false, styled: $0[2] as? Bool ?? false) },
                    originals: pieces.map { $0.count > 3 ? $0[3] as? String ?? "" : "" },
                    source: value["source"] as? String, target: value["target"] as? String)
                let answer = (try? JSONSerialization.data(withJSONObject: given.map { $0.map { $0 as Any } ?? NSNull() }))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "?"
                write(answer, to: "translate.txt")
            }
        case "offer-translation":  // "on" / "off": Settings' "Offer to translate pages in other languages"
            WinkSettings.shared.offerTranslation = argument == "on"
        case "page-zoom":  // "<percent>": Settings' page zoom
            WinkSettings.shared.pageZoom = Int(argument) ?? 100
            PageZoom.changed()
        case "min-font":  // "<size>": Settings' smallest font size (0: any size)
            WinkSettings.shared.minimumFontSize = Int(argument) ?? 0
            AppDelegate.shared?.applyProfilePreferences()
        case "download-ask":  // "on|off": Settings' "Ask where to save each download"
            WinkSettings.shared.askForEachDownload = argument == "on"
        case "download-answer":  // "<path>" or "cancel": what the user picks for the download being asked about
            DownloadAsking.shared.answer(argument == "cancel" ? nil : URL(fileURLWithPath: argument))
        case "prompt-fill":  // "first|second": the fields of the prompt on screen, in order
            if let prompt = cardOnTop(window) {
                for (field, value) in zip(prompt.fields, argument.components(separatedBy: "|")) { field.text = value }
            }
        case "prompt-button":  // "title": that button of the card on top
            cardOnTop(window)?.buttons.first { $0.title == argument }?.action()
        case "accept": cardOnTop(window)?.buttons.last?.action()
        case "deny": cardOnTop(window)?.buttons.first?.action()
        case "snapshot": snapshot()
        case "state":
            var lines: [String] = []
            for window in NSApp.windows {
                lines.append("window \(window.windowNumber) visible=\(window.isVisible) key=\(window.isKeyWindow) frame=\(NSStringFromRect(window.frame)) title=\(window.title) class=\(type(of: window)) alpha=\(window.alphaValue)")
            }
            lines.append("windows open=\(app.windows.count) in memory=\(BrowserWindowController.liveCount)")
            let display = DisplayOptions.shared
            lines.append("display contrast=\(display.increaseContrast) transparency=\(display.reduceTransparency) "
                         + "differentiate=\(display.differentiateWithoutColor) motion=\(Motion.shared.reduced)")
            lines.append("sleeper pressure=\(TabSleeper.shared.pressure) minutes=\(WinkSettings.shared.tabSleepMinutes) "
                         + "low-power=\(TabSleeper.shared.lowPower)")
            lines.append("tab drag listening=\(TabDrag.listening) steady=\(TabDrag.steady) dragged=\(TabDrag.draggedTab?.tab.displayTitle ?? "-")")
            lines.append("suggestions on=\(WinkSettings.shared.searchSuggestions) asked=\(SearchSuggestions.shared.asked) "
                         + "kept=\(SearchSuggestions.shared.keptCount)")
            lines.append(CommandBarController.shared.debugSummary)
            lines.append("task manager open=\(TaskManager.isOpen) "
                         + "timer=\(TaskManager.model.isMeasuring) rows=\(TaskManager.model.debugRows)")
            lines.append(Listening.shared.debugSummary)
            lines.append(PrivacyReport.shared.debugSummary)
            for screen in NSScreen.screens {
                lines.append("screen frame=\(NSStringFromRect(screen.frame)) visible=\(NSStringFromRect(screen.visibleFrame))")
            }
            for controller in app.windows {
                let s = controller.state
                lines.append("browser window: tabs=\(s.tabs.count) active=\(s.activeTab?.displayTitle ?? "-") sidebar=\(s.sidebarVisible) fullscreen=\(s.contentFullscreen) prompts=\(s.shownPrompts.map(\.title)) front=\(controller === app.activeWindow) private=\(s.isPrivate) frame=\(controller.window.map { NSStringFromRect($0.frame) } ?? "-")")
                let shownDownloads = DownloadManager.shared.shown(inPrivateWindow: s.isPrivate)
                lines.append("  downloads shown=[\(shownDownloads.map(\.fileName).joined(separator: ","))] active=\(shownDownloads.activeCount)")
                for prompt in s.shownPrompts {
                    lines.append("  prompt title=\(prompt.title) | message=\(prompt.message.replacingOccurrences(of: "\n", with: " / ")) | fields=\(prompt.fields.map(\.label)) | buttons=\(prompt.buttons.map(\.title))")
                }
                for tab in s.tabs {
                    lines.append("  tab \(AgentHub.shortID(tab)) asleep=\(tab.isAsleep) postponed=\((tab.sleepPostponedUntil ?? .distantPast) > Date()) loading=\(tab.isLoading) back=\(tab.canGoBack) forward=\(tab.canGoForward) kept=\(tab.keptHistory.map { "\($0.index + 1)/\($0.pages.count)" } ?? "-") restoring=\(tab.webView?.restoringHistory ?? false) failure=\(tab.loadFailure.map { String($0.code) } ?? "none") certificate=\(tab.certificateError.map { "\($0.errorCode) passable=\($0.allowsException) strict=\($0.strictTransport) subject=\($0.subject) issuer=\($0.issuer)" } ?? "none") insecure=\(tab.hasCertificateProblem) waiting=\(tab.hasWaitingCard || tab.hasWaitingDialog) reader=\(tab.reader != nil ? "on" : tab.readerAvailable ? "available" : "-") zoom=\(tab.zoomPercent) blocked=\(tab.blockedCount) title=\(tab.title.prefix(60)) owner=\(tab.agentOwnerName ?? "-") view=\(tab.webView.map { "\(NSStringFromRect($0.frame)) hidden=\($0.isHidden) super=\($0.superview != nil)" } ?? "nil") \(tab.url)")
                }
                if let words = s.translation {
                    let text = words.text.replacingOccurrences(of: "\n", with: " / ")
                    lines.append("  translation text=\(text) | at=\(Int(words.point.x.rounded())),\(Int(words.point.y.rounded())) | tab=\(words.tabID == s.activeTabID ? "front" : "other")")
                }
                if let tab = s.activeTab, tab.hasCrashed {  // what stands in for its page (PageFailureView)
                    let text = CrashText.describe(endedInTaskManager: tab.endedInTaskManager)
                    lines.append("  stopped page: \(text.title) | \(text.detail)")
                }
                if let tab = s.activeTab, let failure = tab.loadFailure, tab.certificateError == nil {
                    let text = FailureText.describe(failure)
                    lines.append("  failure page: \(text.title) | \(text.detail)")
                    lines.append("  failure button=\(text.button) form=\(failure.fromForm)")
                }
                if let tab = s.activeTab, let failure = tab.loadFailure, tab.certificateError == nil,
                   FailureText.describe(failure).isConnectivity {
                    // (Its Open Saved Copy: a page of the Reading List, kept.)
                    lines.append("  failure offers saved-copy=\(ReadingList.shared.copy(of: failure.url) != nil)")
                }
                if let failure = s.activeTab?.loadFailure {
                    lines.append("  failure said=\(failure.description) of=\(failure.url)")
                }
                // Where Back and Forward are, for "click": the middle of each, in the window's points from its top-left.
                var buttons: [String] = []
                func find(_ view: NSView) {
                    if let button = view as? ReaderBarButton, !button.isHiddenOrHasHiddenAncestor {
                        let middle = controller.root.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), from: button)
                        buttons.append("Reader=\(Int(middle.x)),\(Int(middle.y)),\(button.accessibilityLabel() == "Hide Reader" ? "hide" : "show")")
                    }
                    if let button = view as? HistoryButton, !button.isHiddenOrHasHiddenAncestor {
                        let middle = controller.root.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), from: button)
                        let name = (button.toolTip ?? "").components(separatedBy: " ").first ?? ""
                        buttons.append("\(name)=\(Int(middle.x)),\(Int(middle.y)),\(button.isEnabled ? "on" : "off")")
                    }
                    view.subviews.forEach(find)
                }
                find(controller.root)
                lines.append("  buttons \(buttons.joined(separator: " "))")
                lines.append("  \(controller.addressEditor.debugSummary)")
                lines.append("  translate button=\(controller.addressEditor.translateButtonSummary) "
                             + "tab=\(s.activeTab.map { PageTranslator.summary($0.translation) } ?? "-") "
                             + "keeps=\(s.activeTab?.translatesFrom ?? "-") download=\(s.languageDownload.map { "\($0.source)>\($0.target)" } ?? "-") "
                             + "requests=\(s.activeTab?.translationRequests ?? 0)")
                // The lock's information: where its target is, whether it's up, and what it says of the page in front.
                let site = s.activeTab.flatMap(SiteInfo.of)
                lines.append("  site info target=\(controller.addressEditor.siteInfoTargetSummary) shown=\(controller.siteInfo.isShown) "
                             + "kind=\(site?.kind.rawValue ?? "-") to=\(site?.certificate?.subject ?? "-") "
                             + "by=\(site?.certificate?.issuer ?? "-") "
                             + "until=\(site?.certificate?.validUntil.map { ISO8601DateFormatter().string(from: $0) } ?? "-") "
                             + "chain=\(site?.certificate?.chain.count ?? 0) certificate=\(controller.siteInfo.certificateShown ?? "-") "
                             + "problem=\(site.map { $0.problem.isEmpty ? "-" : $0.problem } ?? "-")")
                lines.append("  zoom chip=\(controller.addressEditor.zoomChipSummary) notice=\(s.notice ?? "-") "
                             + "kept=[\(SiteZoom.keptHosts.joined(separator: ","))]")
                // Hide Distracting Items: whether parts are being picked, what is outlined and where in the window (from
                // its top-left), how many were hidden this time and how the last are found again, and the bar's chip.
                let picker = controller.hidePicker
                var outlined = "-"
                if let shown = picker.outlined, let page = picker.tab?.webView {
                    let box = controller.root.convert(shown.rect, from: page)
                    outlined = "\(shown.name)@\(Int(box.minX.rounded())),\(Int(box.minY.rounded())),\(Int(box.width.rounded())),\(Int(box.height.rounded()))"
                }
                var bar = "-"
                if let frame = controller.root.content.hideBarFrame {
                    let box = controller.root.convert(frame, from: controller.root.content.subviews.first)
                    bar = "\(Int(box.minX.rounded())),\(Int(box.minY.rounded())),\(Int(box.width.rounded())),\(Int(box.height.rounded()))"
                }
                lines.append("  keys=\(controller.root.content.keysDescription) " + controller.history.debugSummary)
                lines.append("  " + controller.bookmarks.debugSummary)
                var listenBar = "-"
                if let frame = controller.root.content.listenBarFrame {
                    let box = controller.root.convert(frame, from: controller.root.content.subviews.first)
                    listenBar = "\(Int(box.minX.rounded())),\(Int(box.minY.rounded())),\(Int(box.width.rounded())),\(Int(box.height.rounded()))"
                }
                lines.append("  listen bar=\(listenBar)")
                lines.append("  hiding picking=\(picker.isOn) outlined=\(outlined) hidden-now=\(s.hiddenThisTime) bar=\(bar) "
                             + "last=[\(picker.lastHidden.joined(separator: " , "))] "
                             + "told=[\(s.activeTab?.hiddenItemsTold?.script.pages.joined(separator: " , ") ?? "")] "
                             + "here=\(s.activeTab.map { HiddenItems.shared.count(in: $0) } ?? 0) "
                             + "chip=\(controller.addressEditor.hiddenChipSummary)")
                // (Wink's own movement: Reduce Motion, the aurora inside and around the page, the agent's eye, its effects.)
                let content = controller.root.content
                lines.append("  motion reduced=\(Motion.shared.reduced) aurora \(content.glow.debugMotion) "
                             + "around \(controller.root.outerGlow.debugMotion) eye blinking=\(content.agentOverlay.debugEyeBlinking) "
                             + "effects=[\(content.agentOverlay.debugEffects.joined(separator: ","))]")
                lines.append("  find visible=\(s.findBarVisible) query=\(s.findQuery) "
                             + "match=\(s.activeTab?.findActiveMatch ?? 0)/\(s.activeTab?.findMatches ?? 0)")
                if let tab = s.activeTab {
                    lines.append("  sound playing=\(tab.isPlayingAudio) muted=\(tab.isAudioMuted)")
                    lines.append("  popups held=\(tab.blockedPopups) allowed=\(PopupBlocking.allows(tab.popupSite, isPrivate: tab.isPrivate)) "
                                 + "for good=\(WinkSettings.shared.popupSites)")
                }
                // Pages that have asked something and wait for the answer, pages told to keep quiet, pages that crashed.
                let shownIDs = Set(s.shownPrompts.map(\.id))
                lines.append("  cards waiting=\(s.prompts.filter { !shownIDs.contains($0.id) }.map(\.title))")
                lines.append("  page questions waiting=\(s.tabs.filter(\.hasWaitingDialog).map(\.displayTitle)) "
                             + "silenced=\(s.tabs.filter { $0.webView?.silencesJavaScriptDialogs == true }.map(\.displayTitle)) "
                             + "crashed=\(s.tabs.filter(\.hasCrashed).map(\.displayTitle)) "
                             + "ended=\(s.tabs.filter(\.endedInTaskManager).map(\.displayTitle))")
                // Pages whose process the engine ended because they held on to a tab that was sent elsewhere
                // (in all windows, since launch). A page that is only slow must never be one of them.
                lines.append("  pages ended to leave=\(WinkWebView.pagesEndedToLeave)")
                lines.append("  root=\(NSStringFromRect(controller.root.frame)) content=\(NSStringFromRect(controller.root.content.frame)) tabs=\(WinkSettings.shared.tabPlacement.rawValue)")
                if let nsWindow = controller.window {
                    let responder = nsWindow.firstResponder.map { String(describing: type(of: $0)) } ?? "none"
                    // Whose it is: the page in front's, another tab's (hidden) page's, or the window's own chrome.
                    var holder = "-"
                    if let view = nsWindow.firstResponder as? NSView {
                        holder = "chrome"
                        for tab in s.tabs {
                            if let reader = tab.reader?.view, view === reader || view.isDescendant(of: reader) {
                                holder = tab.id == s.activeTab?.id ? "reader" : "hidden-reader"
                            }
                            guard let page = tab.webView, view === page || view.isDescendant(of: page) else { continue }
                            holder = tab.id == s.activeTab?.id ? "page" : "hidden-page"
                        }
                    }
                    lines.append("  first responder=\(responder) of=\(holder) \(controller.root.debugChromeSummary)")
                    // Where the window server drags the window instead of clicking (AppKit's own description).
                    let selector = NSSelectorFromString("_lastDragRegionDataDescription")
                    if nsWindow.responds(to: selector),
                       let description = nsWindow.perform(selector)?.takeUnretainedValue() as? String {
                        let rows = description.split(separator: "\n").dropFirst()
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                        lines.append("  drag region (window coords, bottom-left): \(rows.isEmpty ? "none" : rows.joined(separator: " "))")
                    }
                }
                if let nsWindow = controller.window, let close = nsWindow.standardWindowButton(.closeButton) {
                    // All three: they must share one line (AppKit lays them out one by one).
                    let lights: [String] = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { type in
                        guard let button = nsWindow.standardWindowButton(type) else { return nil }
                        return NSStringFromRect(controller.root.convert(button.convert(button.bounds, to: nil), from: nil))
                    }
                    lines.append("  traffic lights=\(lights.joined(separator: " ")) hidden=\(close.isHidden) titlebar=\(nsWindow.frame.height - nsWindow.contentLayoutRect.height)")
                }
            }
            for item in DownloadManager.shared.items {
                lines.append("download \(item.fileName) id=\(item.id) private-window=\(item.isPrivate) received=\(item.received) total=\(item.total) complete=\(item.isComplete) canceled=\(item.isCanceled) failed=\(item.isFailed) paused=\(item.isPaused) source=\(item.source != nil) retry=\(item.canRetry) finder=\(DownloadProgress.shared.summary(for: item.id)) | \(item.statusText)")
            }
            lines.append(HiddenItems.shared.debugSummary)
            lines.append(ReadingList.shared.debugSummary)
            let siteData = WebsiteData.shared
            lines.append("website-data looks=\(siteData.looks) looking=\(siteData.isLooking) sites=["
                         + siteData.sites.map { "\($0.name)=\($0.kinds.sorted().map(\.name).joined(separator: "+"))" }.joined(separator: ",") + "]")
            let engineDefault = window?.state.activeTab?.webView.map { Int((pow(1.2, $0.defaultZoomLevel) * 100).rounded()) }
            lines.append("page-zoom setting=\(WinkSettings.shared.pageZoom) engine-default=\(engineDefault.map(String.init) ?? "-")")
            lines.append("text smallest=\(WinkSettings.shared.minimumFontSize) "
                         + "engine=\(WinkProfile.default.preferenceValue(forName: "webkit.webprefs.minimum_font_size") ?? "nil")")
            let waiting = DownloadAsking.shared.waiting
            let chosen = WinkSettings.shared.downloadFolder
            lines.append("download-place folder=\(DownloadManager.folder.path) chosen=\(chosen.isEmpty ? "-" : chosen) "
                         + "engine=\(WinkProfile.default.preferenceValue(forName: "download.default_directory") as? String ?? "nil") "
                         + "ask=\(WinkSettings.shared.askForEachDownload) asking=\(waiting.count)"
                         + (waiting.first.map { " first=\($0.name) in=\($0.folder.path)" } ?? ""))
            lines.append("downloads active=\(DownloadManager.shared.activeCount) dock=\(DownloadProgress.shared.badge) kept views=\(WinkWebView.viewsKeptForDownloads) list=\(app.windows.contains { $0.state.downloadsVisible })")
            lines.append("blocker rules=\(WinkContentBlocker.ruleCount) cookie_controls_mode=\(WinkProfile.default.preferenceValue(forName: "profile.cookie_controls_mode") ?? "nil") webrtc=\(WinkProfile.default.preferenceValue(forName: "webrtc.ip_handling_policy") ?? "nil")")
            lines.append("handoff offered=\(Handoff.shared.offered?.absoluteString ?? "-") advertised=\(Handoff.shared.isAdvertising)")
            lines.append("site records engagement=[\(SiteEngagement.keptHosts.joined(separator: ","))] "
                         + "zoom=[\(SiteZoom.keptHosts.joined(separator: ","))] "
                         + "chromium-history=\(WinkProfile.default.preferenceValue(forName: "history.saving_disabled") as? Bool == true ? "off" : "on")")
            try? lines.joined(separator: "\n").write(to: directory!.appendingPathComponent("state.txt"), atomically: true, encoding: .utf8)
        case "quit": NSApp.terminate(nil)
        default: NSLog("[wink] unknown debug command %@", command)
        }
    }
}

/// A drag as AppKit's drop methods see one, for the debug driver's stand-in
/// drops (DebugDriver.standInDrop): over one point of one window, carrying
/// what its pasteboard holds.
private final class StandInDrag: NSObject, NSDraggingInfo {
    let draggingDestinationWindow: NSWindow?
    let draggingLocation: NSPoint
    let draggingPasteboard: NSPasteboard
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1

    init(window: NSWindow, location: NSPoint, pasteboard: NSPasteboard) {
        draggingDestinationWindow = window
        draggingLocation = location
        draggingPasteboard = pasteboard
    }

    var draggingSourceOperationMask: NSDragOperation { .move }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    /// Where the drag began, if in Wink: the address bar it came out of ("address-own").
    var source: AnyObject?
    var draggingSource: Any? { source }
    var draggingSequenceNumber: Int { 1 }
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}


    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {
        var stop: ObjCBool = false
        for (index, item) in (draggingPasteboard.pasteboardItems ?? []).enumerated() {
            block(NSDraggingItem(pasteboardWriter: item), index, &stop)
            if stop.boolValue { break }
        }
    }
}
