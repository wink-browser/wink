import AppKit
import Observation
import SwiftUI

/// Re-runs `onChange` whenever anything read inside `track` changes.
@MainActor
final class ObservationLoop {
    private let track: () -> Void
    private let onChange: () -> Void
    private var active = true

    init(track: @escaping () -> Void, onChange: @escaping () -> Void) {
        self.track = track
        self.onChange = onChange
        observe()
    }

    private func observe() {
        guard active else { return }
        withObservationTracking(track) { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.active else { return }
                self.onChange()
                self.observe()
            }
        }
    }

    func cancel() { active = false }
}

/// A hosting view that never takes mouse events (decorative overlays).
final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Holds the cards over the page. While a page's own question is up
/// (PageDialog) it has the keys the page had: Return answers, Escape cancels,
/// as with the system alert such a question used to be.
final class PromptHostView: NSHostingView<PromptStackView> {
    /// Return (true) or Escape (false) was pressed; whether a card took it.
    var answer: ((Bool) -> Bool)?

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: if answer?(true) == true { return }  // Return, Enter
        case 53: if answer?(false) == true { return }      // Escape
        default: break
        }
        super.keyDown(with: event)
    }
}

/// Root of a browser window. Manual frame layout keeps resizing cheap and
/// predictable around the Chromium view.
@MainActor
final class BrowserRootView: NSView {
    unowned let controller: BrowserWindowController
    private let background = NSVisualEffectView()
    /// Under every other view at the top of the window (see TitlebarShieldView).
    private let titlebarShield = TitlebarShieldView()
    private let sidebarContainer = FlippedView()
    private let sidebarPeekBackground = NSVisualEffectView()
    private let header: SidebarHeaderView
    private let sidebarHost: NSHostingView<SidebarView>
    /// Tabs on top: the bar with the address, and the strip of tabs under it.
    private let topBar: TopBarView
    private let tabStripDrag = WindowDragView()
    private var tabStripHost: TabStripHostingView<TabStripView>!
    let content: ContentContainerView
    /// The aurora's spill onto the window around the card (behind it).
    let outerGlow = AuroraGlowView(placement: .outer)
    private let agentHost: NSHostingView<AgentPanelView>
    private let welcomeHost: NSHostingView<WelcomeOverlay>
    private let sidebarResizer = ResizeHandleView()
    private let agentResizer = ResizeHandleView()
    private var loop: ObservationLoop?
    private var trackingArea: NSTrackingArea?

    private var state: BrowserWindowState { controller.state }
    private var settings: WinkSettings { WinkSettings.shared }
    private var tabsOnTop: Bool { settings.tabPlacement == .top }

