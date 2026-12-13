import AppKit
import UniformTypeIdentifiers
import WinkEngine

/// A browser window. `answersAsKey` is only ever set by the test driver while it hands the window a key
/// press: a hidden Wink is never the active app, so none of its windows is key, and Chromium offers a page
/// its ⌘ keys only in the key window.
final class BrowserWindow: NSWindow {
    var answersAsKey = false
    override var isKeyWindow: Bool { answersAsKey || super.isKeyWindow }
}

/// One browser window: owns its tabs, the view hierarchy and every
/// tab-strip level action.
@MainActor
final class BrowserWindowController: NSWindowController, NSWindowDelegate, TabHost {
    let state: BrowserWindowState
    /// The window's views. They hold this controller (the SwiftUI views are
    /// handed it) and it holds them, so a closed window lets go of them in
    /// windowWillClose; without that it never left memory. Should anything
    /// still ask a closed window for its views, it gets a fresh, unattached
    /// set rather than a crash.
    var root: BrowserRootView {
        if let views { return views }
        let fresh = BrowserRootView(controller: self)
        views = fresh
        return fresh
    }
    private var views: BrowserRootView?
    /// How many of these exist. A closed window must leave memory, views and
    /// all; the tests watch this number.
    nonisolated(unsafe) private(set) static var liveCount = 0
    private var closingWindow = false
    private var enteredFullscreenForContent = false
    /// macOS ignores toggleFullScreen while the window animates; a request made
    /// then is applied when the animation ends.
    private var windowFullscreenTransition = false
    private var pendingWindowFullscreen: Bool?
    private var escapeMonitor: Any?
    private var scrollMonitor: Any?
    private var scrollNote: DispatchWorkItem?
    /// Tells Handoff when the tab in front, or its page, changes.
    private var handoffLoop: ObservationLoop?
    /// Cards that belong to the page on their tab (a site asking to use something, "send the form again?"), by
    /// card: how each goes unanswered when its page does.
    private var pageCards: [UUID: () -> Void] = [:]
    /// The "send the form again?" cards up.
    private var formCards: Set<UUID> = []
    /// Sign-in prompts on screen, by who asks: every request waiting on the
    /// same server gets the one answer.
    private var signInWaits: [SignInKey: (prompt: PromptRequest, answers: [(tab: UUID, answer: (String?, String?) -> Void)])] = [:]
    private var signInAnswered: [SignInKey: Date] = [:]
    /// The question on screen about a link to another app, by tab (see ExternalLinks).
    private var otherAppPrompts: [UUID: PromptRequest] = [:]
    /// A page's own question waiting for its answer, by tab (see PageDialog).
    /// Only the one of the tab in front is among the cards on screen.
    private var pageDialogs: [UUID: (question: UUID, card: PromptRequest)] = [:]

    var activeTab: Tab? { state.activeTab }
    /// The address bar's editing, in whichever pill is on screen.
    private(set) lazy var addressEditor = AddressEditor(controller: self)
    /// The site's information, from the lock at the start of the address.
    private(set) lazy var siteInfo = SiteInfoPresenter(controller: self)

