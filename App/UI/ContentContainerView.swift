import AppKit
import SwiftUI
import WinkEngine

/// The rounded "card" that hosts web content plus its overlays.
///
/// Live tabs keep their Chromium view as a hidden subview so switching is
/// instant; Chromium sees hidden views as backgrounded and throttles them.
@MainActor
final class ContentContainerView: NSView {
    unowned let controller: BrowserWindowController
    private let clip = FlippedView()
    private let emptyHost: NSHostingView<EmptyStateView>
    private let progressHost: PassthroughHostingView<ProgressBarView>
    private let statusHost: PassthroughHostingView<StatusBubbleView>
    /// Aurora inside the card while an agent works (the outer half lives in
    /// BrowserRootView, behind the card).
    let glow = AuroraGlowView(placement: .inner)
    weak var outerGlow: AuroraGlowView?
    /// The agent's cursor, highlights and page effects.
    let agentOverlay = AgentOverlayView(frame: .zero)
    /// Hide Distracting Items' outline over the page, and its bar.
    let hideOverlay = HideOverlayView(frame: .zero)
    private let hideBarHost: NSHostingView<HidePickerBarView>
    /// Development (DebugDriver `state`): where the bar is, while it shows.
    var hideBarFrame: NSRect? { hideBarHost.isHidden ? nil : hideBarHost.frame }
    private let findHost: NSHostingView<FindBarView>
    /// Listen to Page's player, over the page being read.
    private let listenHost: NSHostingView<ListenBarView>
    /// Development (DebugDriver `state`): where the player is, while it shows.
    var listenBarFrame: NSRect? { listenHost.isHidden ? nil : listenHost.frame }
    private let promptHost: PromptHostView
    private let agentPillHost: NSHostingView<AgentPillView>
    private let agentLogHost: NSHostingView<AgentLogView>
    /// Winky's prompt bar and answer card, floating over the page (⌘J).
    private var winkyBarHost: NSHostingView<WinkyBarView>!
    private var winkyBarHeight: CGFloat = 60
    private let failureHost: NSHostingView<PageFailureView>
    private let historyHost: NSHostingView<HistoryListView>
    private let bookmarksHost: NSHostingView<BookmarksListView>
    private let fullscreenHintHost: PassthroughHostingView<FullscreenHintView>
    /// Where the Mac's translation popover points (a selection's "Translate “…”").
    private let translationHost: PassthroughHostingView<TranslationAnchorView>
    private var loop: ObservationLoop?
    private var displayLoop: ObservationLoop?
    private var fullBleed = false

    private var state: BrowserWindowState { controller.state }