    /// The window's views are offered a key equivalent before the menu bar, and this view before any view in
    /// it, the page included: the browser's own keys are taken here (MainMenu.performBrowserShortcut).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if MainMenu.performBrowserShortcut(event, inPageFullscreen: state.contentFullscreen) { return true }
        return super.performKeyEquivalent(with: event)
    }

    /// The list that shows the window's tabs, and the hosting view it is in.
    var tabList: TabList { tabsOnTop ? .strip : .sidebar }
    var tabListHost: NSView { tabsOnTop ? tabStripHost : sidebarHost }

    init(controller: BrowserWindowController) {
        self.controller = controller
        header = SidebarHeaderView(controller: controller)
        sidebarHost = NSHostingView(rootView: SidebarView(state: controller.state, controller: controller))
        topBar = TopBarView(controller: controller)
        content = ContentContainerView(controller: controller)
        agentHost = NSHostingView(rootView: AgentPanelView(model: AgentPanelModel.shared, window: controller))
        welcomeHost = NSHostingView(rootView: WelcomeOverlay(controller: controller))
        super.init(frame: .zero)
        welcomeHost.safeAreaRegions = []
        // Winky's header shares the chrome's first row: its buttons sit on the
        // traffic lights' line instead of under AppKit's titlebar.
        agentHost.safeAreaRegions = []
        welcomeHost.isHidden = true

        background.material = .sidebar
        background.blendingMode = .behindWindow
        background.state = .followsWindowActiveState
        addSubview(background)
        titlebarShield.autoresizingMask = [.width]
        addSubview(titlebarShield)

        sidebarPeekBackground.material = .popover
        sidebarPeekBackground.blendingMode = .withinWindow
        sidebarPeekBackground.state = .active
        sidebarPeekBackground.wantsLayer = true
        sidebarPeekBackground.layer?.cornerRadius = 12
        sidebarPeekBackground.layer?.masksToBounds = true
        sidebarPeekBackground.isHidden = true

        sidebarContainer.wantsLayer = true
        sidebarContainer.addSubview(sidebarPeekBackground)
        sidebarContainer.addSubview(header)
        sidebarContainer.addSubview(sidebarHost)

        addSubview(outerGlow)
        addSubview(content)
        addSubview(agentHost)
        addSubview(sidebarContainer)  // above content so the peeking sidebar overlays it
        content.outerGlow = outerGlow

        addSubview(topBar)
        addSubview(tabStripDrag)
        tabStripHost = TabStripHostingView(rootView: TabStripView(state: controller.state, controller: controller) { [weak self] width in
            self?.tabStripHost?.interactiveWidth = width
        })
        tabStripHost.safeAreaRegions = []
        addSubview(tabStripHost)
        // (Wink hears where a tab dragged from either list was let go of.)
        TabDrag.watch(sidebarHost)
        TabDrag.watch(tabStripHost)

        sidebarResizer.onDrag = { [weak self] delta in
            guard let self else { return }
            self.settings.sidebarWidth = min(Theme.sidebarMaxWidth, max(Theme.sidebarMinWidth, self.settings.sidebarWidth + delta))
            self.needsLayout = true
        }
        agentResizer.onDrag = { [weak self] delta in
            guard let self else { return }
            self.settings.agentPanelWidth = min(Theme.agentPanelMaxWidth, max(Theme.agentPanelMinWidth, self.settings.agentPanelWidth - delta))
            self.needsLayout = true
        }
        addSubview(sidebarResizer)
        addSubview(agentResizer)
        addSubview(welcomeHost)  // topmost: a modal over the whole window

        loop = ObservationLoop(track: { [weak self] in
            guard let self else { return }
            _ = self.state.sidebarVisible
            _ = self.state.sidebarPeeking
            _ = self.state.agentPanelVisible
            _ = self.state.contentFullscreen
            _ = self.state.welcomeVisible
            _ = self.settings.tabPlacement
        }, onChange: { [weak self] in
            guard let self else { return }
            self.needsLayout = true
            self.controller.updateTrafficLights()
            self.welcomeHost.isHidden = !self.state.welcomeVisible
            if self.state.welcomeVisible { self.window?.makeFirstResponder(self.welcomeHost) }
        })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        layoutPanes()
    }

    /// A click on the bare window at the top (around the card, where nothing
    /// else is) drags it, as the titlebar would.
    override func mouseDown(with event: NSEvent) {
        if convert(event.locationInWindow, from: nil).y < titlebarStripHeight {
            WindowDragView.handle(event, in: window)
        } else {
            super.mouseDown(with: event)
        }
    }

    func animateLayout() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = true
            layoutPanes(animated: true)
        }
    }

    private func layoutPanes(animated: Bool = false) {
        let bounds = self.bounds
        background.frame = bounds
        let shield = NSRect(x: 0, y: 0, width: bounds.width, height: titlebarStripHeight)
        if titlebarShield.frame != shield {
            titlebarShield.frame = shield
            // AppKit works the drag region out again when a control in the
            // titlebar shows or hides, not when one moves.
            titlebarShield.isHidden = true
            titlebarShield.isHidden = false
        }
        welcomeHost.frame = bounds
        let inset = Theme.contentInset
        let sidebarWidth = CGFloat(settings.sidebarWidth)
        let agentWidth = CGFloat(settings.agentPanelWidth)

        func place(_ view: NSView, _ frame: NSRect) {
            if animated { view.animator().frame = frame } else { view.frame = frame }
        }

        let onTop = tabsOnTop && !state.contentFullscreen
        topBar.isHidden = !onTop
        tabStripDrag.isHidden = !onTop
        tabStripHost.isHidden = !onTop

        if state.contentFullscreen {
            place(content, bounds)
            outerGlow.frame = bounds
            content.setFullBleed(true)
            sidebarContainer.isHidden = true
            agentHost.isHidden = true
            sidebarResizer.isHidden = true
            agentResizer.isHidden = true
            return
        }
        content.setFullBleed(false)

        agentHost.isHidden = !state.agentPanelVisible
        place(agentHost, NSRect(x: bounds.width - agentWidth, y: 0, width: agentWidth, height: bounds.height))
        agentResizer.isHidden = !state.agentPanelVisible
        agentResizer.frame = NSRect(x: bounds.width - agentWidth - 4, y: 0, width: 8, height: bounds.height)

        if onTop {
            sidebarContainer.isHidden = true
            sidebarResizer.isHidden = true
            let right = state.agentPanelVisible ? bounds.width - agentWidth : bounds.width - inset
            let barTop = Theme.titlebarHeight
            let cardTop = barTop + Theme.tabStripHeight
            place(topBar, NSRect(x: 0, y: 0, width: state.agentPanelVisible ? right : bounds.width, height: barTop))
            let strip = NSRect(x: inset, y: barTop, width: max(0, right - inset), height: Theme.tabStripHeight)
            tabStripDrag.frame = strip
            place(tabStripHost, strip)
            let card = NSRect(x: inset, y: cardTop, width: max(120, right - inset), height: max(80, bounds.height - cardTop - inset))
            place(content, card)
            place(outerGlow, card.insetBy(dx: -outerGlow.spill, dy: -outerGlow.spill))
            return
        }

        let sidebarShown = state.sidebarVisible
        let peeking = !sidebarShown && state.sidebarPeeking
        let left = sidebarShown ? sidebarWidth : inset
        let right = state.agentPanelVisible ? bounds.width - agentWidth : bounds.width - inset
        let card = NSRect(x: left, y: inset, width: max(120, right - left), height: max(80, bounds.height - inset * 2))
        place(content, card)
        place(outerGlow, card.insetBy(dx: -outerGlow.spill, dy: -outerGlow.spill))

        sidebarContainer.isHidden = !(sidebarShown || peeking)
        let sidebarFrame = peeking
            ? NSRect(x: 4, y: 4, width: sidebarWidth, height: bounds.height - 8)
            : NSRect(x: 0, y: 0, width: sidebarWidth, height: bounds.height)
        place(sidebarContainer, sidebarFrame)
        sidebarPeekBackground.isHidden = !peeking
        sidebarPeekBackground.frame = sidebarContainer.bounds
        sidebarContainer.shadow = peeking ? {
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 18
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
            return shadow
        }() : nil
        header.frame = NSRect(x: 0, y: 0, width: sidebarFrame.width, height: Theme.titlebarHeight)
        sidebarHost.frame = NSRect(x: 0, y: Theme.titlebarHeight, width: sidebarFrame.width,
                                   height: sidebarFrame.height - Theme.titlebarHeight)

        sidebarResizer.isHidden = !sidebarShown
        sidebarResizer.frame = NSRect(x: sidebarWidth - 4, y: 0, width: 8, height: bounds.height)
    }

    /// How tall AppKit's titlebar is: the strip the window server would drag the window by.
    private var titlebarStripHeight: CGFloat {
        guard let window else { return Theme.titlebarHeight }
        return max(Theme.titlebarHeight, window.frame.height - window.contentLayoutRect.height)
    }

    /// Development (DebugDriver `state`): where the chrome sits, in points from the window's top-left.
    var debugChromeSummary: String {
        tabsOnTop ? "topBar=\(NSStringFromRect(topBar.frame)) \(topBar.debugSummary)"
                  : "header=\(NSStringFromRect(header.frame)) sidebar=\(NSStringFromRect(sidebarContainer.frame))"
    }

    func focusAgentComposer() {
        AgentPanelModel.shared.focusToken += 1
    }

    // MARK: - Hover-to-peek sidebar

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard !tabsOnTop, !state.sidebarVisible, !state.contentFullscreen else { return }
        let x = convert(event.locationInWindow, from: nil).x
        if !state.sidebarPeeking && x <= 6 {
            state.sidebarPeeking = true
        } else if state.sidebarPeeking && x > CGFloat(settings.sidebarWidth) + 24 {
            state.sidebarPeeking = false
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        content.updateAppearance()
    }
}