    init(state: BrowserWindowState, frame: NSRect? = nil) {
        self.state = state
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = NSSize(width: min(1440, screen.width * 0.86), height: min(940, screen.height * 0.9))
        let defaultFrame = NSRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2,
                                  width: size.width, height: size.height)
        let window = BrowserWindow(contentRect: frame ?? defaultFrame,
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        // An empty compact toolbar makes AppKit's titlebar as tall as Wink's
        // first row (Theme.titlebarHeight), so AppKit itself centres the traffic
        // lights on the row's line, beside the buttons and the address. It shows
        // nothing and takes no clicks: they go through to Wink's own views.
        let toolbar = NSToolbar(identifier: "wink.chrome")
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
        window.minSize = NSSize(width: 560, height: 400)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        // Wink brings its windows back itself (SessionStore). AppKit keeping them
        // too would only, after a crash, ask whether to reopen windows it can't.
        window.isRestorable = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.backgroundColor = .windowBackgroundColor
        if frame == nil { window.setFrame(defaultFrame, display: false) }
        if DebugDriver.isHeadless {
            window.alphaValue = 0
            window.ignoresMouseEvents = true
        }
        super.init(window: window)
        Self.liveCount += 1
        window.delegate = self
        window.contentView = root
        window.title = state.isPrivate ? "Private" : "Wink"
        updateTrafficLights()
        // Esc leaves page fullscreen (a video, a slideshow) wherever the focus
        // is, before the page sees it, as in Chrome, so no site can trap you there.
        // Where the page in front is scrolled to is read a moment after a scroll, a key or a click (on a link to
        // a part of the page, the scroll bar), so that a window closed now keeps it for reopening, and the session
        // for the next launch (Tab.noteScroll).
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown, .leftMouseUp]) { [weak self] event in
            if let self, event.window === self.window { self.pageMayHaveScrolled() }
            return event
        }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window, self.state.contentFullscreen, event.keyCode == 53,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return event }
            self.exitContentFullscreen()
            return nil
        }
        handoffLoop = ObservationLoop(track: { [weak self] in
            _ = self?.state.activeTab.map { ($0.url, $0.agentOwnerID) }
        }, onChange: { Handoff.shared.setNeedsRefresh() })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit { Self.liveCount -= 1 }

    // MARK: - Tabs

    /// A new tab for `url`, in front (`activate`) or behind; one behind loads at once unless `loadNow` is false: then
    /// it loads when first shown, as a window's restored tabs do, called `title` meanwhile. `comingBack`: a tab
    /// reopened or duplicated, whose page is no new visit.
    @discardableResult
    func newTab(url: String?, activate: Bool = true, after anchor: Tab? = nil, pinned: Bool = false,
                profile: WinkProfile? = nil, profileKind: TabProfileKind? = nil, schemeAssumed: Bool = false,
                history: KeptHistory? = nil, comingBack: Bool = false, title: String = "", loadNow: Bool = true) -> Tab {
        let kind = profileKind ?? (state.isPrivate ? .privateBrowsing : .standard)
        let tab = Tab(url: url ?? "", isPinned: pinned, profile: profile ?? state.defaultProfile, profileKind: kind)
        tab.schemeAssumed = schemeAssumed
        tab.savedHistory = history  // (Back and Forward, for a tab reopened or duplicated)
        tab.comingBack = comingBack
        tab.host = self
        tab.favicon = FaviconCache.shared.image(for: Site.host(of: tab.url))
        if !title.isEmpty { tab.title = title }
        insert(tab, after: anchor)
        if activate {
            select(tab)
        } else if loadNow, !(url ?? "").isEmpty {
            // Background tabs start loading right away (like ⌘-click in Safari).
            root.content.attach(tab, visible: false)
        }
        SessionStore.shared.scheduleSave()
        return tab
    }

    private func insert(_ tab: Tab, after anchor: Tab?) {
        if let anchor, let index = state.tabs.firstIndex(where: { $0.id == anchor.id }) {
            state.tabs.insert(tab, at: index + 1)
        } else {
            state.tabs.append(tab)
        }
    }

    func select(_ tab: Tab) {
        guard state.tabs.contains(where: { $0.id == tab.id }) else { return }
        let previous = state.activeTab
        if hidePicker.isOn, hidePicker.tab !== tab { hidePicker.stop() }
        previous?.lastActive = Date()
        if let previous, previous.id != tab.id { Task { await previous.noteScroll() } }  // (where it was left)
        state.activeTabID = tab.id
        showPageDialogInFront()
        tab.lastActive = Date()
        state.findBarVisible = false
        if let words = state.translation, words.tabID != tab.id { state.translation = nil }
        addressEditor.end(focusPage: false)
        root.content.show(tab)
        window?.title = tab.displayTitle
        if window?.isKeyWindow == true, !CommandBarController.shared.isVisible {
            tab.contentView?.focusContent()
        }
        SessionStore.shared.scheduleSave()
    }

    func selectTab(atSidebarIndex index: Int) {
        let ordered = state.orderedTabs
        guard !ordered.isEmpty else { return }
        select(index >= 8 ? ordered[ordered.count - 1] : ordered[min(index, ordered.count - 1)])
    }

    func selectAdjacentTab(offset: Int) {
        let ordered = state.orderedTabs
        guard let active = state.activeTab, let index = ordered.firstIndex(where: { $0.id == active.id }),
              ordered.count > 1 else { return }
        select(ordered[(index + offset + ordered.count) % ordered.count])
    }

    func closeTab(_ tab: Tab) {
        if tab.id == state.activeTabID { selectNeighbor(of: tab) }
        tab.close()
        // If an unload dialog keeps the page open, bring the tab back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak tab] in
            guard let self, let tab, !tab.isClosing, tab.closeRequested else { return }
            tab.closeRequested = false
            self.select(tab)
        }
    }

    func closeActiveTab() {
        if let tab = state.activeTab { closeTab(tab) } else { window?.performClose(nil) }
    }

    private func selectNeighbor(of tab: Tab) {
        // (A tab that closes after its page asked "leave?" was in front again, and is closing by now.)
        let ordered = state.orderedTabs(with: tab)
        guard let index = ordered.firstIndex(where: { $0.id == tab.id }) else { return }
        let candidates = ordered.filter { $0.id != tab.id }
        guard !candidates.isEmpty else {
            state.activeTabID = nil
            state.translation = nil
            showPageDialogInFront()
            root.content.show(nil)
            window?.title = "Wink"
            return
        }
        select(candidates[min(index, candidates.count - 1)])
    }

    /// Brings a closed tab back to its place among the tabs (see RecentlyClosed).
    func reopenTab(url: String, title: String, pinned: Bool, at index: Int, history: KeptHistory? = nil,
                   scroll: PageScroll? = nil) {
        let tab = newTab(url: url, activate: true, pinned: pinned, history: history, comingBack: true)
        if let scroll { tab.lastScroll = scroll; tab.scrollWhenLoaded(scroll) }
        // Its name until the page gives it again.
        if tab.title.isEmpty { tab.title = title }
        if let current = state.tabs.firstIndex(where: { $0.id == tab.id }) {
            state.tabs.remove(at: current)
            state.tabs.insert(tab, at: min(index, state.tabs.count))
        }
    }

    func togglePin(_ tab: Tab) {
        tab.isPinned.toggle()
        SessionStore.shared.scheduleSave()
    }

    func moveTab(_ tab: Tab, before target: Tab) {
        guard tab.id != target.id, let from = state.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        state.tabs.remove(at: from)
        let to = state.tabs.firstIndex(where: { $0.id == target.id }) ?? state.tabs.count
        state.tabs.insert(tab, at: to)
        if target.isPinned != tab.isPinned { tab.isPinned = target.isPinned }
        SessionStore.shared.scheduleSave()
    }

    func duplicate(_ tab: Tab) {
        // Back and Forward too, and where the page is scrolled to (asked of it as the copy loads).
        let copy = newTab(url: tab.url, activate: true, after: tab, history: tab.keptHistory, comingBack: true)
        Task { @MainActor in
            await tab.noteScroll()
            if let spot = tab.keptScroll { copy.scrollWhenLoaded(spot) }
        }
    }

    func closeOtherTabs(except keep: Tab) {
        for tab in state.tabs where tab.id != keep.id && !tab.isPinned { tab.close() }
    }

    /// The tabs after this one in its own list: below it in the sidebar, to its right along the top (never
    /// the pinned ones, nor an agent's, which have lists of their own).
    func tabs(after tab: Tab) -> [Tab] {
        let list = state.userTabs
        guard let index = list.firstIndex(where: { $0.id == tab.id }) else { return [] }
        return Array(list[(index + 1)...])
    }

    /// Closes the tabs after this one, as Safari's and Chrome's tab menus do. If the one in front is among
    /// them, this one comes to the front first, as in Chrome (rather than each in turn as they go).
    func closeTabs(after tab: Tab) {
        let closing = tabs(after: tab)
        if closing.contains(where: { $0.id == state.activeTabID }) { select(tab) }
        closing.forEach { $0.close() }
    }

    // MARK: - Navigation

    /// Opens what the user typed in the command bar.
    func open(_ input: String, inNewTab: Bool) {
        let resolved = URLInput.resolution(input, searchEngine: WinkSettings.shared.searchEngine)
        show(resolved.url, inNewTab: inNewTab, schemeAssumed: resolved.schemeAssumed)
    }

    /// Opens an address as it stands: in the tab on screen, or in a new one.
    /// `schemeAssumed`: its "https" is Wink's, not the user's (URLInput.Resolved).
    func show(_ target: String, inNewTab: Bool, schemeAssumed: Bool = false) {
        guard !target.isEmpty else { return }
        hideLibrary()  // (another page asked for: the History or Bookmarks view goes)
        if inNewTab || state.activeTab == nil {
            newTab(url: target, activate: true, schemeAssumed: schemeAssumed)
        } else if let tab = state.activeTab {
            tab.load(target, schemeAssumed: schemeAssumed)
            if tab.webView == nil { root.content.show(tab) }
            tab.webView?.focusContent()
        }
    }

    /// ⌘L: edit the address where it is; when no pill is on screen (sidebar
    /// hidden, page fullscreen), the command bar asks instead.
    func focusAddressBar() {
        let onScreen = WinkSettings.shared.tabPlacement == .top || state.sidebarVisible
        if onScreen && !state.contentFullscreen {
            addressEditor.begin()
        } else {
            CommandBarController.shared.show(for: self, mode: .navigate)
        }
    }

    func goBack() {
        hideLibrary()
        state.activeTab?.webView?.goBack()
    }

    func goForward() {
        hideLibrary()
        state.activeTab?.webView?.goForward()
    }

    /// Back (or Forward) as its button was clicked (`HistoryButton.click`; nil when VoiceOver or the keyboard
    /// pressed it): ⌘-clicked or middle-clicked, the page behind (or ahead) opens in a new tab instead, behind
    /// this one (⇧⌘: in front), as in Safari and Chrome, and this tab stays as it is. (Its address only: the
    /// engine can't give one tab's history to another.)
    func goBack(as click: NSEvent?) { step(-1, as: click) }
    func goForward(as click: NSEvent?) { step(1, as: click) }

    private func step(_ offset: Int, as click: NSEvent?) {
        let middle = click?.type == .otherMouseUp && click?.buttonNumber == MouseButtons.middle
        let command = click?.type == .leftMouseUp && click?.modifierFlags.contains(.command) == true
        guard middle || command else { return offset < 0 ? goBack() : goForward() }
        guard let tab = state.activeTab, let entries = tab.webView?.historyEntries,
              let current = entries.firstIndex(where: \.isCurrent), entries.indices.contains(current + offset) else { return }
        newTab(url: entries[current + offset].url, activate: command && click?.modifierFlags.contains(.shift) == true,
               after: tab, profile: tab.profile, profileKind: tab.profileKind)
    }

    /// Whether the page itself is under the pointer, with nothing of Wink's over it there: a click the
    /// engine answers, not Wink. (Reader's article counts as Wink's: it has no pages of its own to go back
    /// to, and Back takes the tab back from it, as ⌘[ does.)
    func pageIsUnder(_ event: NSEvent) -> Bool {
        guard let page = state.activeTab?.webView, !page.isHidden, let frame = window?.contentView?.superview,
              let hit = frame.hitTest(event.locationInWindow) else { return false }
        return hit === page || hit.isDescendant(of: page)
    }

    // MARK: - The pages further back and ahead (hold Back or Forward)

    /// What holding Back (or Forward) lists: the pages behind (or ahead of)
    /// the one on screen, nearest first. Each item's tag is its place in the
    /// tab's own list.
    func historyMenu(forward: Bool) -> NSMenu? {
        guard let tab = state.activeTab, let view = tab.webView else { return nil }
        let entries = view.historyEntries
        guard let current = entries.firstIndex(where: \.isCurrent) else { return nil }
        let indices = forward ? Array((current + 1)..<entries.count) : Array((0..<current).reversed())
        guard !indices.isEmpty else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for index in indices.prefix(14) {
            let entry = entries[index]
            var title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty { title = URLInput.display(entry.url) }
            if title.count > 64 { title = title.prefix(63) + "…" }
            let item = NSMenuItem(title: title, action: #selector(historyMenuPicked(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.toolTip = URLInput.withoutCredentials(entry.url)
            if let icon = FaviconCache.shared.image(for: Site.host(of: entry.url))?.copy() as? NSImage {
                icon.size = NSSize(width: 16, height: 16)
                item.image = icon
            }
            menu.addItem(item)
        }
        return menu
    }

    @objc func historyMenuPicked(_ sender: NSMenuItem) {
        if let tab = state.activeTab { go(toHistoryIndex: sender.tag, in: tab) }
    }

    /// Straight to one page of the tab's back/forward list, however far.
    func go(toHistoryIndex index: Int, in tab: Tab) {
        guard let view = tab.webView else { return }
        let entries = view.historyEntries
        guard entries.indices.contains(index), let current = entries.firstIndex(where: \.isCurrent),
              index != current else { return }
        // One step is what the buttons do anyway.
        if index == current - 1 { view.goBack(); return }
        if index == current + 1 { view.goForward(); return }
        // Further than that, Chromium takes the entry by name (the engine has
        // no "go to the nth page" of its own).
        // (Asked again from the start if the page had to be put out of the way
        // first: it was stuck in a script, and took no new page in.)
        view.willLeavePage { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.go(toHistoryIndex: index, in: tab)
        }
        Task {
            guard let history = try? await tab.cdp.send("Page.getNavigationHistory", timeout: 3),
                  let listed = history["entries"] as? [[String: Any]],
                  listed.count == entries.count + Int(view.hiddenHistoryEntryCount),
                  let id = listed[index]["id"] as? Int else { return }
            _ = try? await tab.cdp.send("Page.navigateToHistoryEntry", ["entryId": id], timeout: 3)
        }
    }
    func reload() { state.activeTab?.reload() }
    func reloadIgnoringCache() { state.activeTab?.webView?.reloadIgnoringCache() }
    func stopLoading() { state.activeTab?.webView?.stopLoading() }

    // MARK: Zoom

    enum ZoomStep { case zoomIn, zoomOut, actualSize }

    /// Whether the page in front (or Reader, when it is on) can take that step.
    func canZoom(_ step: ZoomStep) -> Bool {
        guard let tab = state.activeTab, tab.hasPage else { return false }
        if let reader = tab.reader { return ReaderZoom.after(reader.zoom, step) != nil }
        guard let view = tab.webView else { return false }
        switch step {
        case .zoomIn: return view.canZoomIn
        case .zoomOut: return view.canZoomOut
        case .actualSize: return PageZoom.canReset(tab)
        }
    }

    /// Zooms the page in front a step, or back to actual size: the page zoom
    /// of Settings (PageZoom). Chromium keeps
    /// zoom per site, so every tab of that site follows: all are read again.
    /// Reader has a zoom of its own (ReaderZoom), which every Reader page
    /// follows. With the address bar off screen, the new zoom shows a moment
    /// in the status bubble instead.
    func zoom(_ step: ZoomStep) {
        guard canZoom(step), let tab = state.activeTab else { return }
        if let reader = tab.reader {
            guard let percent = ReaderZoom.after(reader.zoom, step) else { return }
            WinkSettings.shared.readerZoom = percent
            for window in AppDelegate.shared?.windows ?? [self] {
                window.state.tabs.forEach { $0.reader?.setZoom(percent) }
            }
        } else if let view = tab.webView {
            switch step {
            case .zoomIn: view.zoomIn(); PageZoom.zoomedByHand(tab)
            case .zoomOut: view.zoomOut(); PageZoom.zoomedByHand(tab)
            case .actualSize: PageZoom.reset(tab)
            }
        }
        for window in AppDelegate.shared?.windows ?? [self] {
            window.state.tabs.forEach { $0.refreshZoom() }
        }
        if !addressBarOnScreen { noteZoom(tab.zoomPercent) }
    }

    // (The address bar's zoom chip, and its menu.)
    @objc func actualSizeFromChip(_ sender: Any?) { zoom(.actualSize) }
    @objc func zoomInFromChip(_ sender: Any?) { zoom(.zoomIn) }
    @objc func zoomOutFromChip(_ sender: Any?) { zoom(.zoomOut) }

    /// Whether this window's address bar is on screen.
    private var addressBarOnScreen: Bool {
        guard !state.contentFullscreen else { return false }
        return WinkSettings.shared.tabPlacement == .top || state.sidebarVisible || state.sidebarPeeking
    }

    private var noticeWork: DispatchWorkItem?

    /// "Zoom 125%" in the status bubble, for a moment.
    private func noteZoom(_ percent: Int) { flash("Zoom \(percent)%") }

    /// A word in the status bubble, for a moment.
    func flash(_ text: String) {
        noticeWork?.cancel()
        state.notice = text
        let work = DispatchWorkItem { [weak self] in self?.state.notice = nil }
        noticeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    // MARK: Bookmarks

    /// Whether the page in front can be kept as a bookmark (a web page), and whether it is one.
    var bookmarkable: Bool { state.activeTab.map { $0.hasPage && HistoryStore.isRecordable($0.url) } ?? false }
    var isBookmarked: Bool { bookmarkable && HistoryStore.shared.isBookmarked(state.activeTab?.url ?? "") }

    /// Bookmarks › Bookmark This Page (⌘D), or Remove Bookmark when the page
    /// is one already, as in Safari and Chrome: the status bubble says which,
    /// for a moment. (From a private window too: keeping a page is asked for.)
    func toggleBookmark() {
        guard bookmarkable, let tab = state.activeTab else { return }
        if HistoryStore.shared.isBookmarked(tab.url) {
            HistoryStore.shared.removeBookmark(url: tab.url)
            flash("Bookmark removed")
        } else {
            HistoryStore.shared.addBookmark(url: tab.url, title: tab.displayTitle)
            flash("Added to Bookmarks")
        }
    }

    /// How many of the bookmarks opened as tabs at once load right away; the rest load when first shown, as a
    /// window's restored tabs do, so that a folder of hundreds opens in a moment.
    static let tabsLoadedAtOnce = 10

    /// Bookmarks in tabs (a folder's Open in New Tabs, or several chosen in the Bookmarks view), in their order
    /// after the tab in front: the first of them in front when `showFirst`, all behind it otherwise.
    func openInTabs(_ kept: [BookmarkEntry], showFirst: Bool) {
        guard !kept.isEmpty else { return }
        if showFirst { hideLibrary() }
        var after = state.activeTab
        for (index, bookmark) in kept.enumerated() {
            after = newTab(url: bookmark.url, activate: showFirst && index == 0, after: after, title: bookmark.title,
                           loadNow: index < Self.tabsLoadedAtOnce)
        }
    }

    /// How many tabs a folder's Open in New Tabs opens without asking (Chrome asks above fifteen).
    static let tabsOpenedWithoutAsking = 20

    /// A folder's Open in New Tabs: as `openInTabs`, but asking first when that is many tabs, since a folder doesn't
    /// say how many it holds (an import's can hold hundreds). (A hidden test copy asks nothing.)
    func openFolderInTabs(_ kept: [BookmarkEntry], showFirst: Bool) {
        guard kept.count > Self.tabsOpenedWithoutAsking, !DebugDriver.isHeadless, let window else {
            openInTabs(kept, showFirst: showFirst)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Open \(kept.count) Tabs?"
        alert.informativeText = "The folder's bookmarks open in tabs after the one in front. The first "
            + "\(Self.tabsLoadedAtOnce) load at once, the rest when you go to them."
        alert.addButton(withTitle: "Open Tabs")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] answer in
            if answer == .alertFirstButtonReturn { self?.openInTabs(kept, showFirst: showFirst) }
        }
    }

    /// The window's tabs that can be kept as bookmarks (web pages), in their order, one for each page.
    var bookmarkableTabs: [Tab] {
        var seen = Set<String>()
        return state.tabs.filter { HistoryStore.isRecordable($0.url) && seen.insert($0.url).inserted }
    }

    /// The pages of these tabs that aren't bookmarks yet, in the same order. (A page is kept once, in one folder,
    /// so Bookmark All Tabs leaves a page kept already where it is, as ⌘D does: a folder of its never empties.)
    static func notBookmarked(_ tabs: [Tab]) -> [Tab] {
        let kept = Set(HistoryStore.shared.bookmarks(for: tabs.map(\.url)).map(\.url))
        return tabs.filter { !kept.contains($0.url) }
    }

    /// Bookmarks › Bookmark All Tabs…, as Chrome's (Safari's Add Bookmarks for These Tabs): a sheet asks the new
    /// folder's name. (A hidden test copy shows none: the driver's `bookmark-all-tabs` answers for it.)
    func askToBookmarkAllTabs() {
        let tabs = bookmarkableTabs
        guard tabs.count > 1, !DebugDriver.isHeadless, let window else { return }
        let fresh = Self.notBookmarked(tabs)
        guard !fresh.isEmpty else {
            flash("These pages are all bookmarks already")
            return
        }
        let alert = NSAlert()
        alert.messageText = "Bookmark All Tabs"
        let already = tabs.count - fresh.count
        alert.informativeText = "The pages open in this window go into a new folder of your bookmarks, in the order "
            + "of their tabs." + (already == 0 ? "" : already == 1 ? " One is a bookmark already, and stays where it is."
                                  : " \(already) are bookmarks already, and stay where they are.")
        let field = NSTextField(string: Self.newFolderName())
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        field.placeholderString = "Folder Name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Bookmark Tabs")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .alertFirstButtonReturn else { return }
            self?.bookmarkAllTabs(inFolder: field.stringValue)
        }
    }

    /// Keeps the window's pages that aren't bookmarks yet in the folder named (a new one, or one of that name there
    /// already; none named, the one the sheet offers), in the order of their tabs. Says so for a moment, and how
    /// many were kept already; returns the folder and how many went into it (nil when there was nothing to keep).
    @discardableResult
    func bookmarkAllTabs(inFolder name: String) -> (folder: String, added: Int)? {
        let tabs = bookmarkableTabs
        let fresh = Self.notBookmarked(tabs)
        guard !fresh.isEmpty else {
            if !tabs.isEmpty { flash("These pages are all bookmarks already") }
            return nil
        }
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = typed.isEmpty ? Self.newFolderName() : typed
        let now = Date()
        // (A thousandth of a second apart, the first the latest: a folder lists the latest added first.)
        HistoryStore.shared.setBookmarks(fresh.enumerated().map { index, tab in
            BookmarkEntry(url: tab.url, title: tab.displayTitle, folder: folder, added: now.addingTimeInterval(-Double(index) / 1000))
        })
        let already = tabs.count - fresh.count
        flash((fresh.count == 1 ? "1 tab" : "\(fresh.count) tabs") + " bookmarked in “\(folder)”"
              + (already == 0 ? "" : already == 1 ? "; 1 was already" : "; \(already) were already"))
        return (folder, fresh.count)
    }

    /// The name Bookmark All Tabs offers: "Tabs from" the day, with a number after it when a folder has it already.
    static func newFolderName(on day: Date = Date()) -> String {
        let base = "Tabs from " + day.formatted(date: .abbreviated, time: .omitted)
        let taken = Set(HistoryStore.shared.bookmarkFolders().map { $0.components(separatedBy: " › ")[0].lowercased() })
        var name = base
        var number = 2
        while taken.contains(name.lowercased()) {
            name = "\(base) (\(number))"
            number += 1
        }
        return name
    }

    /// A page that failed for want of a network, opened as the copy kept with the Reading List instead (its
    /// failure page offers it: the Mac can think it's online when it isn't, on a plane, or behind a hotel's sign-in).
    func openReadingListCopy(_ tab: Tab) {
        guard let failure = tab.loadFailure, let copy = ReadingList.shared.copy(of: failure.url) else { return }
        HistoryStore.shared.markReadingListEntry(failure.url, read: true)
        tab.load(copy.absoluteString)
        flash("The copy kept with your Reading List")
    }

    /// Whether the page in front is on the Reading List.
    var isOnReadingList: Bool { bookmarkable && ReadingList.shared.contains(state.activeTab?.url ?? "") }

    /// Bookmarks › Add to Reading List, or Remove from Reading List when the page is on it already (a page
    /// opened from the list, read, goes with this): the status bubble says which, for a moment. The page in
    /// front, or a tab's (its right-click menu).
    func toggleReadingList(_ tab: Tab? = nil) {
        guard let tab = tab ?? state.activeTab, tab.hasPage, HistoryStore.isRecordable(tab.url) else { return }
        if ReadingList.shared.contains(tab.url) {
            ReadingList.shared.remove(tab.url)
            flash("Removed from Reading List")
        } else {
            ReadingList.shared.add(tab)
            flash("Added to Reading List")
        }
    }

    func toggleSidebar() {
        guard WinkSettings.shared.tabPlacement == .left else { return }
        if state.sidebarVisible { addressEditor.end(focusPage: true) }  // its pill is going away
        state.sidebarVisible.toggle()
        state.sidebarPeeking = false
        WinkSettings.shared.sidebarVisible = state.sidebarVisible
        root.animateLayout()
        updateTrafficLights()
    }

    /// ⌘J: Winky's prompt bar, on top of the page.
    /// ⌘J: opens the bar, or brings focus back to it from the page; closes it
    /// only when you're already in it (or Winky is busy and it has no field).
    func toggleWinkyBar() {
        if state.winkyBarVisible && (root.content.winkyBarHasFocus || AgentPanelModel.shared.isRunning) {
            state.winkyBarVisible = false
            state.activeTab?.contentView?.focusContent()
        } else {
            showWinkyBar()
        }
    }

    func showWinkyBar(prefill: String? = nil) {
        state.winkyBarVisible = true
        if let prefill { AgentPanelModel.shared.draft = prefill }
        AgentPanelModel.shared.barFocusToken += 1
    }

    /// Asks Winky right on the page (command bar ⌘↩, context menu).
    func askWinky(_ text: String) {
        showWinkyBar()
        AgentPanelModel.shared.answerHidden = false
        AgentPanelModel.shared.send(text)
    }

    func toggleAgentPanel(focus: Bool = true) {
        state.agentPanelVisible.toggle()
        root.animateLayout()
        if state.agentPanelVisible && focus { root.focusAgentComposer() }
    }

    func showAgentPanel(prefill: String? = nil) {
        if !state.agentPanelVisible {
            state.agentPanelVisible = true
            root.animateLayout()
        }
        if let prefill { AgentPanelModel.shared.draft = prefill }
        root.focusAgentComposer()
    }

    /// Traffic lights live in the sidebar and hide with it (Arc-style); with tabs on top they stay.
    func updateTrafficLights() {
        let chrome = WinkSettings.shared.tabPlacement == .top || state.sidebarVisible || state.sidebarPeeking
        let visible = chrome && !state.contentFullscreen
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window?.standardWindowButton(type)?.isHidden = !visible
        }
    }

    // MARK: - Find

    func showFindBar() {
        if history.isShown || bookmarks.isShown {  // (Find, over the History or Bookmarks view, is a search of it)
            root.content.focusLibrarySearch()
            return
        }
        guard state.activeTab != nil else { return }
        // What another app last looked for (⌘E there) is what Find starts with here.
        if let shared = FindPasteboard.newText(), !state.isPrivate { state.findQuery = shared }
        state.findBarVisible = true
        root.content.focusFindField()
    }

    func find(_ text: String, forward: Bool = true, next: Bool = false) {
        guard let webView = state.activeTab?.contentView else { return }
        if text.isEmpty {
            webView.stopFindingAndClearSelection(true)
            state.activeTab?.findMatches = 0
        } else {
            webView.find(text, forward: forward, matchCase: false, findNext: next)
            // A search asked for (Return, ⌘G), not each letter typed, is what
            // other apps' ⌘G picks up. A private window's words stay in it.
            if next, !state.isPrivate { FindPasteboard.write(text) }
        }
    }

    func closeFindBar() {
        state.findBarVisible = false
        state.activeTab?.contentView?.stopFindingAndClearSelection(false)
        state.activeTab?.contentView?.focusContent()
    }

    /// ⌘G and ⇧⌘G: the next or the previous place the page says what Find is
    /// looking for. With nothing to look for yet, Find opens and asks.
    func findAgain(forward: Bool) {
        guard state.activeTab != nil else { return }
        if state.findQuery.isEmpty, let shared = FindPasteboard.newText(), !state.isPrivate { state.findQuery = shared }
        guard !state.findQuery.isEmpty else { showFindBar(); return }
        state.findBarVisible = true  // where the count shows
        find(state.findQuery, forward: forward, next: true)
    }

    /// ⌘E: what is selected in the page becomes what Find looks for, here and
    /// (as the Mac has it) in every other app; ⌘G then goes to the next one.
    func useSelectionForFind() {
        guard let tab = state.activeTab else { return }
        Task { @MainActor [weak self] in
            guard let self, let selection = (try? await tab.cdp.evaluateInPage("String(getSelection())")) as? String else { return }
            let text = selection.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count <= 2000, !text.contains("\n") else { return }
            self.state.findQuery = text
            // A private window's words stay in it.
            if !self.state.isPrivate { FindPasteboard.write(text) }
        }
    }

    /// The source of the page in front, in a tab next to it.
    func viewSource() {
        guard let tab = state.activeTab, tab.hasSource else { return }
        newTab(url: "view-source:" + tab.url, activate: true, after: tab)
    }

    // MARK: - The page as a PDF

    /// The name a PDF of a tab's page starts out with: its title, made fit for a file name.
    func pdfFileName(for tab: Tab) -> String { fileName(for: tab, extension: "pdf") }

    /// A file name for a tab's page: its title, made fit to be a file's name.
    func fileName(for tab: Tab, extension ext: String) -> String {
        let unfit = CharacterSet(charactersIn: "/:\\\u{0}").union(.newlines).union(.controlCharacters)
        var name = tab.displayTitle.components(separatedBy: unfit).joined(separator: " ")
            .split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        while name.hasPrefix(".") { name.removeFirst() }  // not a hidden file
        if name.isEmpty { name = "Page" }
        return String(name.prefix(120)) + "." + ext
    }

    /// What Save Page As writes: one web archive file (MHTML), the page with its pictures, styles and
    /// frames, which Wink (Open File), Chrome and Edge show again without the network.
    static let webArchiveType = UTType("org.ietf.mhtml") ?? UTType(filenameExtension: "mhtml") ?? .data

    /// A tab's page, as it is now, as one web archive (MHTML); nil if the engine couldn't give it.
    /// (With Reader on, the page itself: Reader is a way of reading it.)
    static func webArchive(of tab: Tab) async -> Data? {
        // (Without a name and password written into the page's address: the engine names it, and its parts, as it has it.)
        guard let result = try? await tab.cdp.send("Page.captureSnapshot", ["format": "mhtml"], timeout: 60),
              let text = result["data"] as? String else { return nil }
        return URLInput.withoutCredentials(text, writtenIn: tab.webView?.committedURL ?? "").data(using: .utf8)
    }

    /// Writes a tab's page, as it is now, to one web archive file; `completion` says whether that worked.
    func savePage(of tab: Tab, to file: URL, completion: @escaping (Bool) -> Void) {
        Task { @MainActor in
            guard let archive = await Self.webArchive(of: tab),
                  (try? archive.write(to: file, options: .atomic)) != nil else { return completion(false) }
            completion(true)
        }
    }

    /// File › Save Page As…: asks where, then writes the page in front there.
    func savePageWithPanel() {
        guard let tab = state.activeTab, tab.hasPage, let window, !DebugDriver.isHeadless else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [Self.webArchiveType]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = fileName(for: tab, extension: "mhtml")
        panel.directoryURL = DownloadManager.folder
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let file = panel.url else { return }
            self?.savePage(of: tab, to: file) { succeeded in
                guard !succeeded, let window = self?.window else { return }
                let alert = NSAlert()
                alert.messageText = "This page couldn't be saved"
                alert.informativeText = "Nothing was written to “\(file.lastPathComponent)”. Export as PDF can keep it too."
                alert.beginSheetModal(for: window)
            }
        }
    }

    /// Writes a tab's page to a PDF file; `completion` says whether that worked.
    func exportPDF(of tab: Tab, to file: URL, completion: @escaping (Bool) -> Void) {
        guard let view = tab.contentView else { completion(false); return }  // (with Reader on, Reader's page)
        view.exportPDF(toPath: file.path, completion: completion)
    }

    /// File › Export as PDF…: asks where, then writes the page in front there.
    func exportPDFWithPanel() {
        guard let tab = state.activeTab, tab.hasPage, let window, !DebugDriver.isHeadless else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = pdfFileName(for: tab)
        panel.directoryURL = DownloadManager.folder
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let file = panel.url else { return }
            self?.exportPDF(of: tab, to: file) { succeeded in
                guard !succeeded, let window = self?.window else { return }
                let alert = NSAlert()
                alert.messageText = "This page couldn't be saved as a PDF"
                alert.informativeText = "Nothing was written to “\(file.lastPathComponent)”. Printing (⌘P) can save a PDF too."
                alert.beginSheetModal(for: window)
            }
        }
    }

    // MARK: - Prompts (site permissions & agent consent)

    func enqueuePrompt(_ prompt: PromptRequest) {
        state.prompts.append(prompt)
        markWaiting(prompt.tabID)
        // A page's card never moves the user, as in Chrome and Safari. It waits for its tab to be in front (the tab
        // says it is waiting, and the card goes while another tab is looked at; see `shownPrompts`), and in a window
        // behind, for the user to go there: bringing that window forward would hand it the keys, and what was being
        // typed in another window would go to the page, or into a sign-in card's name. An agent's card comes to the
        // front at once: it has a time to be answered in.
        guard prompt.isAgent || prompt.tabID == nil else { return }
        if let tabID = prompt.tabID, let tab = state.tabs.first(where: { $0.id == tabID }), tab.id != state.activeTabID {
            select(tab)
        }
        window?.makeKeyAndOrderFront(nil)
    }

    /// Whether a card waits for an answer for the tab (its row says so: TabAsksMark). A page's own question
    /// has its own mark (`hasWaitingDialog`).
    private func markWaiting(_ tabID: UUID?) {
        guard let tabID, let tab = state.tabs.first(where: { $0.id == tabID }) else { return }
        let dialog = pageDialogs[tabID]?.card.id
        let waiting = state.prompts.contains { $0.tabID == tabID && !$0.isAgent && $0.id != dialog }
        if tab.hasWaitingCard != waiting { tab.hasWaitingCard = waiting }
    }

    /// `keysToPage`: the card was a page's question, which has the keys while
    /// it is up. It hands them back to the page as it goes, and so does any
    /// card with a line that was being typed in.
    func resolvePrompt(_ prompt: PromptRequest, keysToPage: Bool = false) {
        state.prompts.removeAll { $0.id == prompt.id }
        markWaiting(prompt.tabID)
        if keysToPage || !prompt.fields.isEmpty { views?.content.focusPageIfCardsHadKeys() }
    }

    /// A tab opened for a link that turned out to be a file has nothing to
    /// show: it goes, and the download carries on. (The last tab of a window
    /// stays, empty, and so does a tab an agent is working in.)
    func tabHasNothingToShow(_ tab: Tab) {
        guard state.tabs.contains(where: { $0.id == tab.id }) else { return }
        tab.url = ""
        tab.title = ""
        if tab.id == state.activeTabID { window?.title = tab.displayTitle }
        guard tab.agentOwnerID == nil, !tab.isPinned, state.tabs.count > 1 else { return }
        closeTab(tab)
    }

    // MARK: - Pages that didn't load

    /// "Visit anyway": this certificate is accepted on this site until Wink
    /// quits. Only offered when the engine says an exception is allowed.
    func visitDespiteCertificateError(_ tab: Tab) {
        guard let error = tab.certificateError, error.allowsException else { return }
        tab.profile.trustCertificate(error.fingerprint, forHost: error.host)
        tab.load(error.url)
    }

    /// Away from a page that didn't load: back to where you were, or the tab closes.
    func leaveFailedPage(_ tab: Tab) {
        guard tab.canGoBack else { closeTab(tab); return }
        tab.loadFailure = nil
        tab.certificateError = nil
        tab.webView?.goBack()
    }

    // MARK: - Sign-in (a server or proxy asks for a name and password)

    func tab(_ tab: Tab, authChallenge challenge: WinkAuthChallenge,
             completion: @escaping (String?, String?) -> Void) {
        // One answer serves every request that waits on the very same server. What is typed for a site
        // goes nowhere else: see SignInKey.
        let key = SignInKey(challenge, profile: tab.profile)
        if let wait = signInWaits[key] {
            signInWaits[key]?.answers.append((tab.id, completion))
            // (Its card goes where it can be answered: to this tab, in front, from a tab behind.)
            if tab.id == state.activeTabID, let from = wait.prompt.tabID, from != tab.id {
                state.prompts.removeAll { $0.id == wait.prompt.id }
                wait.prompt.tabID = tab.id
                state.prompts.append(wait.prompt)
                markWaiting(from)
                markWaiting(tab.id)
            }
            return
        }
        let name = PromptRequest.Field(label: "Name", kind: .name)
        let password = PromptRequest.Field(label: "Password", kind: .password)
        let finish: (Bool) -> Void = { [weak self] signIn in
            guard let self, let wait = self.signInWaits.removeValue(forKey: key) else { return }
            self.resolvePrompt(wait.prompt)
            if signIn { self.signInAnswered[key] = Date() }
            for asker in wait.answers { asker.answer(signIn ? name.text : nil, signIn ? password.text : nil) }
        }
        let prompt = PromptRequest(symbol: "key", title: SignInText.title(challenge),
                                   message: SignInText.message(challenge, retry: wasJustAnswered(key)),
                                   tabID: tab.id, fields: [name, password], buttons: [
                                       .init(title: "Cancel", role: .cancel) { finish(false) },
                                       .init(title: "Sign In", role: .primary) { finish(true) },
                                   ], onDismiss: { finish(false) })
        signInWaits[key] = (prompt, [(tab.id, completion)])
        enqueuePrompt(prompt)
        // An agent's tab may have nobody watching: its request doesn't wait forever.
        if tab.agentOwnerID != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
                if self?.signInWaits[key]?.prompt.id == prompt.id { finish(false) }
            }
        }
    }

    /// The server asks again moments after an answer: that answer was wrong.
    private func wasJustAnswered(_ key: SignInKey) -> Bool {
        guard let answered = signInAnswered[key] else { return false }
        return Date().timeIntervalSince(answered) < 30
    }

    // MARK: - TabHost

    func tab(_ tab: Tab, createPopupFor url: String, disposition: WinkOpenDisposition) -> WinkWebView? {
        guard let opener = tab.webView else { return nil }
        let popupView = WinkWebView(forPopupFromOpener: opener)
        let popup = Tab(url: url, profile: tab.profile, profileKind: tab.profileKind)
        popup.host = self
        popup.agentOwnerID = tab.agentOwnerID
        popup.agentOwnerName = tab.agentOwnerName
        popup.adoptPopupView(popupView)
        insert(popup, after: tab)
        root.content.attach(popup, visible: false)
        if disposition != .backgroundTab && shouldFocusNewTab(from: tab) { select(popup) }
        return popupView
    }

    /// Tabs spawned by an agent working in the background never steal focus.
    private func shouldFocusNewTab(from opener: Tab) -> Bool {
        opener.agentOwnerID == nil || opener.id == state.activeTabID
    }

    func tab(_ tab: Tab, open url: String, disposition: WinkOpenDisposition) {
        let created = newTab(url: url, activate: disposition != .backgroundTab && shouldFocusNewTab(from: tab), after: tab,
                             profile: tab.profile, profileKind: tab.profileKind)
        created.agentOwnerID = tab.agentOwnerID
        created.agentOwnerName = tab.agentOwnerName
    }

    /// "Open" on a window the page had tried to open by itself: it comes as a
    /// tab next to its page. (Not as the page's own window any more: the page
    /// was told there was none. A site that needs that is one to allow.)
    func openBlockedPopup(_ address: String, from tab: Tab) {
        guard PopupBlocking.canOpen(address), let index = tab.blockedPopups.firstIndex(of: address) else { return }
        tab.blockedPopups.remove(at: index)
        newTab(url: address, activate: true, after: tab, profile: tab.profile, profileKind: tab.profileKind)
    }

    // MARK: - Links to other apps

    /// Whether a link that belongs to another app gets anywhere from this tab.
    /// Only from the tab in front, and never from an agent's: nobody is looking
    /// at those. And only if an app on this Mac opens links of that kind.
    func tab(_ tab: Tab, canOpenInAnotherApp link: String) -> Bool {
        guard let url = URL(string: link), let kind = url.scheme?.lowercased() else { return false }
        return !ExternalLinks.never.contains(kind) && tab.agentOwnerID == nil && tab.id == state.activeTabID
            && ExternalLinks.appName(url) != nil
    }

    /// What becomes of it. A well-known kind that the user asked for (a click,
    /// an address) goes to the Mac at once. Anything else is the user's to
    /// decide: any other kind of link, and whatever a page does by itself.
    func tab(_ tab: Tab, openInAnotherApp link: String, origin: WinkAppLinkOrigin, askedBy asker: String) {
        guard self.tab(tab, canOpenInAnotherApp: link), let url = URL(string: link),
              let kind = url.scheme?.lowercased(), let app = ExternalLinks.appName(url) else { return }
        // A tab opened for this address alone has nothing left to show.
        let settle: () -> Void = { [weak self, weak tab] in
            guard let self, let tab, origin == .address, tab.url == asker else { return }
            let shown = tab.webView?.committedURL ?? ""
            if shown.isEmpty || shown == "about:blank" { self.tabHasNothingToShow(tab) }
        }
        if origin != .page, ExternalLinks.known.contains(kind) {
            ExternalLinks.open(url)
            settle()
            return
        }
        guard otherAppPrompts[tab.id] == nil else { return }
        // A page gets to ask by itself once. After that, only the user's own doing asks.
        if origin == .page {
            guard !tab.hasAskedForAnotherApp else { return }
            tab.hasAskedForAnotherApp = true
        }
        let host = Site.host(of: asker)
        let site = host.isEmpty ? "This page" : (host.hasPrefix("www.") ? String(host.dropFirst(4)) : host)
        let tabID = tab.id
        var prompt: PromptRequest?
        // Answered once. A second answer (a button pressed twice, the tab
        // closing after it) finds this question gone, whatever the tab has
        // been asked since.
        let finish: (Bool) -> Void = { [weak self] open in
            guard let self, let asked = prompt, self.otherAppPrompts[tabID]?.id == asked.id else { return }
            prompt = nil  // (the question held this answer, and the answer the question)
            self.otherAppPrompts[tabID] = nil
            self.resolvePrompt(asked)
            if open { ExternalLinks.open(url) }
            settle()
        }
        let asking = PromptRequest(symbol: "arrow.up.forward.app", title: "\(site) wants to open \(app)",
                                   message: ExternalLinks.shown(link), tabID: tabID, buttons: [
                                       .init(title: "Don't Open", role: .cancel) { finish(false) },
                                       .init(title: "Open", role: .primary) { finish(true) },
                                   ], onDismiss: { finish(false) })
        prompt = asking
        otherAppPrompts[tabID] = asking
        enqueuePrompt(asking)
    }

    // MARK: - A page's own questions

    /// alert(), confirm(), prompt(), and "leave?": a card of the page's own
    /// tab. What a page says by itself waits until its tab is in front, and
    /// brings nothing forward. "Leave?" follows something the user did
    /// (closing the tab, going elsewhere), so that one comes to them.
    func tab(_ tab: Tab, asks dialog: PageDialog) {
        dropPageDialog(of: tab)  // (the engine holds one per page: an earlier one is gone)
        let tabID = tab.id
        tab.pageDialogsShown += 1
        var field: PromptRequest.Field?
        if dialog.kind == .prompt {
            field = PromptRequest.Field(label: "Your answer", kind: .text)
            field?.text = dialog.defaultText
        }
        let question = UUID()
        // Answered once: a second answer finds this question gone, whatever the page has asked since.
        let finish: (Bool) -> Void = { [weak self, weak tab] accept in
            guard let self, let waiting = self.pageDialogs[tabID], waiting.question == question else { return }
            self.pageDialogs[tabID] = nil
            self.resolvePrompt(waiting.card, keysToPage: true)
            tab?.hasWaitingDialog = false
            tab?.answerPageDialog(accept, text: field?.text)
        }
        var buttons: [PromptRequest.Button]
        switch dialog.kind {
        case .alert:
            buttons = [.init(title: "OK", role: .primary) { finish(true) }]
        case .confirm, .prompt:
            buttons = [.init(title: "Cancel", role: .cancel) { finish(false) }, .init(title: "OK", role: .primary) { finish(true) }]
        case .leave:
            buttons = [.init(title: "Stay", role: .cancel) { finish(false) }, .init(title: "Leave", role: .primary) { finish(true) }]
        case .reload:
            buttons = [.init(title: "Cancel", role: .cancel) { finish(false) }, .init(title: "Reload", role: .primary) { finish(true) }]
        }
        // A page that keeps asking can be told to stop, from its second question on.
        if dialog.kind.isThePagesOwn, tab.pageDialogsShown > 1 {
            buttons.insert(.init(title: "Silence This Page", role: .normal) { [weak tab] in
                tab?.webView?.silencesJavaScriptDialogs = true
                finish(false)
            }, at: 0)
        }
        let asking = PromptRequest(symbol: "exclamationmark.bubble", title: dialog.title(page: tab.url), message: dialog.shown,
                                   tabID: tabID, fields: field.map { [$0] } ?? [], buttons: buttons,
                                   onDismiss: { finish(false) })
        pageDialogs[tabID] = (question, asking)
        tab.hasWaitingDialog = true
        if !dialog.kind.isThePagesOwn {
            // (A tab being closed is out of sight while its page unloads: it is back, with its question.)
            tab.closeRequested = false
            if tab.id != state.activeTabID { select(tab) }
        }
        showPageDialogInFront()
    }

    func tabPageDialogClosed(_ tab: Tab) {
        dropPageDialog(of: tab)
    }

    // MARK: - Reader

    // MARK: - Hide Distracting Items

    /// Choosing parts of the page in front to hide (View › Hide Distracting Items…).
    lazy var hidePicker = HidePicker(controller: self)

    /// History › Show All History, over this window's page.
    lazy var history: HistoryBrowser = {
        let browser = HistoryBrowser()
        browser.controller = self
        return browser
    }()

    /// Bookmarks › Show All Bookmarks, over this window's page.
    lazy var bookmarks: BookmarksBrowser = {
        let browser = BookmarksBrowser()
        browser.controller = self
        return browser
    }()

    /// The History and Bookmarks views go (another page asked for, Back, Forward).
    func hideLibrary() {
        history.hide()
        bookmarks.hide()
    }

    /// Whether parts of a tab's page can be picked to hide: a web page that is in and shown as itself,
    /// the user's own (not an agent's at work, nor Reader, nor a page in full screen).
    func canHideItems(in tab: Tab) -> Bool {
        HiddenItems.applies(to: tab) && HiddenItems.key(of: tab.url) != nil && tab.webView != nil && !tab.isAsleep
            && tab.loadFailure == nil && !tab.hasCrashed && tab.reader == nil && tab.agentOwnerID == nil
            && !state.contentFullscreen
    }

    /// View › Hide Distracting Items…, and again (Done Hiding Items) to stop.
    func toggleHidingItems() {
        if hidePicker.isOn {
            hidePicker.stop()
        } else if let tab = state.activeTab, canHideItems(in: tab) {
            state.findBarVisible = false
            addressEditor.end(focusPage: true)
            hidePicker.start(on: tab)
        }
    }

    func stopHidingItems() { hidePicker.stop() }

    /// View › Show Hidden Items, and the address bar's chip: the page in front shows all of itself again.
    func showHiddenItems() {
        guard let tab = state.activeTab else { return }
        hidePicker.stop()
        HiddenItems.shared.showAll(in: tab)
    }

    @objc func showHiddenItemsFromChip(_ sender: Any?) { showHiddenItems() }
    @objc func hideMoreItemsFromChip(_ sender: Any?) { if !hidePicker.isOn { toggleHidingItems() } }

    /// View › Show Reader (⌥⌘R) and the address bar's Reader button: Reader
    /// for the page in front, or the page again.
    /// View › Enter Picture in Picture: the front tab's video floats in a
    /// window of its own, over every other, as from a video's right-click
    /// menu: the one playing (the largest of them), else the largest, of those
    /// whose page lets them out. A video
    /// in a frame of another site is out of reach from here; its own
    /// right-click menu has it. Played with the user's own action, which a page
    /// needs to ask for picture in picture.
    func enterPictureInPicture() {
        guard let tab = state.activeTab, tab.hasPage else { return }
        Task { @MainActor [weak self] in
            let answer = try? await tab.cdp.send("Runtime.evaluate", [
                "expression": Self.pictureInPictureScript, "userGesture": true, "awaitPromise": true, "returnByValue": true,
            ])
            let said = ((answer?["result"] as? [String: Any])?["value"] as? String) ?? "error"
            switch said {
            case "entered": break
            case "none": self?.flash("No video here to show in Picture in Picture")
            case "refused": self?.flash("This video’s page keeps it out of Picture in Picture")
            default: self?.flash("This video can’t be shown in Picture in Picture")
            }
        }
    }

    /// Finds the page's video (its frames of the same site and open shadow
    /// roots too) and asks for it in picture in picture; says how it went.
    private static let pictureInPictureScript = """
        (async () => {
          const videos = [];
          const look = root => {
            for (const e of root.querySelectorAll('*')) {
              if (e.localName === 'video') videos.push(e);
              if (e.shadowRoot) look(e.shadowRoot);
              if (e.localName === 'iframe') { try { if (e.contentDocument) look(e.contentDocument); } catch (_) {} }
            }
          };
          look(document);
          const area = v => { const r = v.getBoundingClientRect(); return r.width * r.height; };
          const shown = videos.filter(v => area(v) > 0 && v.readyState > 0).sort((a, b) => area(b) - area(a));
          const allowed = shown.filter(v => !v.disablePictureInPicture);
          const pick = allowed.find(v => !v.paused) || allowed[0];
          if (!pick) return shown.length ? 'refused' : 'none';
          try { await pick.requestPictureInPicture(); return 'entered'; } catch (e) { return 'error ' + e.name; }
        })()
        """

    func toggleReader() {
        guard let tab = state.activeTab else { return }
        hidePicker.stop()
        if tab.reader != nil {
            tab.closeReader()
        } else if tab.readerAvailable {
            Task { if await !tab.openReader() { NSSound.beep() } }
        }
    }

    @objc func toggleReaderFromButton(_ sender: Any?) { toggleReader() }

    /// Translate Page (View › Translate to …, the bar's button): translates the page in front, or puts its own words
    /// back (PageTranslator). Not over Reader, which shows the page's words as they are when it opens.
    func toggleTranslation() {
        guard let tab = state.activeTab, tab.reader == nil else { return }
        if tab.translation.isOn {
            PageTranslator.showOriginal(tab)
        } else {
            PageTranslator.translate(tab)
        }
    }

    @objc func translateFromButton(_ sender: Any?) { toggleTranslation() }

    func tabReaderChanged(_ tab: Tab) {
        guard state.tabs.contains(where: { $0.id == tab.id }), !tab.isClosing, !tab.closeRequested,
              let page = tab.webView else { return }
        let inFront = tab.id == state.activeTabID
        if let reader = tab.reader {
            // The keys go to Reader if they were in the page, or nowhere
            // (out of the page first: a view hidden with the keys hands them to the next one along).
            let hadKeys = inFront && keysAreIn(page)
            if hadKeys { window?.makeFirstResponder(nil) }
            reader.wantsKeys = hadKeys || (inFront && keysAreNowhere)
            if inFront { root.content.show(tab) } else { root.content.attach(tab, visible: false) }
            if reader.wantsKeys, reader.view.hasBrowser { reader.wantsKeys = false; reader.view.focusContent() }
        } else if inFront {
            root.content.show(tab)
        } else {
            root.content.attach(tab, visible: false)
        }
        // What Find was looking for, it looks for in what is on show now.
        if inFront, state.findBarVisible, !state.findQuery.isEmpty { find(state.findQuery) }
    }

    func tabReaderIsReady(_ tab: Tab) {
        guard let reader = tab.reader, reader.wantsKeys else { return }
        reader.wantsKeys = false
        if tab.id == state.activeTabID, keysAreNowhere || keysAreIn(reader.view) { reader.view.focusContent() }
    }

    func tab(_ tab: Tab, readerOpens url: String, disposition: WinkOpenDisposition) {
        guard state.tabs.contains(where: { $0.id == tab.id }), !tab.isClosing, !tab.closeRequested else { return }
        if disposition == .currentTab {
            tab.closeReader()
            tab.load(url)
        } else {
            self.tab(tab, open: url, disposition: disposition)
        }
    }

    private func keysAreIn(_ view: NSView) -> Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder === view || responder.isDescendant(of: view)
    }

    private var keysAreNowhere: Bool {
        guard let window else { return false }
        return window.firstResponder == nil || window.firstResponder === window
    }

    private func dropPageDialog(of tab: Tab) {
        guard let waiting = pageDialogs.removeValue(forKey: tab.id) else { return }
        resolvePrompt(waiting.card, keysToPage: true)
        tab.hasWaitingDialog = false
    }

    /// Of the pages' questions, the cards on screen hold only the one of the
    /// tab in front, ahead of anything else that is being asked.
    private func showPageDialogInFront() {
        let front = state.activeTabID.flatMap { pageDialogs[$0]?.card }
        let waiting = Set(pageDialogs.values.map(\.card.id))
        if state.prompts.contains(where: { waiting.contains($0.id) && $0.id != front?.id }) {
            state.prompts.removeAll { waiting.contains($0.id) && $0.id != front?.id }
        }
        if let front, !state.prompts.contains(where: { $0.id == front.id }) {
            state.prompts.insert(front, at: 0)
            views?.content.focusCardsIfPageHadKeys()
        }
    }

    /// Whether the tab in front has a question of its page's on screen.
    var hasPageDialogInFront: Bool { state.activeTabID.flatMap { pageDialogs[$0] } != nil }

    /// Return or Escape while the cards have the keys: the page's question in
    /// front is answered (OK or Leave; Cancel or Stay, and for an alert, with
    /// nothing to cancel, OK). No other card is answered from the keyboard.
    func answerPageDialogInFront(_ accept: Bool) -> Bool {
        guard let card = state.activeTabID.flatMap({ pageDialogs[$0]?.card }),
              state.prompts.contains(where: { $0.id == card.id }) else { return false }
        let button = (accept ? nil : card.buttons.first { $0.role == .cancel }) ?? card.buttons.first { $0.role == .primary }
        guard let button else { return false }
        button.action()
        return true
    }

    func tabWillClose(_ tab: Tab) {
        guard let index = state.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        if tab.id == state.activeTabID { selectNeighbor(of: tab) }
        // A window closing with its tabs is remembered whole (windowShouldClose).
        if !closingWindow { RecentlyClosed.shared.closed(tab, at: index, in: self) }
        state.tabs.remove(at: index)
        pageDialogs[tab.id] = nil  // (its page is going: the question needs no answer, and gets none)
        // A sign-in card that other tabs wait on too goes to one of them (the one in front, if it is one), and
        // keeps their answer; the closing tab's own request goes with its page.
        for (key, wait) in signInWaits where wait.prompt.tabID == tab.id {
            let others = wait.answers.filter { asker in state.tabs.contains { $0.id == asker.tab } }
            guard let heir = others.first(where: { $0.tab == state.activeTabID }) ?? others.first else { continue }
            wait.answers.filter { asker in !others.contains { $0.tab == asker.tab } }.forEach { $0.answer(nil, nil) }
            signInWaits[key]?.answers = others
            state.prompts.removeAll { $0.id == wait.prompt.id }
            wait.prompt.tabID = heir.tab
            state.prompts.append(wait.prompt)
            markWaiting(heir.tab)
        }
        let orphaned = state.prompts.filter { $0.tabID == tab.id }
        state.prompts.removeAll { $0.tabID == tab.id }
        orphaned.forEach { $0.onDismiss?() }
        orphaned.forEach { pageCards[$0.id] = nil }
        AgentHub.shared.tabDidClose(tab)
        SessionStore.shared.scheduleSave()
        if closingWindow && state.tabs.isEmpty { finishClosingWindow() }
    }

    func tab(_ tab: Tab, didRequestFullscreen fullscreen: Bool) {
        guard tab.id == state.activeTabID, let window else { return }
        state.contentFullscreen = fullscreen
        updateTrafficLights()
        if fullscreen {
            // Only a window that wasn't already full screen goes back afterwards.
            if !window.styleMask.contains(.fullScreen) && !enteredFullscreenForContent {
                enteredFullscreenForContent = true
                setWindowFullscreen(true)
            }
        } else if enteredFullscreenForContent {
            enteredFullscreenForContent = false
            setWindowFullscreen(false)
        }
        root.needsLayout = true
    }

    /// Leaves page fullscreen now. The window follows at once; the engine's own
    /// notification arrives afterwards and finds nothing left to do.
    func exitContentFullscreen() {
        guard let tab = state.activeTab, state.contentFullscreen else { return }
        tab.webView?.exitContentFullscreen()
        self.tab(tab, didRequestFullscreen: false)
    }

    private func setWindowFullscreen(_ on: Bool) {
        // A hidden test instance never takes over a Space on the user's screen.
        guard let window, !DebugDriver.isHeadless else { return }
        if windowFullscreenTransition {
            pendingWindowFullscreen = on
        } else if window.styleMask.contains(.fullScreen) != on {
            window.toggleFullScreen(nil)
        }
    }

    private func settleWindowFullscreen() {
        windowFullscreenTransition = false
        if let wanted = pendingWindowFullscreen {
            pendingWindowFullscreen = nil
            setWindowFullscreen(wanted)
        }
    }

    func tab(_ tab: Tab, requestPermissions kinds: WinkPermissionKinds, origin: String,
             decision: @escaping (Bool) -> Void) {
        // (One answer per site and kind for the profile, in all its windows, until Wink quits: SitePermissions.)
        let profile = tab.profile
        if let remembered = SitePermissions.shared.answer(kinds, for: origin, in: profile) { decision(remembered); return }
        let site = URLInput.display(origin)
        let description = PermissionText.describe(kinds)
        var resolved = false
        var prompt: PromptRequest!
        let finish: (Bool) -> Void = { [weak self] allow in
            guard !resolved else { return }
            resolved = true
            self?.pageCards[prompt.id] = nil
            SitePermissions.shared.remember(kinds, allowed: allow, for: origin, in: profile)
            self?.resolvePrompt(prompt)
            decision(allow)
        }
        prompt = PromptRequest(symbol: PermissionText.symbol(kinds), title: "\(site) wants to \(description)",
                               message: "Allowed for this session only.", tabID: tab.id, buttons: [
                                   .init(title: "Don't Allow", role: .cancel) { finish(false) },
                                   .init(title: "Allow", role: .primary) { finish(true) },
                               ])
        // The page that asked can go before the answer comes (Chromium drops its request): then the card goes,
        // and the request gets no answer, as a refusal would be kept for the site by Chromium, and by Wink.
        pageCards[prompt.id] = { [weak self] in
            guard !resolved else { return }
            resolved = true
            self?.resolvePrompt(prompt)
        }
        enqueuePrompt(prompt)
    }

    func tabStartedAnotherPage(_ tab: Tab) {
        if hidePicker.tab === tab { hidePicker.stop() }  // (another page: what was being picked is gone)
        for card in state.prompts where card.tabID == tab.id {
            pageCards.removeValue(forKey: card.id)?()
        }
    }

    // MARK: - Pages that came from a form

    /// Reload on a page that came from a form, as Safari and Chrome ask: loading it again sends the form again,
    /// which can do again what it did. Asked once per tab at a time, and the card goes with the page (another page
    /// comes, the tab closes). An agent's reload asks the same, and the agent is told the tab waits on the user.
    func tabWantsToSendFormAgain(_ tab: Tab) {
        let tabID = tab.id
        guard !state.prompts.contains(where: { $0.tabID == tabID && formCards.contains($0.id) }) else { return }
        var prompt: PromptRequest?
        // Answered once: a second answer (a button pressed twice, the page going after it) finds the card gone.
        let finish: (Bool) -> Void = { [weak self, weak tab] send in
            guard let self, let asked = prompt, self.formCards.remove(asked.id) != nil else { return }
            prompt = nil  // (the card held this answer, and the answer the card)
            self.pageCards[asked.id] = nil
            self.resolvePrompt(asked)
            if send { tab?.sendFormAgain() }
        }
        let host = Site.host(of: tab.url)
        let site = host.isEmpty ? "the site" : (host.hasPrefix("www.") ? String(host.dropFirst(4)) : host)
        let asking = PromptRequest(symbol: "paperplane", title: "Send the form again?",
                               message: "This page came from a form you sent to \(site). Loading it again sends the "
                                   + "form again, which can repeat what it did, such as an order or a post.",
                               tabID: tabID, buttons: [
                                   .init(title: "Cancel", role: .cancel) { finish(false) },
                                   .init(title: "Send Again", role: .primary) { finish(true) },
                               ], onDismiss: { finish(false) })
        prompt = asking
        formCards.insert(asking.id)
        pageCards[asking.id] = { finish(false) }
        enqueuePrompt(asking)
    }

    /// The page in front that says Back couldn't show it without sending its form again: the user says to.
    func sendFormAgain(_ tab: Tab) {
        tab.sendFormAgain()
    }

    func tab(_ tab: Tab, contextAction action: WinkContextAction, info: WinkContextMenuInfo) {
        switch action {
        case .openLinkInNewTab:
            newTab(url: info.linkURL, activate: true, after: tab, profile: tab.profile, profileKind: tab.profileKind)
        case .openLinkInBackground:
            newTab(url: info.linkURL, activate: false, after: tab, profile: tab.profile, profileKind: tab.profileKind)
        case .openImageInNewTab:
            newTab(url: info.sourceURL, activate: true, after: tab, profile: tab.profile, profileKind: tab.profileKind)
        case .openLinkInNewWindow:
            // From a private window the new one is private too (with a profile of its own).
            AppDelegate.shared?.makeWindow(isPrivate: state.isPrivate).newTab(url: info.linkURL, activate: true)
        case .openLinkInPrivateWindow:
            AppDelegate.shared?.makeWindow(isPrivate: true).newTab(url: info.linkURL, activate: true)
        case .searchSelection:
            newTab(url: WinkSettings.shared.searchEngine.searchURL(for: info.selectionText), activate: true, after: tab)
        case .askAgent:
            let selection = info.selectionText.trimmingCharacters(in: .whitespacesAndNewlines)
            showWinkyBar(prefill: selection.isEmpty
                ? "Summarize this page."
                : "Explain this from the page:\n\n\"\(selection.prefix(2000))\"")
        case .viewSource:
            newTab(url: "view-source:" + info.pageURL, activate: true, after: tab)
        case .lookUp:
            if let view = tab.contentView { PageWords.lookUp(view, info) }
        case .translate:
            state.translation = PageTranslation(text: info.selectionText, tabID: tab.id, point: info.location)
        case .shareLink, .shareImage, .sharePage:
            share(action, info: info, from: tab)
        case .addLinkToReadingList:
            // (Its words are the link's: a right click on a link selects them.)
            ReadingList.shared.add(link: info.linkURL, title: info.selectionText)
            flash("Added to Reading List")
        case .copyLinkWithHighlight:
            HighlightLinks.copy(from: tab, pageURL: info.pageURL) { [weak self] in self?.flash($0) }
        case .copyImageText:
            ImageText.copy(from: info.image) { [weak self] in self?.flash($0) }
        default:
            break
        }
    }

    /// A right-click menu's "Share Link…", "Share Image…" or "Share Page…":
    /// the Mac's Share picker, pointing at where the click was.
    private func share(_ action: WinkContextAction, info: WinkContextMenuInfo, from tab: Tab) {
        // (A picture comes a moment later: its tab may be out of sight by then.)
        guard let view = tab.contentView, view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return }
        let items: [Any]
        var subject: String?
        switch action {
        case .shareLink:
            items = [Sharing.webAddress(info.linkURL)].compactMap { $0 }
        case .shareImage:
            items = info.image.map { [$0] } ?? [Sharing.webAddress(info.sourceURL)].compactMap { $0 }
        default:
            items = [Sharing.webAddress(info.pageURL)].compactMap { $0 }
            subject = tab.displayTitle
        }
        guard !items.isEmpty else { return }
        Sharing.present(items, subject, view, NSRect(x: info.location.x - 1, y: info.location.y - 1, width: 2, height: 2))
    }

    /// File › Share…: the Mac's Share picker for the page in front, pointing
    /// at the address bar, or with no bar on show, at the top of the page.
    func shareActivePage() {
        guard let tab = state.activeTab, let url = Sharing.webAddress(tab.url) else { return }
        if let bar = addressEditor.shownBar {
            Sharing.present([url], tab.displayTitle, bar, bar.bounds)
        } else {
            let content = root.content
            let top = content.isFlipped ? 0 : content.bounds.maxY - 2
            Sharing.present([url], tab.displayTitle, content, NSRect(x: content.bounds.midX - 1, y: top, width: 2, height: 2))
        }
    }

    /// A scroll, a key or a click in this window: where the page in front is is read once things are still for a second.
    private func pageMayHaveScrolled() {
        scrollNote?.cancel()
        let note = DispatchWorkItem { [weak self] in
            guard let tab = self?.state.activeTab else { return }
            Task { await tab.noteScroll() }
        }
        scrollNote = note
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: note)
    }

    func tabDidNavigate(_ tab: Tab) {
        if tab.id == state.activeTabID { window?.title = tab.displayTitle }
        SessionStore.shared.scheduleSave()
    }

    // MARK: - Tabs moving between windows

    /// Whether a tab can leave this window for another, its page as it is: not
    /// while the page asks something (the question is this window's to show),
    /// plays full screen here, or is being closed (out of sight while its page
    /// unloads, and brought back here if it stays).
    func canMove(_ tab: Tab) -> Bool {
        state.tabs.contains { $0.id == tab.id } && !tab.isClosing && !tab.closeRequested && pageDialogs[tab.id] == nil
            && !state.prompts.contains { $0.tabID == tab.id }
            && !(state.contentFullscreen && tab.id == state.activeTabID)
    }

    /// A window's only tab has a window of its own already.
    func canMoveToNewWindow(_ tab: Tab) -> Bool {
        state.tabs.count > 1 && canMove(tab)
    }

    /// Whether another window of this one's kind (ordinary or private) is open.
    var hasWindowsToMerge: Bool {
        AppDelegate.shared?.windows.contains { $0 !== self && $0.state.isPrivate == state.isPrivate } ?? false
    }

    /// Window › Move Tab to New Window, and the tab's own menu: the tab in a
    /// window of its own, its page as it is (nothing reloads, its history
    /// stays). A private tab's window is private too, with this window's
    /// private profile, so the new window's tabs share the tab's session.
    func moveToNewWindow(_ tab: Tab, frame: NSRect? = nil) {
        guard canMoveToNewWindow(tab), let app = AppDelegate.shared else { return }
        let target = app.makeWindow(isPrivate: state.isPrivate, frame: frame ?? frameForNewWindow(),
                                    privateProfile: state.privateProfile)
        release(tab)
        target.adopt(tab, activate: true)
    }

    /// Where a window made for one of this window's tabs goes, as in Safari:
    /// as big as this one, a step down and to the right; where that would run
    /// off the screen, at the screen's top left instead, as AppKit cascades.
    /// (A window full screen has no place to step from: the new one goes where
    /// new windows go.)
    private func frameForNewWindow() -> NSRect? {
        guard let window, !window.styleMask.contains(.fullScreen),
              let screen = (window.screen ?? NSScreen.main)?.visibleFrame else { return nil }
        let step: CGFloat = 24
        var frame = window.frame.offsetBy(dx: step, dy: -step)
        if !screen.contains(frame) {
            frame.size = NSSize(width: min(frame.width, screen.width), height: min(frame.height, screen.height))
            frame.origin = NSPoint(x: screen.minX, y: screen.maxY - frame.height)
        }
        return frame
    }

    /// Window › Merge All Windows: the tabs of the other windows of this one's
    /// kind come here, after this window's, in their order, and their windows
    /// close (not as closed windows: nothing was closed). A tab whose page is
    /// asking something stays, with its window.
    func mergeAllWindows() {
        guard let app = AppDelegate.shared else { return }
        for other in app.windows where other !== self && other.state.isPrivate == state.isPrivate {
            // (The window going doesn't put another of its tabs in front on the way:
            // that would wake a sleeping one.)
            for tab in other.state.tabs where other.canMove(tab) {
                other.release(tab, putNextInFront: false)
                adopt(tab, activate: false)
            }
            if other.state.tabs.isEmpty {
                other.window?.close()
            } else if other.state.activeTab == nil, let staying = other.state.tabs.first {
                other.select(staying)
            }
        }
    }

    // MARK: Links, words and files dropped on the tab list (LinkDrop)

    /// This window's New Tab row among the tab rows (TabRowFrames, for the test
    /// driver: every window has one, so it can't be one id for all).
    let newTabRowID = UUID()

    /// Whether this window's tab list takes what is dropped on it.
    var canTakeDrops: Bool { !closingWindow }

    /// Whether `tab` can take what is dropped on it: one of this window's, with
    /// nothing waiting on it, and not an agent's.
    func canTakeDrop(on tab: Tab) -> Bool {
        canTakeDrops && canMove(tab) && tab.agentOwnerID == nil
    }

    /// What was dropped on this window's tab list. One thing dropped on `tab`
    /// goes there, in that tab, now in front. More than one, or dropped off the
    /// tabs, they open in new tabs after it (or at the end), the first in front.
    func openDropped(_ items: [LinkDrop.Item], on tab: Tab?) {
        guard !items.isEmpty, canTakeDrops else { return }
        if let tab, items.count == 1, canTakeDrop(on: tab) {
            tab.load(items[0].address, schemeAssumed: items[0].schemeAssumed)  // (a sleeping tab wakes there)
            select(tab)
            return
        }
        var anchor = tab.flatMap { tab in state.tabs.first { $0.id == tab.id } }
        for (index, item) in items.enumerated() {
            anchor = newTab(url: item.address, activate: index == 0, after: anchor, schemeAssumed: item.schemeAssumed)
        }
    }

    // MARK: Tabs dragged out of their window (TabDrag)

    /// Whether this window can take in another window's tab: a window of the
    /// same kind (ordinary or private), not closing, and a tab free to go.
    func canTakeIn(_ tab: Tab, from other: BrowserWindowController) -> Bool {
        other !== self && other.state.isPrivate == state.isPrivate && !closingWindow && other.canMove(tab)
    }

    /// A tab dropped here from another window: in, before `target` (after
    /// this window's tabs without one), and in front, in this window come to
    /// the front, its page as it is. A window left with no tab goes, as after
    /// Merge All Windows (nothing was closed), once the drag is over: it was
    /// where the drag began.
    func takeIn(_ tab: Tab, from other: BrowserWindowController, before target: Tab?) {
        guard canTakeIn(tab, from: other) else { return }
        other.release(tab)
        adopt(tab, activate: true)
        if let target { moveTab(tab, before: target) }
        window?.makeKeyAndOrderFront(nil)
        AppDelegate.shared?.lastActiveWindow = self
        if other.state.tabs.isEmpty {
            DispatchQueue.main.async { [weak other] in
                if let other, other.state.tabs.isEmpty { other.window?.close() }
            }
        }
    }

    /// A tab dragged from this window and let go of at `point` (on the screen)
    /// where no list of Wink's took it in. Over one of Wink's windows (`over`,
    /// the one in front there) it joins that window, after its tabs; over its
    /// own window, or one of the other kind, it stays. Anywhere else it gets a
    /// window of its own there, as big as this one, held where it was held
    /// (`grab`, from the window's top left); a window's only tab takes its
    /// window there instead.
    func tabLetGo(_ tab: Tab, at point: NSPoint, over: BrowserWindowController?, grab: NSPoint? = nil) {
        guard canMove(tab) else { return }
        if let over {
            if over.canTakeIn(tab, from: self) { over.takeIn(tab, from: self, before: nil) }
            return
        }
        guard let window else { return }
        let fullScreen = window.styleMask.contains(.fullScreen)
        if state.tabs.count > 1 {
            // (From a window full screen, the new one goes where new windows go.)
            moveToNewWindow(tab, frame: fullScreen ? nil : frameForWindow(letGoAt: point, grab: grab, size: window.frame.size))
        } else if !fullScreen {
            window.setFrame(frameForWindow(letGoAt: point, grab: grab, size: window.frame.size), display: true)
        }
    }

    /// A window for a tab let go of at `point`: its top left up and to the
    /// left of the pointer by where the tab was held in its window (failing
    /// that, about where a tab's row is), so that the tab is under the pointer
    /// still; and all of it on the screen there.
    private func frameForWindow(letGoAt point: NSPoint, grab: NSPoint?, size: NSSize) -> NSRect {
        let grab = grab ?? (WinkSettings.shared.tabPlacement == .top ? NSPoint(x: 140, y: 56) : NSPoint(x: 70, y: 96))
        var frame = NSRect(x: point.x - grab.x, y: point.y + grab.y - size.height, width: size.width, height: size.height)
        let screen = NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? window?.screen ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            frame.size = NSSize(width: min(frame.width, visible.width), height: min(frame.height, visible.height))
            frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        }
        return frame
    }

    /// Lets a tab go to another window: out of this one's list, nothing closed.
    /// (Its view goes when the other window takes it in.)
    private func release(_ tab: Tab, putNextInFront: Bool = true) {
        guard let index = state.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        if putNextInFront && tab.id == state.activeTabID { selectNeighbor(of: tab) }
        state.tabs.remove(at: index)
        if state.translation?.tabID == tab.id { state.translation = nil }
        SessionStore.shared.scheduleSave()
    }

    /// Takes in a tab from another window, after this one's tabs.
    private func adopt(_ tab: Tab, activate: Bool) {
        tab.host = self
        state.tabs.append(tab)
        if activate {
            select(tab)
        } else if tab.webView != nil {
            root.content.attach(tab, visible: false, wake: false)  // (its view comes along, behind, asleep or not)
        }
        SessionStore.shared.scheduleSave()
    }

    // MARK: - Window lifecycle

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if !closingWindow, let saved = snapshot() { RecentlyClosed.shared.closed(saved) }
        if state.tabs.allSatisfy({ $0.webView == nil }) { return true }
        closingWindow = true
        for tab in state.tabs {
            tab.closeReader()
            if let webView = tab.webView { tab.isClosing = true; webView.closeBrowserForce(true) } else { tab.close() }
        }
        state.tabs.forEach { tabWillClose($0) }
        return false
    }

    /// The private profiles this window has: its own, and those of tabs moved in from other private windows.
    var privateProfiles: [WinkProfile] {
        guard state.isPrivate else { return [] }
        var profiles = state.privateProfile.map { [$0] } ?? []
        for tab in state.tabs where tab.isPrivate && !profiles.contains(where: { $0 === tab.profile }) {
            profiles.append(tab.profile)
        }
        return profiles
    }

    private func finishClosingWindow() {
        closingWindow = false
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window?.close()
        }
    }

    func windowWillClose(_ notification: Notification) {
        hidePicker.stop()
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        scrollMonitor = nil
        scrollNote?.cancel()
        handoffLoop?.cancel()
        AppDelegate.shared?.windowDidClose(self)
        // Once the close is through, the views go (see `root`).
        DispatchQueue.main.async { [self] in
            window?.contentView = nil
            views = nil
        }
    }

    // Full screen has no row for the toolbar to line the traffic lights up
    // with, and it would stay on screen there as an empty band: it goes away
    // for full screen and comes back after.
    func windowWillEnterFullScreen(_ notification: Notification) {
        windowFullscreenTransition = true
        window?.toolbar?.isVisible = false
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        windowFullscreenTransition = true
        window?.toolbar?.isVisible = true
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        window.toolbar?.isVisible = true
        settleWindowFullscreen()
    }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { settleWindowFullscreen() }

    func windowDidEnterFullScreen(_ notification: Notification) {
        updateTrafficLights()
        settleWindowFullscreen()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        AppDelegate.shared?.lastActiveWindow = self
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        defer { settleWindowFullscreen() }
        if state.contentFullscreen {
            state.contentFullscreen = false
            state.activeTab?.webView?.exitContentFullscreen()
            enteredFullscreenForContent = false
            root.needsLayout = true
        }
        updateTrafficLights()
    }

    func windowDidResize(_ notification: Notification) {
        SessionStore.shared.scheduleSave()
    }

    func windowDidMove(_ notification: Notification) {
        SessionStore.shared.scheduleSave()
    }

    /// Force-closes every browser (used at quit).
    func closeAllForQuit() {
        for tab in state.tabs { tab.closeReader(); tab.isClosing = true; tab.webView?.closeBrowserForce(true) }
    }

    func snapshot() -> SessionSnapshot.WindowState? {
        guard !state.isPrivate, let window else { return nil }
        let tabs = state.tabs.filter { $0.agentOwnerID == nil && !$0.isClosing && !$0.url.isEmpty }
        return SessionSnapshot.WindowState(
            frame: NSStringFromRect(window.frame), sidebarVisible: state.sidebarVisible,
            activeTabID: state.activeTabID,
            tabs: tabs.map { .init(id: $0.id, url: $0.url, title: $0.title, pinned: $0.isPinned, history: $0.keptHistory,
                                   scroll: $0.keptScroll) })
    }

    func restore(_ snapshot: SessionSnapshot.WindowState) {
        for saved in snapshot.tabs {
            let tab = Tab(url: saved.url, title: saved.title, isPinned: saved.pinned,
                          profile: state.defaultProfile, profileKind: .standard, id: saved.id)
            tab.host = self
            tab.favicon = FaviconCache.shared.image(for: Site.host(of: saved.url))
            tab.savedHistory = saved.history?.checked.flatMap { $0.current.url == tab.url ? $0 : nil }
            tab.comingBack = true
            if let spot = saved.scroll?.worthKeeping, spot.url == tab.url {
                tab.lastScroll = spot
                tab.scrollWhenLoaded(spot)  // (once it loads: now for the tab in front, the others when selected)
            }
            state.tabs.append(tab)
        }
        // Only the active tab loads; the rest stay asleep until selected.
        if let id = snapshot.activeTabID, let tab = state.tabs.first(where: { $0.id == id }) {
            select(tab)
        } else if let first = state.tabs.first {
            select(first)
        }
    }
}

