import AppKit
import WinkEngine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static private(set) weak var shared: AppDelegate?
    static var launchStart = Date()

    private(set) var windows: [BrowserWindowController] = []
    weak var lastActiveWindow: BrowserWindowController? {
        didSet { Handoff.shared.setNeedsRefresh() }  // its page is the one on offer
    }
    private var terminating = false
    private var launched = false
    private var pendingURLs: [String] = []
    private var settingsWindow: NSWindow?

    override init() {
        super.init()
        AppDelegate.shared = self
    }

    var activeWindow: BrowserWindowController? {
        if let key = NSApp.keyWindow?.windowController as? BrowserWindowController { return key }
        if let main = NSApp.mainWindow?.windowController as? BrowserWindowController { return main }
        return lastActiveWindow ?? windows.first
    }

    var allTabs: [Tab] { windows.flatMap { $0.state.tabs.filter { !$0.isClosing } } }

    // MARK: - Launch

    func applicationWillFinishLaunching(_ notification: Notification) {
        if DebugDriver.isHeadless {
            NSApp.setActivationPolicy(.accessory)
            // ...nor the engine's own windows (Chromium's picture in picture),
            // while Wink's count as seen (NSWindow+Headless).
            NSWindow.keepEngineWindowsClear()
        }
        WinkWebView.offersTranslation = PageWords.canTranslate
        NSApp.mainMenu = MainMenu.build()
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleGetURL(_:replyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let paths = WinkPaths.shared
        HistoryStore.shared.open(at: paths.state.appendingPathComponent("history.sqlite"))
        HistoryStore.shared.prune(olderThanDays: WinkSettings.shared.historyRetentionDays)
        _ = PrivacyReport.shared  // (what's older than the Privacy Report keeps goes now too)
        ReadingList.shared.start()
        ContentBlockerService.shared.start()
        // What sites were let use (or refused) is for one session: Chromium would keep it for good.
        SitePermissions.clearKept(in: .default)
        MouseButtons.start()

        SessionStore.shared.snapshotProvider = { [weak self] in
            SessionSnapshot(windows: self?.windows.compactMap { $0.snapshot() } ?? [])
        }
        TabSleeper.shared.windowsProvider = { [weak self] in self?.windows.map(\.state) ?? [] }
        TabSleeper.shared.start()
        Connectivity.shared.start()
        DownloadProgress.shared.start()

        WinkRuntime.relaunchHandler = { [weak self] arguments in
            let urls = arguments.filter { $0.hasPrefix("http://") || $0.hasPrefix("https://") }
            if urls.isEmpty { self?.newWindow(isPrivate: false) } else { urls.forEach { self?.openExternalURL($0) } }
            Self.activate()
        }

        AgentHub.shared.start()
        UpdateCenter.shared.start()
        ClaudeCodeLink.shared.linkAtLaunch()
        DebugDriver.shared.startIfRequested()

        if WinkSettings.shared.restoreSession, let snapshot = SessionStore.shared.load(), !snapshot.windows.isEmpty {
            for saved in snapshot.windows {
                let frame = saved.frame.map { NSRectFromString($0) }
                let controller = makeWindow(isPrivate: false, frame: frame, sidebarVisible: saved.sidebarVisible)
                controller.restore(saved)
            }
        }
        if windows.isEmpty { newWindow(isPrivate: false) }
        if !WinkSettings.shared.onboardingComplete && !DebugDriver.isHeadless {
            windows.first?.state.welcomeVisible = true
        }
        launched = true
        let urls = pendingURLs
        pendingURLs.removeAll()
        urls.forEach { openExternalURL($0) }
        Self.activate()
        NSLog("[wink] ready in %.0f ms", Date().timeIntervalSince(Self.launchStart) * 1000)
        // Then what launch didn't wait for: the languages to check spelling in.
        DispatchQueue.main.async {
            EngineConfiguration.findSpellingLanguages()
            self.applyProfilePreferences()
        }
    }

    /// Wink's engine settings, on every profile in use (the private windows'
    /// too, so pages already open follow at once) and on those made later.
    func applyProfilePreferences() {
        ContentBlockerService.shared.applyProfilePreferences(to: [WinkProfile.default] + windows.compactMap(\.state.privateProfile))
    }

    @objc func showWelcome(_ sender: Any?) {
        WelcomeModel.shared.step = 0
        (activeWindow ?? newWindow(isPrivate: false)).state.welcomeVisible = true
    }

    @objc func checkForUpdates(_ sender: Any?) {
        UpdateCenter.shared.checkNow()
    }

    @objc func showImport(_ sender: Any?) {
        ImportWindow.show()
    }

    /// File › Import Bookmarks from File…: Safari's export, or any browser's bookmarks file (BookmarksFile).
    @objc func importBookmarksFileAction(_ sender: Any?) { BookmarksFile.chooseAndImport() }
    /// File › Export Bookmarks…: every bookmark, as a file any browser imports.
    @objc func exportBookmarksAction(_ sender: Any?) { BookmarksFile.chooseAndExport() }

    /// Brings Wink forward (never for a headless test instance).
    static func activate() {
        guard !DebugDriver.isHeadless else { return }
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Windows

    /// The browser window in front at that point on the screen, if it is one
    /// of Wink's (another app's window over it there: none).
    func browserWindow(at point: NSPoint) -> BrowserWindowController? {
        let number = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        return windows.first { $0.window?.windowNumber == number }
    }

    @discardableResult
    func makeWindow(isPrivate: Bool, frame: NSRect? = nil, sidebarVisible: Bool? = nil,
                    privateProfile: WinkProfile? = nil) -> BrowserWindowController {
        let state = BrowserWindowState(isPrivate: isPrivate,
                                       sidebarVisible: sidebarVisible ?? WinkSettings.shared.sidebarVisible,
                                       privateProfile: privateProfile)
        let controller = BrowserWindowController(state: state, frame: frame)
        windows.append(controller)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        lastActiveWindow = controller
        return controller
    }

    @discardableResult
    func newWindow(isPrivate: Bool) -> BrowserWindowController {
        let controller = makeWindow(isPrivate: isPrivate)
        if !DebugDriver.isHeadless {
            DispatchQueue.main.async { CommandBarController.shared.show(for: controller, mode: .newTab) }
        }
        return controller
    }

    func windowDidClose(_ controller: BrowserWindowController) {
        windows.removeAll { $0 === controller }
        // A private window's downloads leave the list with the last window that has its profile.
        if controller.state.isPrivate { DownloadManager.shared.forgetEndedPrivate() }
        // And what was hidden in private windows, with the last of them.
        if controller.state.isPrivate, !windows.contains(where: { $0.state.isPrivate }) { HiddenItems.shared.forgetPrivate() }
        if lastActiveWindow === controller { lastActiveWindow = windows.last }
        Handoff.shared.setNeedsRefresh()
        if !terminating { SessionStore.shared.scheduleSave() }
    }

    func reveal(_ tab: Tab) {
        guard let controller = windows.first(where: { $0.state.tabs.contains { $0.id == tab.id } }) else { return }
        controller.window?.makeKeyAndOrderFront(nil)
        controller.select(tab)
    }

    func window(containing tab: Tab) -> BrowserWindowController? {
        windows.first { $0.state.tabs.contains { $0.id == tab.id } }
    }

    // MARK: - External URLs

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, replyEvent: NSAppleEventDescriptor) {
        guard let url = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue else { return }
        openExternalURL(url)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        urls.forEach { openExternalURL($0.absoluteString) }
    }

    /// Handoff: a page from another of the user's devices. The Mac asks first whether Wink takes the kind...
    func application(_ application: NSApplication, willContinueUserActivityWithType userActivityType: String) -> Bool {
        userActivityType == NSUserActivityTypeBrowsingWeb
    }

    /// ...then hands it over, and it opens in a tab, as a link from another app does.
    func application(_ application: NSApplication, continue userActivity: NSUserActivity,
                     restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard let url = Handoff.received(userActivity) else { return false }
        openExternalURL(url.absoluteString)
        return true
    }

    func openExternalURL(_ url: String) {
        guard launched else { pendingURLs.append(url); return }
        let controller = activeWindow.flatMap { $0.state.isPrivate ? nil : $0 } ?? windows.first { !$0.state.isPrivate }
            ?? makeWindow(isPrivate: false)
        controller.newTab(url: url, activate: true)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            if let window = windows.first { window.window?.makeKeyAndOrderFront(nil) } else { newWindow(isPrivate: false) }
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// (AppKit keeps nothing of Wink's windows: see BrowserWindowController.)
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "New Window", action: #selector(newWindowAction(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "New Private Window", action: #selector(newPrivateWindowAction(_:)), keyEquivalent: "")
        return menu
    }

    // MARK: - Termination

    /// Called for ⌘Q, Dock Quit and logout (WinkApplication.terminate:).
    func beginTermination() {
        guard !terminating else { return }
        // A download would be cut short: that is worth one question.
        if DownloadManager.shared.hasActive, !confirmQuitDuringDownloads() { return }
        terminating = true
        // Where each page is scrolled to, for when Wink opens again: every page asked at once, and a page that
        // doesn't answer within half a second keeps what was read of it before (Tab.noteScroll).
        let pages = allTabs.filter { $0.webView != nil && !$0.isAsleep && !$0.isPrivate && $0.agentOwnerID == nil }
        guard !pages.isEmpty else { return finishTermination() }
        Task { @MainActor in
            await withTaskGroup(of: Void.self) { group in
                for tab in pages { group.addTask { await tab.noteScroll(timeout: 0.5) } }
            }
            self.finishTermination()
        }
    }

    private func finishTermination() {
        // Nothing half-done is left behind looking like a file.
        DownloadManager.shared.stopAllForQuit()
        WinkWebView.stopKeepingViewsForDownloads()
        CommandBarController.shared.hide()
        SessionStore.shared.saveNow()
        AgentHub.shared.shutdown()
        AgentPanelModel.shared.shutdown()
        WinkRuntime.allBrowsersClosedHandler = { WinkRuntime.quitMessageLoop() }
        windows.forEach { $0.closeAllForQuit() }
        if WinkRuntime.liveBrowserCount == 0 {
            WinkRuntime.quitMessageLoop()
            return
        }
        // Never hang on quit: give pages a moment, then exit regardless.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { WinkRuntime.quitMessageLoop() }
    }

    private func confirmQuitDuringDownloads() -> Bool {
        let count = DownloadManager.shared.activeCount
        let alert = NSAlert()
        alert.messageText = count == 1 ? "A download is still on its way" : "\(count) downloads are still on their way"
        alert.informativeText = "If you quit now, Wink stops \(count == 1 ? "it" : "them") and removes the unfinished \(count == 1 ? "file" : "files")."
        alert.addButton(withTitle: "Keep Downloading")
        alert.addButton(withTitle: "Quit Anyway")
        // A headless Wink has nobody to ask: a test's answer, or "quit".
        if DebugDriver.isHeadless { return DebugDriver.shared.answer(alert) != alert.buttons.first?.title }
        return alert.runModal() == .alertSecondButtonReturn
    }

    // MARK: - Settings

    @objc func showSettings(_ sender: Any?) {
        if settingsWindow == nil { settingsWindow = SettingsWindow.make() }
        settingsWindow?.center()
        settingsWindow?.makeKeyAndOrderFront(nil)
        Self.activate()
    }

    // MARK: - Menu actions (routed to the active window)

    @objc func newTabAction(_ sender: Any?) {
        guard let window = activeWindow else { newWindow(isPrivate: false); return }
        CommandBarController.shared.show(for: window, mode: .newTab)
    }
    @objc func newWindowAction(_ sender: Any?) { newWindow(isPrivate: false) }
    @objc func newPrivateWindowAction(_ sender: Any?) { newWindow(isPrivate: true) }
    @objc func openLocationAction(_ sender: Any?) {
        guard let window = activeWindow else { newWindow(isPrivate: false); return }
        window.focusAddressBar()
    }
    @objc func closeTabAction(_ sender: Any?) { closeTab(inFront: NSApp.keyWindow) }

    /// ⌘W: a window of Wink's own that has no tabs (Settings, Import, the Task Manager, the Privacy Report) closes
    /// when it's in front, as in any Mac app, rather than a tab of the browser window behind it.
    func closeTab(inFront key: NSWindow?) {
        if let key, key === settingsWindow || ImportWindow.owns(key) || TaskManager.owns(key) || PrivacyReportWindow.owns(key) {
            key.close()
            return
        }
        activeWindow?.closeActiveTab()
    }

    /// Window › Task Manager.
    @objc func taskManagerAction(_ sender: Any?) { TaskManager.show() }
    /// Wink › Privacy Report.
    @objc func privacyReportAction(_ sender: Any?) { PrivacyReportWindow.show() }
    @objc func closeWindowAction(_ sender: Any?) { NSApp.keyWindow?.performClose(nil) }
    @objc func reopenClosedTabAction(_ sender: Any?) { RecentlyClosed.shared.reopenLast() }
    @objc func toggleDownloadsAction(_ sender: Any?) { activeWindow?.state.downloadsVisible.toggle() }
    @objc func reloadAction(_ sender: Any?) { activeWindow?.reload() }
    @objc func hardReloadAction(_ sender: Any?) { activeWindow?.reloadIgnoringCache() }
    @objc func stopAction(_ sender: Any?) { activeWindow?.stopLoading() }
    @objc func backAction(_ sender: Any?) { activeWindow?.goBack() }
    @objc func forwardAction(_ sender: Any?) { activeWindow?.goForward() }
    /// ⌘← and ⌘→, when nothing is being typed (MainMenu).
    @objc func backByArrowAction(_ sender: Any?) { activeWindow?.goBack() }
    @objc func forwardByArrowAction(_ sender: Any?) { activeWindow?.goForward() }
    @objc func findAction(_ sender: Any?) { activeWindow?.showFindBar() }
    @objc func findNextAction(_ sender: Any?) { activeWindow?.findAgain(forward: true) }
    @objc func findPreviousAction(_ sender: Any?) { activeWindow?.findAgain(forward: false) }
    @objc func useSelectionForFindAction(_ sender: Any?) { activeWindow?.useSelectionForFind() }
    @objc func viewSourceAction(_ sender: Any?) { activeWindow?.viewSource() }
    @objc func exportPDFAction(_ sender: Any?) { activeWindow?.exportPDFWithPanel() }
    @objc func savePageAction(_ sender: Any?) { activeWindow?.savePageWithPanel() }
    @objc func openFileAction(_ sender: Any?) {
        guard !DebugDriver.isHeadless else { return }  // a panel waits for a person
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        open(files: panel.urls)
    }

    /// Files from this Mac (a page, a PDF, a picture), each in a tab of its own.
    func open(files: [URL]) {
        guard !files.isEmpty else { return }
        let window = activeWindow ?? makeWindow(isPrivate: false)
        files.forEach { window.newTab(url: $0.absoluteString, activate: true) }
        if !DebugDriver.isHeadless { window.window?.makeKeyAndOrderFront(nil) }
    }

    @objc func helpAction(_ sender: NSMenuItem) {
        guard let page = HelpPage(rawValue: sender.tag) else { return }
        openExternalURL(page.url)
    }
    // (With Reader on, these are Reader's: what shows the page.)
    @objc func zoomInAction(_ sender: Any?) { activeWindow?.zoom(.zoomIn) }
    @objc func zoomOutAction(_ sender: Any?) { activeWindow?.zoom(.zoomOut) }
    @objc func actualSizeAction(_ sender: Any?) { activeWindow?.zoom(.actualSize) }
    @objc func toggleReaderAction(_ sender: Any?) { activeWindow?.toggleReader() }
    @objc func translatePageAction(_ sender: Any?) { activeWindow?.toggleTranslation() }
    /// View › Listen to Page (⇧⌘U), or Stop Listening for the page being read.
    @objc func listenAction(_ sender: Any?) {
        if let tab = activeWindow?.activeTab { Listening.shared.toggle(tab) }
    }
    @objc func pauseListeningAction(_ sender: Any?) { Listening.shared.togglePause() }
    @objc func pictureInPictureAction(_ sender: Any?) { activeWindow?.enterPictureInPicture() }
    @objc func hideDistractingItemsAction(_ sender: Any?) { activeWindow?.toggleHidingItems() }
    @objc func showHiddenItemsAction(_ sender: Any?) { activeWindow?.showHiddenItems() }
    @objc func toggleSidebarAction(_ sender: Any?) { activeWindow?.toggleSidebar() }
    @objc func toggleTabPlacementAction(_ sender: Any?) {
        let settings = WinkSettings.shared
        settings.tabPlacement = settings.tabPlacement == .top ? .left : .top
    }
    @objc func toggleAgentPanelAction(_ sender: Any?) { activeWindow?.toggleAgentPanel() }
    @objc func toggleWinkyBarAction(_ sender: Any?) { activeWindow?.toggleWinkyBar() }
    @objc func devToolsAction(_ sender: Any?) { activeWindow?.activeTab?.webView?.showDevTools() }
    @objc func printAction(_ sender: Any?) { activeWindow?.activeTab?.contentView?.printPage() }
    @objc func shareAction(_ sender: Any?) { activeWindow?.shareActivePage() }
    @objc func nextTabAction(_ sender: Any?) { activeWindow?.selectAdjacentTab(offset: 1) }
    @objc func previousTabAction(_ sender: Any?) { activeWindow?.selectAdjacentTab(offset: -1) }
    @objc func selectTabAction(_ sender: NSMenuItem) { activeWindow?.selectTab(atSidebarIndex: sender.tag) }
    @objc func bookmarkAction(_ sender: Any?) { activeWindow?.toggleBookmark() }
    @objc func bookmarkAllTabsAction(_ sender: Any?) { activeWindow?.askToBookmarkAllTabs() }
    @objc func readingListAction(_ sender: Any?) { activeWindow?.toggleReadingList() }
    @objc func copyURLAction(_ sender: Any?) {
        guard let url = activeWindow?.activeTab?.url, !url.isEmpty else { return }
        NSPasteboard.copy(url)
    }
    @objc func moveTabToNewWindowAction(_ sender: Any?) {
        guard let window = activeWindow, let tab = window.activeTab else { return }
        window.moveToNewWindow(tab)
    }

    @objc func mergeAllWindowsAction(_ sender: Any?) { activeWindow?.mergeAllWindows() }

    @objc func pinTabAction(_ sender: Any?) {
        guard let window = activeWindow, let tab = window.activeTab else { return }
        window.togglePin(tab)
    }
    @objc func stopAgentsAction(_ sender: Any?) { AgentHub.shared.stopAll(reason: "Stopped by you") }
    @objc func connectClaudeCodeAction(_ sender: Any?) { AgentIntegrations.connectClaudeCode() }
    @objc func shareTabWithAgentsAction(_ sender: Any?) {
        guard let tab = activeWindow?.activeTab else { return }
        tab.sharedWithAgents.toggle()
    }
    @objc func clearBrowsingDataAction(_ sender: Any?) { PrivacyActions.clearBrowsingData() }
    /// History › Show All History (⌘Y), or Hide History while it's shown. A private window keeps no history: its
    /// ⌘Y shows the history in an everyday window (the frontmost, or a new one), as Chrome's does.
    /// Bookmarks › Show All Bookmarks (⌥⌘B), or Hide Bookmarks while it's shown: in any window, a private one too.
    @objc func showAllBookmarksAction(_ sender: Any?) {
        (activeWindow ?? makeWindow(isPrivate: false)).bookmarks.toggle()
    }

    @objc func showAllHistoryAction(_ sender: Any?) {
        if let window = activeWindow, !window.state.isPrivate {
            window.history.toggle()
            return
        }
        let window = NSApp.orderedWindows.lazy.compactMap { $0.windowController as? BrowserWindowController }
            .first { !$0.state.isPrivate } ?? windows.last(where: { !$0.state.isPrivate }) ?? makeWindow(isPrivate: false)
        window.history.show()
        if !DebugDriver.isHeadless { window.window?.makeKeyAndOrderFront(nil) }
    }
    @objc func toggleSpellingAction(_ sender: Any?) {
        WinkSettings.shared.checkSpellingWhileTyping.toggle()
        applyProfilePreferences()
    }
}