/// Top of the sidebar: traffic-light gutter, sidebar toggle and navigation.
/// AppKit (not SwiftUI) so window dragging behaves exactly like a titlebar.
@MainActor
final class SidebarHeaderView: NSView {
    unowned let controller: BrowserWindowController
    private var loop: ObservationLoop?
    private let back = SidebarHeaderView.historyButton("chevron.left", "Back (⌘[). Hold for earlier pages.")
    private let forward = SidebarHeaderView.historyButton("chevron.right", "Forward (⌘]). Hold for later pages.")
    private let reload = SidebarHeaderView.button("arrow.clockwise", "Reload (⌘R)")
    private let toggle = SidebarHeaderView.button("sidebar.left", "Toggle Sidebar (⌘S)")

    init(controller: BrowserWindowController) {
        self.controller = controller
        super.init(frame: .zero)
        let drag = WindowDragView()
        drag.autoresizingMask = [.width, .height]
        addSubview(drag)
        for button in [toggle, back, forward, reload] { addSubview(button) }
        toggle.target = self; toggle.action = #selector(toggleSidebar)
        back.target = self; back.action = #selector(goBack(_:))
        forward.target = self; forward.action = #selector(goForward(_:))
        back.menuProvider = { [weak controller] in controller?.historyMenu(forward: false) }
        forward.menuProvider = { [weak controller] in controller?.historyMenu(forward: true) }
        reload.target = self; reload.action = #selector(reloadOrStop)
        loop = ObservationLoop(track: { [weak self] in
            guard let tab = self?.controller.state.activeTab else { return }
            _ = tab.canGoBack; _ = tab.canGoForward; _ = tab.isLoading
        }, onChange: { [weak self] in self?.refresh() })
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }

    static func button(_ symbol: String, _ tooltip: String) -> NSButton {
        style(NSButton(), symbol, tooltip)
    }

    /// Back or Forward: see HistoryButton.
    static func historyButton(_ symbol: String, _ tooltip: String) -> HistoryButton {
        style(HistoryButton(), symbol, tooltip)
    }

    private static func style<Button: NSButton>(_ button: Button, _ symbol: String, _ tooltip: String) -> Button {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        // The name for VoiceOver is the action, not the whole tooltip.
        let name = tooltip.components(separatedBy: " (").first ?? tooltip
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: name)?.withSymbolConfiguration(config)
        button.imagePosition = .imageOnly
        button.title = ""
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = tooltip
        button.setButtonType(.momentaryChange)
        return button
    }

    override func layout() {
        super.layout()
        // On the row's centre line, with the traffic lights.
        let size: CGFloat = 26
        let y = ((Theme.titlebarHeight - size) / 2).rounded()
        toggle.frame = NSRect(x: 76, y: y, width: size, height: size)
        reload.frame = NSRect(x: bounds.width - 8 - size, y: y, width: size, height: size)
        forward.frame = NSRect(x: reload.frame.minX - size, y: y, width: size, height: size)
        back.frame = NSRect(x: forward.frame.minX - size, y: y, width: size, height: size)
    }

    private func refresh() {
        let tab = controller.state.activeTab
        back.isEnabled = tab?.canGoBack ?? false
        forward.isEnabled = tab?.canGoForward ?? false
        let symbol = tab?.isLoading == true ? "xmark" : "arrow.clockwise"
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        // (Named for VoiceOver each time, as the button was first made: an image without a name leaves it nameless.)
        reload.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tab?.isLoading == true ? "Stop" : "Reload")?
            .withSymbolConfiguration(config)
        reload.toolTip = tab?.isLoading == true ? "Stop (⌘.)" : "Reload (⌘R)"
    }

    @objc private func toggleSidebar() { controller.toggleSidebar() }
    @objc private func goBack(_ sender: Any?) { controller.goBack(as: (sender as? HistoryButton)?.click) }
    @objc private func goForward(_ sender: Any?) { controller.goForward(as: (sender as? HistoryButton)?.click) }
    @objc private func reloadOrStop() {
        if controller.state.activeTab?.isLoading == true { controller.stopLoading() } else { controller.reload() }
    }
}