/// Who a name and password are for. The same name and port asked over plain http is not the site that
/// was reached over HTTPS: anybody on the network path can answer for it, in the site's own words. So
/// how the server was reached is part of who it is, and so are the kind of sign-in it asks for and the
/// profile that asks. Whatever differs in one of these gets a card of its own, with its own warning.
struct SignInKey: Hashable {
    let fromProxy: Bool
    let scheme: String
    let server: String
    let realm: String
    let kind: String
    let profile: ObjectIdentifier

    init(_ challenge: WinkAuthChallenge, profile: WinkProfile) {
        fromProxy = challenge.fromProxy
        // (A proxy asks the same whatever address it was asked for.)
        scheme = challenge.fromProxy ? "" : SignInText.scheme(challenge)
        server = challenge.host.lowercased() + ":\(challenge.port)"
        realm = challenge.realm
        kind = challenge.scheme
        self.profile = ObjectIdentifier(profile)
    }
}

enum SignInText {
    /// How the address that needs the sign-in is reached: "https", "http".
    static func scheme(_ challenge: WinkAuthChallenge) -> String {
        URLComponents(string: challenge.originURL)?.scheme?.lowercased()
            ?? String(challenge.originURL.prefix { $0 != ":" }).lowercased()
    }

    static func isEncrypted(_ challenge: WinkAuthChallenge) -> Bool {
        ["https", "wss"].contains(scheme(challenge))
    }

