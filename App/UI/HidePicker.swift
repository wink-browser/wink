import AppKit
import SwiftUI
import WinkEngine

/// View › Hide Distracting Items…: while it's on, the part of the page under the
/// pointer is outlined, and a click hides it, for good on that page
/// (HiddenItems). The page never sees the click, nor any other press over it.
/// Esc, Return or Done end it, and so do another page, another tab, Reader or
/// an agent taking the tab. What a click would hide is the page script's call
/// (HiddenItemsScripts): a layer over the page as a whole, else the thing there.
@MainActor
final class HidePicker {
    private unowned let controller: BrowserWindowController
    private(set) weak var tab: Tab?
    private var monitor: Any?
    private var asking: Task<Void, Never>?
    private var askingNumber = 0
    private var nextPoint: CGPoint?
    private var lastPoint: CGPoint?
    private var swallowing = false
    /// Development (DebugDriver `state`): what is outlined, and where in the page's view (points).
    private(set) var outlined: (name: String, rect: CGRect)?
    /// Development: how the parts hidden last are found again.
    private(set) var lastHidden: [String] = []

    init(controller: BrowserWindowController) {
        self.controller = controller
    }

    var isOn: Bool { tab != nil }

    func start(on tab: Tab) {
        guard !isOn, tab.webView != nil else { return }
        self.tab = tab
        lastHidden = []
        controller.state.hiddenThisTime = 0
        controller.state.hidePicking = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [
            .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp, .keyDown, .scrollWheel,
        ]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
        Task { _ = try? await tab.cdp.evaluate(HiddenItemsScripts.library + ";__winkHidden.choosing(true)", inWorld: HiddenItems.world) }
        if let window = controller.window, let point = pagePoint(window.mouseLocationOutsideOfEventStream) {
            lastPoint = point
            hover(point)
        }
    }

    func stop() {
        guard let tab else { return }
        self.tab = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        asking?.cancel()
        asking = nil
        askingNumber += 1
        nextPoint = nil
        lastPoint = nil
        swallowing = false
        outlined = nil
        controller.root.content.hideOverlay.show(nil)
        controller.state.hidePicking = false
        guard tab.webView != nil, !tab.isClosing else { return }
        Task { _ = try? await tab.cdp.evaluate("globalThis.__winkHidden && __winkHidden.choosing(false)", inWorld: HiddenItems.world) }
    }

    // MARK: - Events

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let tab, let window = controller.window, event.window === window else { return event }
        guard tab.webView != nil, !tab.isClosing, controller.state.activeTab === tab, tab.reader == nil,
              tab.agentOwnerID == nil else {
            stop()
            return event
        }
        switch event.type {
        case .keyDown:
            // Esc or Return: done (the page never gets them). Every other key does what it does.
            let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
            guard plain, [53, 36, 76].contains(event.keyCode) else { return event }
            stop()
            return nil
        case .mouseMoved, .scrollWheel:
            if let point = pagePoint(event.locationInWindow) {
                lastPoint = point
                hover(point, after: event.type == .scrollWheel ? 0.08 : 0)  // (a scroll moves the page under it first)
            } else {
                lastPoint = nil
                nextPoint = nil
                outline(nil)
            }
            return event
        case .leftMouseDown:
            guard let point = pagePoint(event.locationInWindow) else { return event }
            swallowing = true
            hide(at: point)
            return nil
        case .leftMouseDragged, .leftMouseUp:
            guard swallowing else { return event }
            if event.type == .leftMouseUp { swallowing = false }
            return nil
        case .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            return pagePoint(event.locationInWindow) == nil ? event : nil  // (no menu, no Back, over the page meanwhile)
        default:
            return event
        }
    }

    /// Where a point of the window is in the page's view (from its top-left), if it's over the page itself
    /// and not over something of Wink's in front of it (this bar, a card).
    private func pagePoint(_ location: NSPoint) -> CGPoint? {
        guard let view = tab?.webView, let content = controller.window?.contentView,
              let hit = content.hitTest(location), hit === view || hit.isDescendant(of: view) else { return nil }
        let point = view.convert(location, from: nil)
        return CGPoint(x: point.x, y: view.isFlipped ? point.y : view.bounds.height - point.y)
    }

    // MARK: - Asking the page

    private func hover(_ point: CGPoint, after delay: TimeInterval = 0) {
        nextPoint = point
        guard asking == nil else { return }
        let number = askingNumber
        asking = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            while let self, !Task.isCancelled, self.askingNumber == number, let point = self.nextPoint {
                self.nextPoint = nil
                let found = await self.ask("at", point)
                guard !Task.isCancelled, self.askingNumber == number, self.isOn else { return }
                self.outline(found)
            }
            if let self, self.askingNumber == number { self.asking = nil }
        }
    }

    private func hide(at point: CGPoint) {
        guard let tab else { return }
        let number = askingNumber
        Task { [weak self] in
            guard let self, let found = await self.ask("hide", point), self.askingNumber == number, self.tab === tab,
                  let selectors = found["selectors"] as? [String], !selectors.isEmpty else { return }
            HiddenItems.shared.add(selectors, unlocksScroll: found["unlock"] as? Bool ?? false, in: tab)
            self.lastHidden = selectors
            self.controller.state.hiddenThisTime += 1
            if let rect = self.rect(found) { self.controller.root.content.hideOverlay.vanish(rect) }
            self.outlined = nil
            if let point = self.lastPoint { self.hover(point, after: 0.05) }  // (what is under the pointer now)
        }
    }

    /// Asks the page's own world (its library put there again if the page has none yet).
    private func ask(_ function: String, _ point: CGPoint) async -> [String: Any]? {
        guard let tab, let view = tab.webView, view.bounds.width > 0, view.bounds.height > 0 else { return nil }
        let call = "__winkHidden.\(function)(\(Double(point.x / view.bounds.width)), \(Double(point.y / view.bounds.height)))"
        do {
            return try await tab.cdp.evaluate(call, inWorld: HiddenItems.world) as? [String: Any]
        } catch let error as CDPError where error.message.contains("__winkHidden") {
            let again = HiddenItemsScripts.library + ";__winkHidden.choosing(true);" + call
            return try? await tab.cdp.evaluate(again, inWorld: HiddenItems.world) as? [String: Any]
        } catch {
            return nil
        }
    }

    private func rect(_ found: [String: Any]?) -> CGRect? {
        guard let view = tab?.webView, let found, let x = found["x"] as? Double, let y = found["y"] as? Double,
              let width = found["w"] as? Double, let height = found["h"] as? Double else { return nil }
        let size = view.bounds.size
        return CGRect(x: x * size.width, y: y * size.height, width: width * size.width, height: height * size.height)
    }

    private func outline(_ found: [String: Any]?) {
        let rect = rect(found)
        outlined = rect.map { ((found?["name"] as? String) ?? "?", $0) }
        controller.root.content.hideOverlay.show(rect)
    }
}