    init(controller: BrowserWindowController) {
        self.controller = controller
        let state = controller.state
        emptyHost = NSHostingView(rootView: EmptyStateView(controller: controller))
        progressHost = PassthroughHostingView(rootView: ProgressBarView(state: state))
        statusHost = PassthroughHostingView(rootView: StatusBubbleView(state: state))
        findHost = NSHostingView(rootView: FindBarView(state: state, controller: controller))
        listenHost = NSHostingView(rootView: ListenBarView())
        promptHost = PromptHostView(rootView: PromptStackView(state: state, controller: controller))
        promptHost.answer = { [weak controller] accept in controller?.answerPageDialogInFront(accept) ?? false }
        agentPillHost = NSHostingView(rootView: AgentPillView(state: state, controller: controller))
        agentLogHost = NSHostingView(rootView: AgentLogView(state: state, controller: controller))
        failureHost = NSHostingView(rootView: PageFailureView(state: state, controller: controller))
        historyHost = NSHostingView(rootView: HistoryListView(browser: controller.history))
        bookmarksHost = NSHostingView(rootView: BookmarksListView(browser: controller.bookmarks))
        fullscreenHintHost = PassthroughHostingView(rootView: FullscreenHintView(state: state))
        translationHost = PassthroughHostingView(rootView: TranslationAnchorView(state: state))
        hideBarHost = NSHostingView(rootView: HidePickerBarView(state: state, controller: controller))
        super.init(frame: .zero)

        wantsLayer = true
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.12
        layer?.shadowRadius = 6
        layer?.shadowOffset = CGSize(width: 0, height: -1)

        clip.wantsLayer = true
        clip.layer?.cornerRadius = Theme.contentRadius
        clip.layer?.cornerCurve = .continuous
        clip.layer?.masksToBounds = true
        clip.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        clip.layer?.borderWidth = 0.5
        addSubview(clip)

        for overlay in [emptyHost, failureHost, historyHost, bookmarksHost, glow, agentOverlay, hideOverlay, progressHost, statusHost, listenHost,
                        findHost, promptHost, hideBarHost, agentLogHost, agentPillHost] as [NSView] {
            overlay.isHidden = true
            clip.addSubview(overlay)
        }
        // Overlays float over the page; the titlebar's safe area must not
        // push them down (that is what misaligned the old glow).
        for host in [emptyHost, failureHost, historyHost, bookmarksHost, progressHost, statusHost, listenHost, findHost, promptHost, hideBarHost,
                     agentLogHost, agentPillHost] as [NSView] {
            (host as? any SafeAreaIgnoring)?.ignoreSafeArea()
        }
        agentOverlay.isHidden = false
        winkyBarHost = NSHostingView(rootView: WinkyBarView(state: state, controller: controller) { [weak self] height in
            guard let self, height > 0, abs(height - self.winkyBarHeight) > 0.5 else { return }
            self.winkyBarHeight = height
            self.needsLayout = true
        })
        winkyBarHost.safeAreaRegions = []
        winkyBarHost.isHidden = true
        clip.addSubview(winkyBarHost)
        translationHost.safeAreaRegions = []
        clip.addSubview(translationHost)  // draws nothing and never takes clicks
        fullscreenHintHost.safeAreaRegions = []
        clip.addSubview(fullscreenHintHost)  // above everything; it never takes clicks
        updateAppearance()

        loop = ObservationLoop(track: { [weak self] in
            guard let self else { return }
            _ = self.state.activeTabID
            _ = self.state.findBarVisible
            _ = self.state.historyShown
            _ = self.state.bookmarksShown
            _ = self.state.hidePicking
            _ = self.state.hiddenThisTime
            _ = self.state.prompts.count
            _ = self.state.agentLogExpanded
            _ = self.state.winkyBarVisible
            _ = WinkSettings.shared.agentPillMinimized
            _ = Listening.shared.phase
            _ = Listening.shared.readingTabID
            if self.state.agentLogExpanded { _ = AgentHub.shared.activity.count }
            _ = self.state.notice
            if let tab = self.state.activeTab {
                _ = tab.isLoading; _ = tab.statusText; _ = tab.agentAction; _ = tab.agentActive
                _ = tab.hasCrashed; _ = tab.loadFailure; _ = tab.certificateError
                _ = AgentHub.shared.controller(of: tab)?.isPaused
            }
        }, onChange: { [weak self] in self?.updateOverlays() })
        displayLoop = ObservationLoop(track: { _ = DisplayOptions.shared.increaseContrast },
                                      onChange: { [weak self] in self?.updateAppearance() })
        updateOverlays()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func setFullBleed(_ value: Bool) {
        guard value != fullBleed else { return }
        fullBleed = value
        clip.layer?.cornerRadius = value ? 0 : Theme.contentRadius
        updateAppearance()
        layer?.shadowOpacity = value ? 0 : 0.12
        glow.cornerRadius = value ? 0 : Theme.contentRadius
        updateOverlays()
    }

    func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            // (Firm with Increase Contrast, as the Mac's own edges are.)
            let firm = DisplayOptions.shared.increaseContrast
            clip.layer?.borderWidth = fullBleed ? 0 : (firm ? 1 : 0.5)
            clip.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(firm ? 1 : 0.6).cgColor
            clip.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        }
    }

    // MARK: - Web views

    /// Ensures the tab has a live Chromium view inside this card (and its
    /// Reader, over it: the page hides behind Reader while it is on).
    /// `wake`: NO for a tab that only comes along, behind (from another
    /// window), and stays asleep if it sleeps.
    func attach(_ tab: Tab, visible: Bool, wake: Bool = true) {
        let view = tab.ensureWebView(frame: clip.bounds, wake: wake)
        if view.superview !== clip {
            view.frame = clip.bounds
            view.autoresizingMask = [.width, .height]
            clip.addSubview(view, positioned: .below, relativeTo: emptyHost)
        }
        let reader = tab.reader?.view
        if let reader, reader.superview !== clip || !isAbove(reader, view) {
            reader.frame = clip.bounds
            reader.autoresizingMask = [.width, .height]
            clip.addSubview(reader, positioned: .above, relativeTo: view)
        }
        view.isHidden = !visible || reader != nil
        reader?.isHidden = !visible
    }

    private func isAbove(_ view: NSView, _ other: NSView) -> Bool {
        guard let at = clip.subviews.firstIndex(of: view), let otherAt = clip.subviews.firstIndex(of: other) else { return false }
        return at > otherAt
    }

    func show(_ tab: Tab?) {
        for case let view as WinkWebView in clip.subviews where view !== tab?.webView && view !== tab?.reader?.view {
            view.isHidden = true
        }
        if let tab { attach(tab, visible: true) }
        agentOverlay.hideAll()
        updateOverlays()
    }

    func focusFindField() {
        UIFocus.shared.find += 1
    }

    /// The History or Bookmarks view's search takes the keys (as it's shown, and with ⌘F while it is). AppKit's
    /// way, once the view is shown: a SwiftUI focus asked for while it's hidden would take the keys from the page.
    func focusLibrarySearch(again: Bool = true) {
        updateOverlays()  // (the view asked for shown, the other put away)
        guard let host = shownLibrary, let window else { return }
        if let field = Self.editableField(in: host) {
            window.makeFirstResponder(field)
        } else if again {
            DispatchQueue.main.async { [weak self] in self?.focusLibrarySearch(again: false) }  // (not made yet)
        }
    }

    /// The History or Bookmarks view, whichever is shown.
    private var shownLibrary: NSView? {
        state.bookmarksShown ? bookmarksHost : state.historyShown ? historyHost : nil
    }

    private static func editableField(in view: NSView) -> NSTextField? {
        for sub in view.subviews {
            if let field = sub as? NSTextField, field.isEditable { return field }
            if let found = editableField(in: sub) { return found }
        }
        return nil
    }

    /// The keys a shown History or Bookmarks view has go to the page under it, now.
    func giveLibraryKeysToPage() {
        guard libraryHasKeys else { return }
        if let page = state.activeTab?.contentView { page.focusContent() } else { window?.makeFirstResponder(nil) }
    }

    /// The keys are in the History or Bookmarks view (its search, its list).
    private var libraryHasKeys: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return [historyHost, bookmarksHost].contains { !$0.isHidden && responder.isDescendant(of: $0) }
    }

    /// Development (DebugDriver): where the keys go — "search", "list" or "name" (its field while a bookmark is
    /// renamed) in the History or Bookmarks view ("hidden-…" once it's put away, which mustn't be), "page", or another.
    var keysDescription: String {
        guard let responder = window?.firstResponder else { return "none" }
        guard let view = responder as? NSView else { return responder === window ? "window" : "\(type(of: responder))" }
        if let host = [historyHost, bookmarksHost].first(where: { view.isDescendant(of: $0) }) {
            let search = Self.editableField(in: host)
            let part = search.map { view === $0 || view.isDescendant(of: $0) } == true
                ? (host === bookmarksHost && controller.bookmarks.renaming != nil ? "name" : "search")
                : view is NSText || view is NSTextField ? "field" : "list"
            return (host.isHidden ? "hidden-" : "") + part
        }
        if let page = state.activeTab?.contentView, view === page || view.isDescendant(of: page) { return "page" }
        return "\(type(of: view))"
    }

    /// True while typing in the Winky bar (its field editor lives inside the host).
    var winkyBarHasFocus: Bool {
        guard let host = winkyBarHost, !host.isHidden, let responder = window?.firstResponder as? NSView else { return false }
        return responder.isDescendant(of: host)
    }

    // MARK: - Overlays

    private func updateOverlays() {
        let tab = state.activeTab
        emptyHost.isHidden = tab != nil
        progressHost.isHidden = tab?.isLoading != true
        statusHost.isHidden = (state.notice ?? tab?.statusText ?? "").isEmpty
        let agentHere = tab.map { AgentHub.shared.isControlled($0) } ?? false
        let paused = tab.flatMap { AgentHub.shared.controller(of: $0) }?.isPaused ?? false
        glow.setLit(agentHere, dimmed: paused)
        outerGlow?.setLit(agentHere && !fullBleed, dimmed: paused)
        // With the Winky bar open, Winky's own work shows in the bar instead of the pill.
        let winkyWorking = tab.flatMap { AgentHub.shared.controller(of: $0) }?.trusted ?? false
        let barShowsIt = state.winkyBarVisible && (winkyWorking || !agentHere)
        agentPillHost.isHidden = !agentHere || barShowsIt
        agentLogHost.isHidden = !agentHere || barShowsIt || !state.agentLogExpanded || WinkSettings.shared.agentPillMinimized
        winkyBarHost?.isHidden = !state.winkyBarVisible
        if !agentHere { agentOverlay.hideAll() }
        // The History view goes when another tab comes to the front (as a page of the tab it was over would), and
        // the keys it had go back to the page.
        if state.historyShown, controller.history.shownOver != state.activeTabID { controller.history.hide() }
        if state.bookmarksShown, controller.bookmarks.shownOver != state.activeTabID { controller.bookmarks.hide() }
        let libraryHadKeys = libraryHasKeys
        historyHost.isHidden = !state.historyShown
        bookmarksHost.isHidden = !state.bookmarksShown
        if libraryHadKeys, !state.historyShown, !state.bookmarksShown {
            if let page = tab?.contentView { page.focusContent() } else { window?.makeFirstResponder(nil) }
        }
        findHost.isHidden = !state.findBarVisible || tab == nil || state.historyShown || state.bookmarksShown
        listenHost.isHidden = tab.map { !Listening.shared.isReading($0) } ?? true || state.historyShown || state.bookmarksShown
        hideOverlay.isHidden = !state.hidePicking
        hideBarHost.isHidden = !state.hidePicking
        promptHost.isHidden = state.shownPrompts.isEmpty
        failureHost.isHidden = !(tab?.hasCrashed == true || tab?.loadFailure != nil)
        needsLayout = true
    }

    /// A page's question came up: the keys go to its card, if they were going
    /// to the page or to nothing at all. (Someone typing in the address bar
    /// goes on typing there.)
    func focusCardsIfPageHadKeys() {
        guard let window else { return }
        if let responder = window.firstResponder as? NSView {
            guard let page = state.activeTab?.contentView, responder === page || responder.isDescendant(of: page) else { return }
        } else if window.firstResponder !== window {
            return
        }
        window.makeFirstResponder(promptHost)
    }

    /// The question is gone: the keys go back to the page, from the cards or
    /// from nobody (a card's line gives them up as it is answered).
    func focusPageIfCardsHadKeys() {
        guard cardsOrNobodyHaveKeys else { return }
        // (A moment later: a line that is ending its editing takes the keys
        // once more on its way out. And not if the page has asked again.)
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, !self.controller.hasPageDialogInFront,
                  self.cardsOrNobodyHaveKeys else { return }
            if let page = self.state.activeTab?.contentView { page.focusContent() } else { window.makeFirstResponder(nil) }
        }
    }

    private var cardsOrNobodyHaveKeys: Bool {
        guard let window else { return false }
        guard let responder = window.firstResponder as? NSView else { return window.firstResponder === window }
        return responder === promptHost || responder.isDescendant(of: promptHost)
    }

    override func layout() {
        super.layout()
        clip.frame = bounds
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: Theme.contentRadius,
                                   cornerHeight: Theme.contentRadius, transform: nil)
        let b = clip.bounds
        emptyHost.frame = b
        failureHost.frame = b
        historyHost.frame = b
        bookmarksHost.frame = b
        glow.frame = b
        agentOverlay.frame = b
        hideOverlay.frame = b
        let hideBar = hideBarHost.fittingSize
        hideBarHost.frame = NSRect(x: ((b.width - hideBar.width) / 2).rounded(), y: 4, width: hideBar.width, height: hideBar.height)
        progressHost.frame = NSRect(x: 0, y: 0, width: b.width, height: 3)
        let statusWidth = min(560, b.width * 0.6)
        statusHost.frame = NSRect(x: 0, y: b.height - 30, width: statusWidth, height: 30)
        let findWidth: CGFloat = 340
        findHost.frame = NSRect(x: b.width - findWidth - 10, y: 10, width: findWidth, height: 44)
        let promptWidth = min(460, b.width - 24)
        let promptHeight = max(60, min(b.height - 24, promptHost.fittingSize.height))
        promptHost.frame = NSRect(x: (b.width - promptWidth) / 2, y: 14, width: promptWidth, height: promptHeight)
        if WinkSettings.shared.agentPillMinimized {
            agentPillHost.frame = NSRect(x: b.width - 56, y: b.height - 56, width: 44, height: 44)
        } else {
            let pillWidth = min(460, b.width - 32)
            agentPillHost.frame = NSRect(x: (b.width - pillWidth) / 2, y: b.height - 60, width: pillWidth, height: 46)
            let logHeight = min(b.height * 0.55, max(80, agentLogHost.fittingSize.height))
            agentLogHost.frame = NSRect(x: (b.width - pillWidth) / 2, y: agentPillHost.frame.minY - logHeight - 6,
                                        width: pillWidth, height: logHeight)
        }
        let barWidth = min(640, b.width - 48)
        winkyBarHost?.frame = NSRect(x: (b.width - barWidth) / 2, y: b.height - winkyBarHeight - 16,
                                     width: barWidth, height: winkyBarHeight)
        // Another agent's pill stacks above the open Winky bar instead of under it.
        if let bar = winkyBarHost, !bar.isHidden, !agentPillHost.isHidden, !WinkSettings.shared.agentPillMinimized {
            agentPillHost.frame.origin.y = bar.frame.minY - agentPillHost.frame.height - 8
            agentLogHost.frame.origin.y = agentPillHost.frame.minY - agentLogHost.frame.height - 6
        }
        // Listen to Page's player: at the foot of the page, over Winky's bar or an agent's pill when they're there.
        let listen = listenHost.fittingSize
        var listenBottom = b.height - 14
        if let bar = winkyBarHost, !bar.isHidden { listenBottom = min(listenBottom, bar.frame.minY - 8) }
        if !agentPillHost.isHidden { listenBottom = min(listenBottom, agentPillHost.frame.minY - 8) }
        listenHost.frame = NSRect(x: ((b.width - listen.width) / 2).rounded(), y: (listenBottom - listen.height).rounded(),
                                  width: listen.width, height: listen.height)
        fullscreenHintHost.frame = NSRect(x: 0, y: 0, width: b.width, height: 90)
        translationHost.frame = b  // (the page's own: a point in it is one in the page)
        for case let view as WinkWebView in clip.subviews { view.frame = b }
    }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Hosting views used as overlays opt out of the window's titlebar safe area.
@MainActor
protocol SafeAreaIgnoring {
    func ignoreSafeArea()
}

extension NSHostingView: SafeAreaIgnoring {
    func ignoreSafeArea() {
        safeAreaRegions = []
    }
}