    /// A site reached over HTTPS goes by its name, with its port only if that is an unusual one. Anything
    /// else is said as it is: http://bank.example:443 must not read as bank.example.
    static func title(_ challenge: WinkAuthChallenge) -> String {
        if challenge.fromProxy { return "The proxy \(challenge.host):\(challenge.port) needs a name and password" }
        let encrypted = isEncrypted(challenge)
        var server = challenge.host
        if challenge.port > 0, challenge.port != (encrypted ? 443 : 80) { server += ":\(challenge.port)" }
        if !encrypted, !Site.isLocalDevelopment(challenge.host) {
            let scheme = Self.scheme(challenge)
            server = (scheme.isEmpty ? "http" : scheme) + "://" + server
        }
        return "Sign in to \(server)"
    }

    static func message(_ challenge: WinkAuthChallenge, retry: Bool) -> String {
        var lines: [String] = []
        if retry { lines.append("That name or password wasn’t accepted.") }
        // The realm is the server's own wording: quoted, never shown as Wink's.
        let realm = challenge.realm.trimmingCharacters(in: .whitespacesAndNewlines)
        if !realm.isEmpty { lines.append("It says: “\(realm.prefix(80))”") }
        // Basic sign-in over plain http puts the password on the wire as is.
        if !challenge.fromProxy, challenge.scheme == "basic", !isEncrypted(challenge),
           !Site.isLocalDevelopment(challenge.host) {
            lines.append("This connection isn’t encrypted: others on the network could read your password.")
        }
        return lines.joined(separator: "\n")
    }
}