extension AppDelegate: NSMenuItemValidation {
    /// A text field of Wink's own has the keys: the key window's first responder is a field editor or a text view.
    /// (A hidden test copy has no key window: the window its keys go to, then.)
    private var typingInWink: Bool {
        (NSApp.keyWindow ?? activeWindow?.window)?.firstResponder is NSText
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(toggleSidebarAction(_:)):
            // With tabs on top there is no sidebar to toggle.
            return WinkSettings.shared.tabPlacement == .left
        case #selector(toggleTabPlacementAction(_:)):
            menuItem.state = WinkSettings.shared.tabPlacement == .top ? .on : .off
            return true
        case #selector(toggleSpellingAction(_:)):
            menuItem.state = WinkSettings.shared.checkSpellingWhileTyping ? .on : .off
            return true
        case #selector(reopenClosedTabAction(_:)):
            // ⇧⌘T takes back the last close, whichever it was.
            let last = RecentlyClosed.shared.entries.last
            menuItem.title = last?.isWindow == true ? "Reopen Closed Window" : "Reopen Closed Tab"
            return last != nil
        case #selector(toggleDownloadsAction(_:)):
            // The list hangs under its button, which is there once something was downloaded (and, in an everyday
            // window, not only in a private one: DownloadManager.shown).
            guard let window = activeWindow else { return false }
            return !DownloadManager.shared.shown(inPrivateWindow: window.state.isPrivate).isEmpty
        // What can't be done right now is greyed out, as in any Mac app.
        case #selector(backAction(_:)):
            return activeWindow?.activeTab?.canGoBack ?? false
        case #selector(forwardAction(_:)):
            return activeWindow?.activeTab?.canGoForward ?? false
        // ⌘← and ⌘→ move the caret in a text field of Wink's own (the address bar, Find, the command bar), which
        // keeps them. A field in the page never lets them through to here.
        case #selector(backByArrowAction(_:)):
            return !typingInWink && (activeWindow?.activeTab?.canGoBack ?? false)
        case #selector(forwardByArrowAction(_:)):
            return !typingInWink && (activeWindow?.activeTab?.canGoForward ?? false)
        case #selector(stopAction(_:)):
            return activeWindow?.activeTab?.isLoading ?? false
        case #selector(pinTabAction(_:)):
            menuItem.title = activeWindow?.activeTab?.isPinned == true ? "Unpin Tab" : "Pin Tab"
            return activeWindow?.activeTab != nil
        case #selector(showAllHistoryAction(_:)):
            menuItem.title = activeWindow?.history.isShown == true ? "Hide History" : "Show All History"
            return true
        case #selector(showAllBookmarksAction(_:)):
            menuItem.title = activeWindow?.bookmarks.isShown == true ? "Hide Bookmarks" : "Show All Bookmarks"
            return true
        case #selector(bookmarkAction(_:)):
            menuItem.title = activeWindow?.isBookmarked == true ? "Remove Bookmark" : "Bookmark This Page"
            return activeWindow?.bookmarkable ?? false
        case #selector(bookmarkAllTabsAction(_:)):
            return (activeWindow?.bookmarkableTabs.count ?? 0) > 1
        case #selector(readingListAction(_:)):
            menuItem.title = activeWindow?.isOnReadingList == true ? "Remove from Reading List" : "Add to Reading List"
            return activeWindow?.bookmarkable ?? false
        case #selector(hideDistractingItemsAction(_:)):
            guard let window = activeWindow else { return false }
            menuItem.title = window.hidePicker.isOn ? "Done Hiding Items" : "Hide Distracting Items…"
            return window.hidePicker.isOn || window.state.activeTab.map(window.canHideItems) == true
        case #selector(showHiddenItemsAction(_:)):
            guard let tab = activeWindow?.state.activeTab else { return false }
            return HiddenItems.shared.count(in: tab) > 0
        case #selector(toggleReaderAction(_:)):
            let tab = activeWindow?.activeTab
            menuItem.title = tab?.reader != nil ? "Hide Reader" : "Show Reader"
            return tab?.reader != nil || tab?.readerAvailable == true
        case #selector(listenAction(_:)):
            let tab = activeWindow?.activeTab
            let reading = tab.map { Listening.shared.isReading($0) } ?? false
            menuItem.title = reading ? "Stop Listening" : "Listen to Page"
            return reading || Listening.canListen(to: tab)
        case #selector(pauseListeningAction(_:)):
            menuItem.title = Listening.shared.phase == .paused ? "Resume Listening" : "Pause Listening"
            return Listening.shared.phase == .speaking || Listening.shared.phase == .paused
        case #selector(translatePageAction(_:)):
            let tab = activeWindow?.activeTab
            let translation = tab?.translation ?? .none
            menuItem.title = PageTranslator.menuTitle(translation)
            menuItem.isHidden = !PageTranslator.isAvailable
            return tab?.reader == nil && translation != .none
        case #selector(moveTabToNewWindowAction(_:)):
            guard let window = activeWindow, let tab = window.activeTab else { return false }
            return window.canMoveToNewWindow(tab)
        case #selector(mergeAllWindowsAction(_:)):
            guard let window = activeWindow else { return false }
            return window.hasWindowsToMerge
        case #selector(closeTabAction(_:)), #selector(closeWindowAction(_:)), #selector(openLocationAction(_:)),
             #selector(toggleAgentPanelAction(_:)), #selector(toggleWinkyBarAction(_:)):
            return activeWindow != nil
        case #selector(nextTabAction(_:)), #selector(previousTabAction(_:)):
            return (activeWindow?.state.tabs.count ?? 0) > 1
        case #selector(selectTabAction(_:)):
            // "Tab 4" needs a fourth tab; "Last Tab" any.
            let count = activeWindow?.state.tabs.count ?? 0
            return menuItem.tag == 8 ? count > 0 : menuItem.tag < count
        case #selector(findNextAction(_:)), #selector(findPreviousAction(_:)), #selector(findAction(_:)),
             #selector(useSelectionForFindAction(_:)), #selector(reloadAction(_:)), #selector(hardReloadAction(_:)),
             #selector(devToolsAction(_:)), #selector(printAction(_:)), #selector(exportPDFAction(_:)), #selector(savePageAction(_:)),
             #selector(copyURLAction(_:)), #selector(shareTabWithAgentsAction(_:)), #selector(pictureInPictureAction(_:)):
            // These act on the page in front: there has to be one.
            return activeWindow?.activeTab?.hasPage ?? false
        case #selector(zoomInAction(_:)):
            return activeWindow?.canZoom(.zoomIn) ?? false
        case #selector(zoomOutAction(_:)):
            return activeWindow?.canZoom(.zoomOut) ?? false
        case #selector(actualSizeAction(_:)):
            // (At actual size already, there is nothing to go back to.)
            return activeWindow?.canZoom(.actualSize) ?? false
        case #selector(viewSourceAction(_:)):
            return activeWindow?.activeTab?.hasSource ?? false
        case #selector(shareAction(_:)):
            // Only a web page's address can be passed on.
            return activeWindow?.activeTab.flatMap { Sharing.webAddress($0.url) } != nil
        default:
            return true
        }
    }
}