/// Draws Hide Distracting Items' outline over the page, and the part just hidden going. Its
/// coordinates are the page view's (this view lies over it exactly). It never takes a click.
@MainActor
final class HideOverlayView: NSView {
    private let outline = CAShapeLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        outline.lineWidth = 2
        outline.opacity = 0
        layer?.addSublayer(outline)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            outline.strokeColor = NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor
            outline.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
        }
    }

    /// Just outside the part, so that its own corners stay inside the outline.
    private static func path(_ rect: CGRect) -> CGPath {
        let around = rect.insetBy(dx: -2, dy: -2)
        let radius = min(4, around.width / 2, around.height / 2)
        return CGPath(roundedRect: around, cornerWidth: max(0, radius), cornerHeight: max(0, radius), transform: nil)
    }

    /// Outlines a part of the page, or nothing.
    func show(_ rect: CGRect?) {
        CATransaction.begin()
        // (Gliding from one part to the next, unless Reduce Motion is on.)
        CATransaction.setAnimationDuration(Motion.shared.reduced ? 0 : 0.12)
        if let rect, rect.width >= 1, rect.height >= 1 {
            outline.path = Self.path(rect)
            outline.opacity = 1
        } else {
            outline.opacity = 0
        }
        CATransaction.commit()
    }

    /// The part just hidden: its outline fills, and fades (and shrinks a little, unless Reduce Motion is on).
    func vanish(_ rect: CGRect) {
        guard rect.width >= 1, rect.height >= 1 else { return }
        let ghost = CAShapeLayer()
        ghost.frame = bounds
        ghost.path = Self.path(rect)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            ghost.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.28).cgColor
            ghost.strokeColor = NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor
        }
        ghost.lineWidth = 2
        ghost.opacity = 0
        layer?.addSublayer(ghost)
        outline.opacity = 0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = Motion.shared.reduced ? 0.2 : 0.35
        var animations: [CAAnimation] = [fade]
        if !Motion.shared.reduced {
            // Shrinks toward its middle.
            let middle = CGPoint(x: rect.midX, y: rect.midY)
            var toward = CATransform3DMakeTranslation(middle.x, middle.y, 0)
            toward = CATransform3DScale(toward, 0.94, 0.94, 1)
            toward = CATransform3DTranslate(toward, -middle.x, -middle.y, 0)
            let shrink = CABasicAnimation(keyPath: "transform")
            shrink.fromValue = CATransform3DIdentity
            shrink.toValue = toward
            shrink.duration = fade.duration
            animations.append(shrink)
        }
        let group = CAAnimationGroup()
        group.animations = animations
        group.duration = fade.duration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ghost.add(group, forKey: "vanish")
        DispatchQueue.main.asyncAfter(deadline: .now() + fade.duration + 0.05) { ghost.removeFromSuperlayer() }
    }
}

/// The bar over the page while parts of it are being picked to hide.
struct HidePickerBarView: View {
    let state: BrowserWindowState
    let controller: BrowserWindowController

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "eye.slash")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(state.hiddenThisTime == 0 ? "Click what you’d like to hide"
                 : "\(state.hiddenThisTime) hidden. Click more, or Done")
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .fixedSize()
            Button("Done") { controller.stopHidingItems() }
                .controlSize(.small)
                .help("Stop hiding parts of the page (esc)")
        }
        .padding(.leading, 14)
        .padding(.trailing, 7)
        .padding(.vertical, 6)
        .background(Capsule().fill(.regularMaterial))
        .overlay(Capsule().strokeBorder(Theme.hairline))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        .padding(10)
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Hide Distracting Items")
    }
}