enum PermissionText {
    static func describe(_ kinds: WinkPermissionKinds) -> String {
        var parts: [String] = []
        if kinds.contains(.camera) && kinds.contains(.microphone) { parts.append("use your camera and microphone") }
        else if kinds.contains(.camera) { parts.append("use your camera") }
        else if kinds.contains(.microphone) { parts.append("use your microphone") }
        if kinds.contains(.screenCapture) { parts.append("see your screen") }
        if kinds.contains(.geolocation) { parts.append("know your location") }
        if kinds.contains(.notifications) { parts.append("send notifications") }
        if kinds.contains(.clipboard) { parts.append("read your clipboard") }
        if kinds.contains(.MIDI) { parts.append("control MIDI devices") }
        if kinds.contains(.storageAccess) { parts.append("use cookies across sites") }
        if kinds.contains(.localNetwork) { parts.append("access devices on your local network") }
        if kinds.contains(.multipleDownloads) { parts.append("download several files") }
        return parts.isEmpty ? "use a device permission" : parts.joined(separator: " and ")
    }

    static func symbol(_ kinds: WinkPermissionKinds) -> String {
        if kinds.contains(.camera) { return "video" }
        if kinds.contains(.microphone) { return "mic" }
        if kinds.contains(.screenCapture) { return "rectangle.dashed.badge.record" }
        if kinds.contains(.geolocation) { return "location" }
        if kinds.contains(.notifications) { return "bell" }
        if kinds.contains(.clipboard) { return "doc.on.clipboard" }
        if kinds.contains(.multipleDownloads) { return "arrow.down.circle" }
        return "hand.raised"
    }
}