/// Back or Forward. A click goes one page. Holding the button down, pulling
/// down from it, or a right click lists the pages further along, the way
/// every Mac browser's does.
final class HistoryButton: NSButton {
    /// The list to show; nil or empty when there is nowhere to go.
    var menuProvider: (() -> NSMenu?)?
    /// Takes the list in place of the screen: a test's headless Wink has
    /// nowhere to pop a menu up, and one popped up would wait for a click.
    @MainActor static var present: ((NSMenu, HistoryButton) -> Void)?
    /// The click that sends the action, while it is sent: nil when VoiceOver or the keyboard presses the
    /// button. (⌘-clicked or middle-clicked, the page opens in a new tab: `goBack(as:)`.)
    private(set) var click: NSEvent?

    private func send(for click: NSEvent) {
        self.click = click
        defer { self.click = nil }
        sendAction(action, to: target)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let window else { return }
        highlight(true)
        defer { highlight(false) }
        var deadline = Date().addingTimeInterval(0.35)
        var inside = true
        while true {
            guard let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged], until: deadline,
                                              inMode: .eventTracking, dequeue: true) else {
                // Still held on the button: the list. (Held but moved off it is a
                // click being called off, and with nothing to list this is an
                // ordinary button: either way, only the mouse coming up ends it.)
                if inside, showMenu() { return }
                deadline = .distantFuture
                continue
            }
            let point = convert(next.locationInWindow, from: nil)
            if next.type == .leftMouseUp {
                if bounds.contains(point) { send(for: next) }
                return
            }
            if point.y > bounds.maxY + 3, showMenu() { return }  // pulled down
            inside = bounds.contains(point)
            highlight(inside)
        }
    }

    /// The middle button: the click's page in a new tab (the action reads the click), as in Chrome.
    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == MouseButtons.middle, isEnabled, let window else { return super.otherMouseDown(with: event) }
        highlight(true)
        defer { highlight(false) }
        while let next = window.nextEvent(matching: [.otherMouseUp, .otherMouseDragged]) {
            guard next.buttonNumber == MouseButtons.middle else { continue }
            let inside = bounds.contains(convert(next.locationInWindow, from: nil))
            if next.type == .otherMouseUp {
                if inside { send(for: next) }
                return
            }
            highlight(inside)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        isEnabled ? menuProvider?() : nil
    }

    /// Shows the list under the button and returns once it has closed; false
    /// when there is nothing to list.
    private func showMenu() -> Bool {
        guard let menu = menuProvider?(), !menu.items.isEmpty else { return false }
        highlight(false)
        if let present = Self.present {
            present(menu, self)
        } else {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY + 6), in: self)
        }
        return true
    }
}

/// Behaves like a titlebar: drag moves the window, double-click zooms.
final class WindowDragView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        Self.handle(event, in: window)
    }

    /// What a titlebar does with a click: a double click zooms the window (or
    /// minimizes it, as System Settings says); anything else drags it.
    static func handle(_ event: NSEvent, in window: NSWindow?) {
        if event.clickCount == 2 {
            let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
            if action == "Minimize" { window?.performMiniaturize(nil) } else if action != "None" { window?.performZoom(nil) }
            return
        }
        window?.performDrag(with: event)
    }
}

/// Lies under the whole titlebar strip, below every other view.
///
/// The window server drags the window from any spot of that strip, before the
/// click ever reaches Wink, unless an AppKit control that can take the keyboard
/// covers it: the address bar, a SwiftUI button, or the top of a page with the
/// sidebar hidden could not be clicked there. This is such a control, so the
/// strip is Wink's: every click arrives. It never takes a click or the keyboard
/// itself; where nothing else is on top, BrowserRootView drags the window.
final class TitlebarShieldView: NSControl {
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func becomeFirstResponder() -> Bool { false }
    override var canBecomeKeyView: Bool { false }
    override func isAccessibilityElement() -> Bool { false }
}

/// Invisible vertical splitter used to resize the sidebar / agent panel.
final class ResizeHandleView: NSView {
    var onDrag: ((CGFloat) -> Void)?
    private var lastX: CGFloat = 0

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        lastX = event.locationInWindow.x
    }

    override func mouseDragged(with event: NSEvent) {
        let x = event.locationInWindow.x
        onDrag?(x - lastX)
        lastX = x
    }
}
