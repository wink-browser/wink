import AppKit
import Observation
import WinkEngine

enum TabProfileKind: String, Codable {
    case standard
    case privateBrowsing
    case agentIsolated
}

struct ConsoleEntry {
    let level: WinkConsoleLevel
    let message: String
    let source: String
    let line: Int
    let timestamp: Date
}

struct LoadFailure: Equatable {
    let code: Int
    let description: String
    let url: String
    /// What the site answered, when it answered with an error and no page
    /// (code -379); otherwise 0.
    var status = 0
    /// The page came from a form: trying again sends the form again.
    var fromForm = false
}

/// Window-level owner of a tab; receives events that affect the tab strip.
@MainActor
protocol TabHost: AnyObject {
    func tab(_ tab: Tab, createPopupFor url: String, disposition: WinkOpenDisposition) -> WinkWebView?
    func tab(_ tab: Tab, open url: String, disposition: WinkOpenDisposition)
    /// A link to another app (see ExternalLinks): whether it can get anywhere
    /// from this tab, and then the going. `asker` is the address that led to it.
    func tab(_ tab: Tab, canOpenInAnotherApp link: String) -> Bool
    func tab(_ tab: Tab, openInAnotherApp link: String, origin: WinkAppLinkOrigin, askedBy asker: String)
    func tabWillClose(_ tab: Tab)
    func tab(_ tab: Tab, didRequestFullscreen fullscreen: Bool)
    func tab(_ tab: Tab, requestPermissions kinds: WinkPermissionKinds, origin: String,
             decision: @escaping (Bool) -> Void)
    func tab(_ tab: Tab, contextAction action: WinkContextAction, info: WinkContextMenuInfo)
    func tab(_ tab: Tab, authChallenge challenge: WinkAuthChallenge,
             completion: @escaping (String?, String?) -> Void)
    func tabDidNavigate(_ tab: Tab)
    /// Another page is coming in the tab (not a page changing its own address): what the page before asked
    /// to use needs no answer any more.
    func tabStartedAnotherPage(_ tab: Tab)
    /// Reload on a page that came from a form: whether to send the form again is the user's to say.
    func tabWantsToSendFormAgain(_ tab: Tab)
    /// The tab was opened for an address that turned out to be no page: a
    /// download, a link to another app.
    func tabHasNothingToShow(_ tab: Tab)
    /// The page asks something of the user (see PageDialog); the answer goes
    /// to `answerPageDialog`. And: the engine dropped the question (the page
    /// went, or an agent answered).
    func tab(_ tab: Tab, asks dialog: PageDialog)
    func tabPageDialogClosed(_ tab: Tab)
    /// Reader came or went for the tab (see Reader.swift): the page area shows
    /// it, or the page again.
    func tabReaderChanged(_ tab: Tab)
    /// Reader's page is up: it takes the keys if the page had them.
    func tabReaderIsReady(_ tab: Tab)
    /// A link followed in Reader: Reader goes and the tab goes there, or a new tab opens it.
    func tab(_ tab: Tab, readerOpens url: String, disposition: WinkOpenDisposition)
}

/// A browser tab. Owns (at most) one Chromium view; a tab without a view is
/// "asleep" (discarded) and is recreated on demand from its URL.
@MainActor
@Observable
final class Tab: NSObject, Identifiable, WinkWebViewDelegate {
    let id: UUID
    var url: String
    var title: String
    var favicon: NSImage?
    var isLoading = false
    var progress: Double = 0
    var canGoBack = false
    var canGoForward = false
    var isPinned: Bool
    var blockedCount = 0
    var lastBlockedHost = ""
    var hasCrashed = false
    /// Its page's process was ended in the Task Manager (so its page didn't crash: it was ended).
    var endedInTaskManager = false
    var statusText = ""
    /// Windows the page on screen tried to open by itself, with no click behind
    /// them, and that Wink held back: their addresses, oldest first ("" for a
    /// blank one). See PopupBlocking.
    var blockedPopups: [String] = []
    /// The page on screen has already asked, by itself and not by a click, to
    /// open a link in another app. It gets to do that once (see ExternalLinks).
    @ObservationIgnored var hasAskedForAnotherApp = false
    var isCapturingMedia = false
    var isAudioMuted = false {
        didSet { webView?.isAudioMuted = isAudioMuted }
    }
    /// The page is making sound (or was, moments ago). Shown as the speaker on the tab.
    private(set) var isPlayingAudio = false
    var findMatches = 0
    var findActiveMatch = 0
    var loadFailure: LoadFailure?
    /// The page on screen reads as an article: Reader can show it.
    var readerAvailable = false
    /// Reader, on screen over the page (see Reader.swift).
    private(set) var reader: ReaderPage?
    /// Translate Page (PageTranslator): whether the page on screen can be translated, is being, or is.
    var translation: PageTranslator.State = .none
    /// The language this tab translates the pages that come in it from, since a page in it was translated (until
    /// Show Original), as in Chrome.
    @ObservationIgnored var translatesFrom: String?
    @ObservationIgnored var translationCheck: Task<Void, Never>?
    @ObservationIgnored var translationJob: Task<Void, Never>?
    /// One more each time the tab shows another document, or none: an answer about the one before is no answer.
    @ObservationIgnored var translationGeneration = 0
    /// How many requests the Translation framework had for this tab's page (a label the page repeats goes once).
    @ObservationIgnored var translationRequests = 0
    /// The page's title as Translate Page wrote it (spaces as the engine gives a title): Wink's words, not the
    /// page's, so History keeps the page's own.
    @ObservationIgnored var translatedTitle: String?
    /// What shows the tab's page: Reader when it is on, else the page itself.
    var contentView: WinkWebView? { reader?.view ?? webView }
    /// The page's zoom in percent (100 is actual size), as last read. Chromium
    /// keeps zoom per site, so it changes with the page, and with a zoom in any
    /// tab of the same site (BrowserWindowController.zoom reads them all again).
    private(set) var zoomPercent = 100
    /// Whether that is the zoom the page shows unless zoomed by hand: Settings' page zoom (PageZoom), and for
    /// Reader its own 100%. The address bar's zoom chip shows when it isn't.
    var zoomIsDefault: Bool { zoomPercent == (reader == nil ? WinkSettings.shared.pageZoom : 100) }

    /// Reads the page's zoom again: after a zoom, or once another page is there.
    func refreshZoom() {
        let percent: Int
        if let reader {
            percent = reader.zoom  // (Reader's own, see ReaderZoom)
        } else {
            guard let view = webView else { return }
            percent = Int((pow(1.2, view.zoomLevel) * 100).rounded())
        }
        if percent != zoomPercent { zoomPercent = percent }
    }
    /// The address in `url` is a name typed without "https://", which Wink put
    /// in front: holds from that load until a page arrives (see `askedURL`).
    @ObservationIgnored var schemeAssumed = false
    /// The address as it was given, when a name and password were written
    /// into it: the engine is asked for that once and keeps them for its own
    /// page (the sign-in, Back), while `url`, which history, the session,
    /// closed tabs, Copy, Share, Handoff and agents read, has neither.
    @ObservationIgnored private var addressToLoad: String?
    /// The tab's page is come back to when its next view is made (Wink started again, the tab was reopened or
    /// duplicated, or put to sleep without its view): no new visit, whether or not it has a list to build too.
    @ObservationIgnored var comingBack = false
    /// The Back and Forward list the tab's next view is built with, while the tab has no view of its own to keep
    /// it (Wink started again, the tab was reopened or duplicated, or put to sleep without its view), or that
    /// view is still building it. See KeptHistory.
    @ObservationIgnored var savedHistory: KeptHistory? {
        didSet {  // (a tab with no view of its own goes by its list: Back and Forward, for its buttons and menus)
            if webView == nil {
                canGoBack = (savedHistory?.index ?? 0) > 0
                canGoForward = savedHistory.map { $0.index + 1 < $0.pages.count } ?? false
            }
        }
    }
    /// The certificate problem behind `loadFailure`, when that is what stopped the page.
    var certificateError: WinkCertificateError?
    /// The page on screen came over a connection the user accepted despite a
    /// certificate problem: it is never shown as secure.
    var hasCertificateProblem = false
    var lastActive = Date()
    var isAsleep = true
    var isClosing = false
    /// The page has asked something (PageDialog) and waits for the answer.
    var hasWaitingDialog = false
    /// A card of the window's waits for an answer for this tab (a site asking to use something, a sign-in, an
    /// app to open): it shows while the tab is in front, and the tab's row says so meanwhile.
    var hasWaitingCard = false {
        // (An agent waiting for the page to load waits for the user now: it hears so at once; see BrowserTools.)
        didSet { if hasWaitingCard, !oldValue { finishLoadWaiters(false) } }
    }
    /// How many questions this page has asked: from the second, the card offers quiet.
    @ObservationIgnored var pageDialogsShown = 0
    /// The dialog that is open was also reported to the agent's instruments.
    @ObservationIgnored private var agentKnowsDialog = false
    /// Close requested by the user; hidden while unload handlers run.
    var closeRequested = false
    let profileKind: TabProfileKind

    // Agent state — surfaced in the UI so the user always sees agent activity.
    var agentOwnerID: UUID?
    var agentOwnerName: String?
    /// What the agent is doing right now ("Clicking “Send”"); nil between steps.
    var agentAction: String?
    /// An agent is working in this tab (stays on while it thinks between steps).
    var agentActive = false
    /// The session that acted here most recently.
    var agentSessionID: UUID?
    var sharedWithAgents = false
    /// Image pixels per CSS pixel of the agent's last viewport screenshot, so
    /// coordinates read off that image map back to the page.
    @ObservationIgnored var agentScreenshotScale: Double = 1
    /// When the last main-frame load finished (agents wait on navigations).
    @ObservationIgnored var lastLoadFinished: Date?

    @ObservationIgnored weak var host: TabHost?
    @ObservationIgnored private(set) var webView: WinkWebView?
    @ObservationIgnored let profile: WinkProfile
    @ObservationIgnored var console = RingBuffer<ConsoleEntry>(capacity: 400)
    @ObservationIgnored private var faviconURL: String?
    @ObservationIgnored private var sleeping = false
    /// A sleep on its way (the engine first asks the page's process which tabs it holds): waking calls it off.
    @ObservationIgnored private var sleepRequest = 0
    @ObservationIgnored private var sleepAsked = false
    /// Not to be put to sleep before then: it couldn't be without losing something (TabSleeper).
    @ObservationIgnored var sleepPostponedUntil: Date?
    /// Where the page was scrolled to when the tab went to sleep: put back once it has loaded again.
    @ObservationIgnored private var scrollToRestore: PageScroll?
    /// Where the page was last seen scrolled to (`noteScroll`): kept with the session and a closed tab.
    @ObservationIgnored var lastScroll: PageScroll?
    /// The page whose load last finished, by `pageGeneration` (-1: none yet).
    @ObservationIgnored private var loadedGeneration = -1
    @ObservationIgnored private var loadWaiters: [(Bool) -> Void] = []
    @ObservationIgnored private var browserWaiters: [() -> Void] = []
    @ObservationIgnored private var _cdp: CDPSession?
    @ObservationIgnored private var lastAudioStart: Date?
    @ObservationIgnored private var audioWatch: Task<Void, Never>?
    /// One more each time the tab's page is another (a load, an address of its
    /// own made by the page): an answer about the page before is no answer.
    @ObservationIgnored private var pageGeneration = 0
    @ObservationIgnored private var readerCheck: Task<Void, Never>?
    /// Hide Distracting Items (HiddenItems): the script the tab's browser should have, what it was last
    /// given, and the change on its way.
    @ObservationIgnored var hiddenItemsWanted: HiddenItemsScript?
    @ObservationIgnored var hiddenItemsTold: HiddenItemsTold?
    @ObservationIgnored var hiddenItemsWork: Task<Void, Never>?
    /// Dialogs, network details and recorded steps while agents use this tab.
    @ObservationIgnored lazy var instruments = AgentInstruments(tab: self)

    var cdp: CDPSession {
        if let existing = _cdp { return existing }
        let session = CDPSession(tab: self)
        _cdp = session
        return session
    }

    var isPrivate: Bool { profileKind == .privateBrowsing }
    /// There is a page (or the try at one) to act on: not a new, empty tab.
    var hasPage: Bool { !url.isEmpty && url != "about:blank" }
    /// The page is one whose source can be shown: something fetched or read from disk.
    var hasSource: Bool {
        guard loadFailure == nil, let scheme = URLComponents(string: url)?.scheme?.lowercased() else { return false }
        return ["http", "https", "file"].contains(scheme)
    }
    var host_: String { Site.host(of: url) }
    /// The site that answers for the windows this tab's page opens: the page
    /// that is there, not an address still on its way.
    var popupSite: String {
        let shown = webView?.committedURL ?? ""
        return Site.host(of: shown.isEmpty ? url : shown)
    }
    var displayTitle: String {
        // A page that didn't load has no title of its own (the engine's
        // stand-in page calls itself "Privacy error" and the like).
        if loadFailure != nil, !url.isEmpty { return URLInput.display(url) }
        if !title.isEmpty { return title }
        if url.isEmpty || url == "about:blank" { return "New Tab" }
        return URLInput.display(url)
    }

    init(url: String, title: String = "", isPinned: Bool = false, profile: WinkProfile,
         profileKind: TabProfileKind = .standard, id: UUID = UUID()) {
        self.id = id
        let shown = URLInput.withoutCredentials(url)
        self.url = shown
        self.addressToLoad = shown == url ? nil : url
        self.title = title
        self.isPinned = isPinned
        self.profile = profile
        self.profileKind = profileKind
        super.init()
    }

    // MARK: - Engine view lifecycle

    /// Returns the live Chromium view, creating (or waking) it if needed. `wake`: NO for a view that only moves
    /// along (to another window, behind), and stays asleep.
    @discardableResult
    func ensureWebView(frame: NSRect, wake shouldWake: Bool = true) -> WinkWebView {
        if let webView {
            if shouldWake, isAsleep || sleepAsked { wake() }
            return webView
        }
        let view: WinkWebView
        if let saved = savedHistory, addressToLoad == nil, !schemeAssumed, saved.current.url == url {
            view = WinkWebView(frame: frame, profile: profile, history: saved.entries, current: saved.index)
        } else if comingBack, addressToLoad == nil, !schemeAssumed, !url.isEmpty {
            // Its one page (KeptHistory keeps no list of one), come back to as a longer list's is.
            let only = WinkHistoryEntry()
            only.url = askedURL
            only.title = title
            view = WinkWebView(frame: frame, profile: profile, history: [only], current: 0)
        } else {
            savedHistory = nil  // (another page was asked for meanwhile: the list was for one no longer there)
            view = WinkWebView(frame: frame, profile: profile, initialURL: url.isEmpty ? nil : askedURL)
        }
        addressToLoad = nil
        comingBack = false
        attach(view)
        return view
    }

    /// The tab's Back and Forward list as it can be kept (KeptHistory); nil when there's nothing to go back or
    /// forward to.
    var keptHistory: KeptHistory? {
        guard let webView, !webView.restoringHistory else { return savedHistory }
        return KeptHistory.of(webView.historyEntries)
    }

    /// Clear Browsing Data and Forget This Site: the pages of the tab's Back and Forward list that `goes` names
    /// leave it. The engine can't take one page out of a tab's own list, so a view that has any such page loses
    /// every page but the one it is on.
    func forgetHistory(where goes: (KeptHistory.Page) -> Bool) {
        savedHistory = savedHistory?.without(goes)
        guard let webView else { return }
        let behindOrAhead = webView.historyEntries.filter { !$0.isCurrent }
        if behindOrAhead.contains(where: { goes(.init(url: $0.url, title: $0.title, visited: $0.visited)) }) {
            webView.forgetHistory()
        }
    }

    /// Adopts a view created by the engine for a popup (keeps window.opener).
    func adoptPopupView(_ view: WinkWebView) {
        attach(view)
    }

    private func attach(_ view: WinkWebView) {
        view.delegate = self
        view.isPrivateBrowsing = isPrivate
        view.isAudioMuted = isAudioMuted
        webView = view
        isAsleep = false
        hasCrashed = false
        endedInTaskManager = false
        // What is hidden of its pages, before its first one comes (its browser starts with the view, before this).
        HiddenItems.shared.apply(to: self)
    }

    // MARK: - Reader

    private static func withoutFragment(_ address: String) -> Substring {
        address.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
    }

    /// The page on screen is no longer the one asked about: what was found
    /// about it goes, and a question still out about it comes to nothing.
    private func forgetPage() {
        pageGeneration += 1
        Listening.shared.pageGone(self)  // (what was being read of it went with it)
        readerCheck?.cancel()
        readerCheck = nil
        if readerAvailable { readerAvailable = false }
    }

    /// Whether the page reads as an article, asked in Wink's own world of it
    /// (see ReaderScripts): soon after it is in, and once more a moment later
    /// for a page that builds itself. Only the user's own pages, fetched over the web.
    private func checkReadable() {
        guard webView != nil, !readerAvailable, readerCheck == nil, loadFailure == nil, !hasCrashed,
              agentOwnerID == nil, !DebugDriver.isAgentHeadless,
              ["http", "https"].contains(URLComponents(string: url)?.scheme?.lowercased() ?? "") else { return }
        let generation = pageGeneration
        readerCheck = Task { [weak self] in
            for delay in [0.25, 1.75] {
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled, self.pageGeneration == generation, self.webView != nil,
                      !self.isClosing, !self.readerAvailable else { return }
                let value = try? await self.cdp.evaluateIsolated(ReaderScripts.readerable, timeout: 5)
                guard !Task.isCancelled, self.pageGeneration == generation else { return }
                if value as? Bool == true {
                    self.readerAvailable = true
                    break
                }
            }
            if let self, self.pageGeneration == generation { self.readerCheck = nil }
        }
    }

    /// Reader for the page on screen: its article, read from the page in
    /// Wink's own world of it, shown over the page. False when the page has
    /// no article to show (or went elsewhere while it was read).
    func openReader() async -> Bool {
        if reader != nil { return true }
        guard let webView, loadFailure == nil, !hasCrashed, !isClosing, !closeRequested else { return false }
        let generation = pageGeneration
        let source = url
        let value = try? await cdp.evaluateIsolated(ReaderScripts.extract, timeout: 10)
        guard reader == nil else { return true }
        guard pageGeneration == generation, self.webView === webView, !isClosing, !closeRequested,
              let article = ReaderArticle(value) else { return false }
        Listening.shared.pageGone(self)  // (the page under Reader was being read)
        reader = ReaderPage(article: article, sourceURL: source, tab: self, frame: webView.frame)
        refreshZoom()
        host?.tabReaderChanged(self)
        return true
    }

    /// Reader goes, and the page shows again as it was.
    func closeReader() {
        guard let reader else { return }
        Listening.shared.pageGone(self)  // (Reader's page, or the page under it, was being read)
        // Keys in Reader go back to the page (out of Reader first: a view
        // hidden with the keys hands them to the next one along).
        let window = reader.view.window
        let hadKeys = (window?.firstResponder as? NSView).map { $0 === reader.view || $0.isDescendant(of: reader.view) } ?? false
        if hadKeys { window?.makeFirstResponder(nil) }
        self.reader = nil
        reader.close()
        refreshZoom()
        if findMatches > 0 { findMatches = 0; findActiveMatch = 0 }
        host?.tabReaderChanged(self)
        if hadKeys, !isClosing, !closeRequested { webView?.focusContent() }
    }

    /// Frees the memory its page takes while the tab is behind (TabSleeper); the tab remains in the UI. The page's
    /// process is ended and the tab keeps its view, and with it its history whole (Back, Forward, each page's own
    /// state, where the page was scrolled to), as Chrome's memory saver does; the page loads again when the tab is
    /// shown. Where that can't be (the process also holds another tab's page or frames, or a worker another tab may
    /// use, or doesn't answer), the view goes instead if the tab has no pages behind or ahead, and comes back with its
    /// address; a tab with some stays awake, and is tried again later, rather than keep only their addresses
    /// (KeptHistory: what a view that goes keeps of them). `evenWithoutView`: the view goes all the same.
    func sleep(evenWithoutView: Bool = false) {
        guard let webView, !isClosing, !isAsleep, !sleepAsked else { return }
        sleepRequest += 1
        let request = sleepRequest
        sleepAsked = true
        Task { @MainActor [weak self] in
            // Where the page is scrolled to, to be put back when it loads again (which starts it at the top). Not
            // waited on long: a page that doesn't answer won't say which tabs its process holds either.
            let state = (try? await self?.cdp.evaluateAgent("__wink.restState()", timeout: 2)) as? String
            // (Not if it was woken meanwhile, or closed, or given another view.)
            guard let self, self.sleepRequest == request, self.webView === webView, !self.isClosing else { return }
            let at = state?.split(separator: " ").compactMap { Int($0) } ?? []
            let page = self.url
            webView.sleepKeepingHistory { [weak self] slept in
                MainActor.assumeIsolated {
                    guard let self, self.sleepRequest == request, self.webView === webView, !self.isClosing else { return }
                    self.sleepAsked = false
                    if slept {
                        self.closeReader()
                        self.forgetPage()
                        PageTranslator.reset(self)
                        self.isAsleep = true
                        self.isLoading = false
                        self.stopAudio()
                        self._cdp?.reset()
                    } else if self.isLoading {
                        return  // (a page is coming in it meanwhile: it's busy, and the sleeper tries another time)
                    } else if evenWithoutView || !(self.canGoBack || self.canGoForward) {
                        self.sleepWithoutView()
                    } else {
                        self.sleepPostponedUntil = Date().addingTimeInterval(TabSleeper.postponement)
                        return
                    }
                    if at.count >= 2, let spot = PageScroll(url: page, x: at[0], y: at[1]).worthKeeping {
                        self.scrollToRestore = spot
                        self.lastScroll = spot
                    }
                }
            }
        }
    }

    /// The page that slept is back: where it was scrolled to as well, unless it has been moved meanwhile. Again a
    /// moment later, for a page that grows as it loads.
    private func restoreScroll(_ saved: PageScroll) {
        let generation = pageGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            let script = { (from: Int) in "__wink.scrollBack(\(saved.x), \(saved.y), \(from))" }
            guard let first = (try? await self.cdp.evaluateAgent(script(0), timeout: 3)) as? NSNumber else { return }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard self.pageGeneration == generation, self.url == saved.url, first.intValue < saved.y else { return }
            _ = try? await self.cdp.evaluateAgent(script(first.intValue), timeout: 3)
        }
    }

    /// Where the page was scrolled to, for the session and a closed tab (`lastScroll`): nil at the top, and for
    /// another page than the one the tab is on.
    var keptScroll: PageScroll? {
        lastScroll.flatMap { $0.url == url ? $0.worthKeeping : nil }
    }

    /// Reads where the page is scrolled to (`lastScroll`), for when it loads again: after Wink starts again, in the
    /// tab reopened, in a duplicate. It's the engine's own measure of the page (DevTools' layout metrics): nothing
    /// runs in the page, and nothing is added to it. Waited on `timeout` at most: a page stuck in a script keeps
    /// what was read before. A closed tab's answer goes to the tab kept for reopening, should it come after the close.
    func noteScroll(timeout: TimeInterval = 1) async {
        guard webView?.hasBrowser == true, !isAsleep, hasPage else { return }
        let page = url
        let metrics: [String: Any]? = await withCheckedContinuation { continuation in
            let first = FirstAnswer(continuation)
            Task { @MainActor [weak self] in
                first.give(try? await self?.cdp.send("Page.getLayoutMetrics", timeout: timeout))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { first.give(nil) }
        }
        guard url == page, let layout = metrics?["cssLayoutViewport"] as? [String: Any],
              let x = layout["pageX"] as? NSNumber, let y = layout["pageY"] as? NSNumber else { return }
        let spot = PageScroll(url: page, x: Int(x.doubleValue.rounded()), y: Int(y.doubleValue.rounded()))
        guard spot != lastScroll else { return }
        lastScroll = spot
        if isClosing || closeRequested {
            RecentlyClosed.shared.scrolled(closedTab: id, to: spot)
        } else {
            SessionStore.shared.scheduleSave()
        }
    }

    /// Puts the page where `spot` says once it has loaded: now, if it already has (unless it has been scrolled
    /// meanwhile, or is another page). Loaded: its main frame has, since it last started or changed its address.
    func scrollWhenLoaded(_ spot: PageScroll) {
        if webView != nil, loadedGeneration == pageGeneration {
            if spot.url == url, loadFailure == nil { restoreScroll(spot) }
        } else {
            scrollToRestore = spot
        }
    }

    /// The page loads again in the sleeping tab, from its history; or a sleep on its way is called off.
    private func wake() {
        sleepRequest += 1
        sleepAsked = false
        if isAsleep { isAsleep = false }
        webView?.wake()
    }

    /// Discards the Chromium view to free memory: the tab keeps only its address.
    private func sleepWithoutView() {
        guard let webView, !isClosing else { return }
        savedHistory = keptHistory  // (built again when it wakes)
        comingBack = true
        closeReader()
        forgetPage()
        PageTranslator.reset(self)
        sleeping = true
        self.webView = nil
        isAsleep = true
        isLoading = false
        stopAudio()
        _cdp?.reset()
        webView.delegate = nil
        webView.closeBrowserForce(true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { webView.removeFromSuperview() }
        sleeping = false
    }

    /// Starts closing the tab; the host removes it in `tabWillClose`.
    func close() {
        guard !isClosing else { return }
        closeRequested = true
        Listening.shared.pageGone(self)
        closeReader()
        if let webView {
            Task { await noteScroll() }  // (for the tab reopened: its page answers before it goes)
            webView.closeBrowserForce(false)
        } else {
            isClosing = true
            PageTranslator.reset(self)
            host?.tabWillClose(self)
        }
    }

    /// `schemeAssumed`: the address is a name typed without "https://", which
    /// Wink put in front (URLInput.Resolved).
    func load(_ urlString: String, schemeAssumed: Bool = false) {
        closeReader()
        url = URLInput.withoutCredentials(urlString)
        addressToLoad = url == urlString ? nil : urlString
        self.schemeAssumed = schemeAssumed
        loadFailure = nil
        certificateError = nil
        if let webView {
            if isAsleep || sleepAsked {  // (another page in a sleeping tab: it's awake, and that page is what loads)
                sleepRequest += 1
                sleepAsked = false
                isAsleep = false
            }
            webView.loadURL(askedURL)
            addressToLoad = nil
        }
    }

    /// What the engine is asked for. A name typed without a scheme goes to it
    /// as plain http: Wink's engine layer then tries HTTPS first and loads the
    /// address as written only where the site has no HTTPS (HTTPS upgrades,
    /// docs/PRIVACY.md). Asked for as https, a site without it would only fail.
    /// With those upgrades switched off in Settings, a typed name stays https.
    /// (With a name and password, when the address given had them.)
    private var askedURL: String {
        let address = addressToLoad ?? url
        guard schemeAssumed, WinkContentBlocker.httpsUpgradesEnabled,
              address.lowercased().hasPrefix("https://") else { return address }
        return "http://" + address.dropFirst("https://".count)
    }

    func reload() {
        if webView != nil, isAsleep || sleepAsked {
            let wasAsleep = isAsleep
            wake()  // (a page asleep loads again, as it was)
            if !wasAsleep { webView?.reload() }  // (a sleep on its way is called off, and the page reloads as asked)
            return
        }
        if hasCrashed || webView == nil {
            hasCrashed = false
            endedInTaskManager = false
            webView?.loadURL(url)
        } else {
            webView?.reload()  // (a page that came from a form asks first: `tabWantsToSendFormAgain`)
        }
    }

    /// Loads the page again, sending the form it came from again: the user said so.
    func sendFormAgain() {
        guard let webView, !hasCrashed else { reload(); return }
        webView.sendFormAgain()
    }

    // MARK: - Sound

    /// Chromium heard this page start making sound. It never says when the
    /// sound stops, so a watch asks the page every two seconds whether a
    /// <video> or <audio> is still playing aloud. Sound the page's own elements
    /// don't explain (Web Audio, a player in another site's frame) keeps the
    /// speaker until Chromium has said nothing new for 20 seconds.
    func webViewDidStartPlayingAudio(_ webView: WinkWebView) {
        lastAudioStart = Date()
        if !isPlayingAudio { isPlayingAudio = true }
        guard audioWatch == nil else { return }
        audioWatch = Task { @MainActor [weak self] in
            var heardPlayer = false
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                guard self.webView != nil, !self.isClosing else { self.stopAudio(); return }
                let playing = (try? await self.cdp.evaluateAgent(Self.audioProbe, timeout: 5)) as? Bool
                if Task.isCancelled { return }
                if playing == true { heardPlayer = true; continue }
                let quiet = Date().timeIntervalSince(self.lastAudioStart ?? .distantPast)
                if heardPlayer || quiet > 20 { self.stopAudio(); return }
            }
        }
    }

    private func stopAudio() {
        audioWatch?.cancel()
        audioWatch = nil
        if isPlayingAudio { isPlayingAudio = false }
    }

    /// Whether a <video> or <audio> on the page (or a same-site frame) is playing aloud.
    private static let audioProbe = """
    (() => {
      const aloud = (m) => !m.paused && !m.ended && !m.muted && m.volume > 0;
      const scan = (doc, depth) => {
        for (const m of doc.querySelectorAll('video,audio')) if (aloud(m)) return true;
        if (depth >= 3) return false;
        for (const f of doc.querySelectorAll('iframe,frame')) {
          let inner = null;
          try { inner = f.contentDocument; } catch (e) {}
          if (inner && scan(inner, depth + 1)) return true;
        }
        return false;
      };
      return scan(document, 0);
    })()
    """

    // MARK: - Waiting (used by agent tools)

    /// Calls back once the current navigation finishes (or immediately if idle).
    func waitForLoad(timeout: TimeInterval = 30, _ completion: @escaping (Bool) -> Void) {
        if !isLoading && webView?.hasBrowser == true { completion(true); return }
        if hasWaitingCard { completion(false); return }  // (the user's answer first)
        var done = false
        let finish: (Bool) -> Void = { ok in
            guard !done else { return }
            done = true
            completion(ok)
        }
        loadWaiters.append(finish)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finish(false) }
    }

    func whenBrowserReady(_ block: @escaping () -> Void) {
        if webView?.hasBrowser == true { block() } else { browserWaiters.append(block) }
    }

    // MARK: - WinkWebViewDelegate

    func webViewDidCreateBrowser(_ webView: WinkWebView) {
        let waiters = browserWaiters
        browserWaiters.removeAll()
        waiters.forEach { $0() }
        HiddenItems.shared.apply(to: self)  // (a new browser knows nothing of what is hidden)
    }

    func webView(_ webView: WinkWebView, didChangeURL url: String) {
        // The plain address the engine was handed, before a page has come of
        // it: the bar keeps what was typed, as https, until one has.
        if schemeAssumed, url != webView.committedURL, url.lowercased().hasPrefix("http://"),
           Site.host(of: url) == Site.host(of: self.url) { return }
        let url = URLInput.withoutCredentials(url)  // (the engine keeps them for its page; see `addressToLoad`)
        let anotherPage = Self.withoutFragment(url) != Self.withoutFragment(self.url)
        self.url = url
        if anotherPage {
            // (A page that changes its own address, as one-page sites do, is
            // another article; a load starting says so again, and checks later.)
            closeReader()
            forgetPage()
            checkReadable()
        }
        updateCertificateProblem(webView)
        SiteZoom.resetIfForgotten(self)  // (a site whose zoom was forgotten, before Wink quit)
        PageZoom.settle(self)  // (Settings' page zoom, changed since Wink started)
        refreshZoom()  // (another site's page has that site's zoom)
        host?.tabDidNavigate(self)
    }

    private func updateCertificateProblem(_ webView: WinkWebView) {
        let problem = webView.pageHasCertificateErrors
        if problem != hasCertificateProblem { hasCertificateProblem = problem }
    }

    func webView(_ webView: WinkWebView, didChangeTitle title: String) {
        guard title != self.title else { return }
        self.title = title
        // (A page that didn't load has the engine's error page for a title: not one to keep. Nor is Translate
        // Page's, of the page's own.)
        let translated = translatedTitle != nil && translatedTitle == title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !isPrivate && agentOwnerID == nil && loadFailure == nil && !translated { HistoryStore.shared.updateTitle(title, for: url) }
        // The window is named after its page (the Window menu, Mission
        // Control), and the session remembers the name.
        host?.tabDidNavigate(self)
    }

    func webView(_ webView: WinkWebView, didChangeFaviconURLs urls: [String]) {
        guard let best = urls.first, best != faviconURL else { return }
        faviconURL = best
        let host = Site.host(of: url)
        webView.downloadImage(atURL: best, isFavicon: true, maxPixelSize: 64) { [weak self] image in
            guard let self, let image else { return }
            self.favicon = image
            // (Kept on disk only for the pages that become history: never a
            // private tab's, nor an agent's.)
            if !self.isPrivate, self.profileKind == .standard, self.agentOwnerID == nil {
                FaviconCache.shared.store(image, for: host)
            }
        }
    }

    func webView(_ webView: WinkWebView, didChangeLoading isLoading: Bool, canGoBack: Bool, canGoForward: Bool) {
        self.isLoading = isLoading
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        if !isLoading {
            progress = 1
            lastLoadFinished = Date()
            refreshZoom()
            finishLoadWaiters(true)
        }
    }

    private func finishLoadWaiters(_ loaded: Bool) {
        let waiters = loadWaiters
        loadWaiters.removeAll()
        waiters.forEach { $0(loaded) }
    }

    func webView(_ webView: WinkWebView, didChangeProgress progress: Double) {
        self.progress = progress
    }

    func webView(_ webView: WinkWebView, willLoadMainFrameURL url: String) {
        HiddenItems.shared.prepare(self, goingTo: url)
    }

    func webViewDidStartMainFrameLoad(_ webView: WinkWebView) {
        if savedHistory != nil, !webView.restoringHistory { savedHistory = nil }  // (the view keeps the list now)
        if isAsleep || sleepAsked {  // (a page coming in a tab that sleeps, or was about to: it's awake)
            sleepRequest += 1
            sleepAsked = false
            isAsleep = false
        }
        stopAudio()  // a new page starts silent
        HiddenItems.shared.settle(self, at: webView.committedURL)
        host?.tabStartedAnotherPage(self)
        refreshZoom()
        if schemeAssumed {
            // A page has come: from here the bar says where it really came from.
            schemeAssumed = false
            let shown = URLInput.withoutCredentials(webView.committedURL)
            if !shown.isEmpty, shown != url {
                url = shown
                host?.tabDidNavigate(self)
            }
        }
        loadFailure = nil
        certificateError = nil
        hasCrashed = false
        endedInTaskManager = false
        hasAskedForAnotherApp = false
        pageDialogsShown = 0
        webView.silencesJavaScriptDialogs = false  // another page: it may speak
        if !blockedPopups.isEmpty { blockedPopups = [] }
        updateCertificateProblem(webView)
        blockedCount = 0
        webView.resetBlockedRequestCount()
        _cdp?.invalidateIsolatedWorld()
        closeReader()
        forgetPage()
        PageTranslator.reset(self)  // (another document)
        if favicon == nil || Site.host(of: url) != Site.host(of: faviconURL ?? "") {
            favicon = FaviconCache.shared.image(for: Site.host(of: url))
        }
    }

    func webView(_ webView: WinkWebView, didFinishMainFrameLoadWithStatus httpStatus: Int, newVisit: Bool) {
        updateCertificateProblem(webView)
        loadedGeneration = pageGeneration
        // (The first page in after a sleep, a relaunch, a reopen, in a duplicate: the one it was, if it's that.)
        if let saved = scrollToRestore {
            scrollToRestore = nil
            if saved.url == url, loadFailure == nil { restoreScroll(saved) }
        }
        // Only the user's own browsing becomes history — never private or agent
        // tabs, and never a page that didn't load (the engine's error page
        // finishes loading too). A page come back to, or loaded again, was
        // visited once: Back, Forward and Reload add nothing.
        if newVisit, !isPrivate, profileKind == .standard, agentOwnerID == nil, loadFailure == nil {
            HistoryStore.shared.recordVisit(url: url, title: title)
            PrivacyReport.shared.visited(self)  // (the site visited, for the Privacy Report)
        }
        ReadingList.shared.pageLoaded(in: self)  // (a page of the Reading List with no copy yet gets one)
        checkReadable()
        PageTranslator.check(self)  // (whether it's in a language you read)
    }

    func webView(_ webView: WinkWebView, didFailLoadWithError errorCode: Int, description: String, url: String,
                 httpStatus: Int) {
        // A refused certificate comes with the certificate itself, for the warning.
        if (-219 ... -200).contains(errorCode), let error = webView.lastCertificateError,
           error.host == Site.host(of: url) {
            certificateError = error
        } else {
            certificateError = nil
        }
        // (An error and no page: "HTTP 404" says more, to an agent too, than the engine's name for that.)
        loadFailure = LoadFailure(code: errorCode, description: httpStatus > 0 ? "HTTP \(httpStatus)" : description,
                                  url: URLInput.withoutCredentials(url), status: httpStatus,
                                  fromForm: webView.pageCameFromForm)
        // The page that didn't load is the tab's page now (Back leaves it), and the address bar says which, as for
        // one that did: not the page before, which a link, Back or Forward left. (The engine only says where a page
        // is when one loads. A name typed without https:// keeps the address as typed: see `didChangeURL`.)
        if !schemeAssumed, !url.isEmpty, webView.committedURL == url, url != self.url {
            self.webView(webView, didChangeURL: url)
        }
    }

    func webViewWantsToSendFormAgain(_ webView: WinkWebView) {
        host?.tabWantsToSendFormAgain(self)
    }

    func webView(_ webView: WinkWebView, didChangeStatusText text: String) {
        statusText = text
    }

    func webView(_ webView: WinkWebView, didChangeFullscreen fullscreen: Bool) {
        host?.tab(self, didRequestFullscreen: fullscreen)
    }

    func webView(_ webView: WinkWebView, didLogConsoleMessage message: String, level: WinkConsoleLevel,
                 source: String, line: Int) {
        console.append(ConsoleEntry(level: level, message: message, source: source, line: line, timestamp: Date()))
    }

    func webView(_ webView: WinkWebView, createWebViewForPopupWithURL url: String,
                 disposition: WinkOpenDisposition, userGesture: Bool) -> WinkWebView? {
        // A window no click asked for is held back, and the address bar says
        // so, unless the user has let this site (the page's, whatever frame
        // in it asks) open them.
        if !userGesture, !PopupBlocking.allows(popupSite, isPrivate: isPrivate) {
            let address = url == "about:blank" ? "" : url
            if !blockedPopups.contains(address), blockedPopups.count < PopupBlocking.remembered {
                blockedPopups.append(address)
            }
            return nil
        }
        return host?.tab(self, createPopupFor: url, disposition: disposition)
    }

    func webView(_ webView: WinkWebView, openURL url: String, disposition: WinkOpenDisposition) {
        host?.tab(self, open: url, disposition: disposition)
    }

    /// A link to another app. What a page does by itself, or at a click,
    /// leaves the page as it is whether or not the link gets anywhere. An
    /// address the browser was given that leads nowhere on this Mac is a page
    /// that didn't load, and the engine shows it as one.
    func webView(_ webView: WinkWebView, takesAppLink link: String, origin: WinkAppLinkOrigin) -> Bool {
        // (A private headless Wink has nobody to ask, and opens nothing on the Mac it runs on.)
        guard let host, !isClosing, !DebugDriver.isAgentHeadless,
              host.tab(self, canOpenInAnotherApp: link) else { return origin != .address }
        let asker = url
        // The address led to another app, not to a page (as one can lead to a
        // file): the tab goes on showing the page it had.
        let shown = URLInput.withoutCredentials(webView.committedURL)
        if origin == .address, !shown.isEmpty, shown != "about:blank", url != shown {
            url = shown
            host.tabDidNavigate(self)
        }
        // Later, not inside the engine's own step: the user may be asked.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isClosing else { return }
            self.host?.tab(self, openInAnotherApp: link, origin: origin, askedBy: asker)
        }
        return true
    }

    func webViewWillClose(_ webView: WinkWebView) {
        guard webView === self.webView, !sleeping else { return }
        isClosing = true
        closeReader()
        stopAudio()
        PageTranslator.reset(self)
        host?.tabWillClose(self)
    }

    func webViewDidClose(_ webView: WinkWebView) {
        webView.removeFromSuperview()
        if webView === self.webView { self.webView = nil }
    }

    func webView(_ webView: WinkWebView, renderProcessDidTerminateWithStatus status: Int) {
        // (Killed, a moment after a process was ended there: TS_PROCESS_WAS_KILLED.)
        endedInTaskManager = status == 1 && TaskManager.model.endedJustNow
        hasCrashed = true
        isLoading = false
        stopAudio()
        closeReader()
        forgetPage()
        PageTranslator.reset(self)
    }

    func webView(_ webView: WinkWebView, didFindMatches count: Int, activeMatch: Int, finalUpdate: Bool) {
        findMatches = count
        findActiveMatch = activeMatch
    }

    func webView(_ webView: WinkWebView, didBlockRequestsTotal totalBlocked: Int, lastHost host: String,
                 blocked: [String: [String: NSNumber]]) {
        blockedCount = totalBlocked
        lastBlockedHost = host
        // (Each refusal once: the engine tells of several at a time.)
        PrivacyStats.shared.recordBlocked(blocked.values.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.intValue } })
        PrivacyReport.shared.blocked(blocked, in: self)
    }

    func webView(_ webView: WinkWebView, requestPermissions kinds: WinkPermissionKinds, origin: String,
                 decision: @escaping (Bool) -> Void) {
        // (A private headless Wink has nobody to ask: what a page asks to use is refused, where a card
        // nobody answers would leave it waiting.)
        guard let host, !DebugDriver.isAgentHeadless else { decision(false); return }
        host.tab(self, requestPermissions: kinds, origin: origin, decision: decision)
    }

    func webView(_ webView: WinkWebView, destinationForDownload download: WinkDownloadInfo,
                 completion: @escaping (String?) -> Void) {
        // (An agent's download is never asked about: nobody is there to answer for it.)
        DownloadManager.shared.destination(for: download, from: webView, mayAsk: agentOwnerID == nil && !agentActive,
                                           answer: completion)
        // The address turned out to be a file, not a page. The tab goes on
        // showing the page it had; a tab that never had one has nothing to show.
        let shown = URLInput.withoutCredentials(webView.committedURL)
        if shown.isEmpty || shown == "about:blank" {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isClosing else { return }
                self.host?.tabHasNothingToShow(self)
            }
        } else if url != shown {
            url = shown
        }
    }

    func webView(_ webView: WinkWebView, perform action: WinkContextAction, info: WinkContextMenuInfo) {
        host?.tab(self, contextAction: action, info: info)
    }

    /// A server (or a proxy) wants a name and a password. The user is asked in
    /// the window; a private headless Wink has nobody to ask, so the request
    /// goes unanswered and the server's own "not authorized" page shows.
    func webView(_ webView: WinkWebView, authChallenge challenge: WinkAuthChallenge,
                 completion: @escaping (String?, String?) -> Void) {
        guard let host, !DebugDriver.isAgentHeadless, !isClosing else { completion(nil, nil); return }
        host.tab(self, authChallenge: challenge, completion: completion)
    }

    func webView(_ webView: WinkWebView, mediaAccessChangedVideo video: Bool, audio: Bool) {
        isCapturingMedia = video || audio
    }

    /// A page's own dialog (see PageDialog). An agent at work in the tab
    /// answers it itself (handle_dialog); otherwise the user is asked, in a
    /// card that belongs to this tab.
    func webView(_ webView: WinkWebView, javaScriptDialogOpened type: String, message: String, defaultPrompt: String,
                 origin: String) {
        let session = AgentHub.shared.session(withID: agentSessionID ?? agentOwnerID)
        if session != nil || webView.agentHandlesDialogs {
            agentKnowsDialog = true
            instruments.dialogOpened(type: type, message: message, defaultPrompt: defaultPrompt)
        }
        // (Paused, or gone: the page isn't left waiting for an agent that won't come.)
        if let session, !session.isPaused, !session.isStopped { return }
        // A private headless Wink has nobody to ask: the page gets its "OK".
        guard let host, !DebugDriver.isAgentHeadless else {
            DispatchQueue.main.async { [weak self] in self?.answerPageDialog(true, text: defaultPrompt) }
            return
        }
        host.tab(self, asks: PageDialog(type: type, message: message, defaultText: defaultPrompt, origin: origin))
    }

    /// The answer to the page's question: OK or Cancel, Leave or Stay, and
    /// for a prompt the line that was typed.
    func answerPageDialog(_ accept: Bool, text: String? = nil) {
        _ = webView?.answerJavaScriptDialog(accept, text: accept ? text : nil)
        if agentKnowsDialog {
            agentKnowsDialog = false
            instruments.dialogHandled()
        }
    }

    func webViewJavaScriptDialogClosed(_ webView: WinkWebView) {
        if agentKnowsDialog {
            agentKnowsDialog = false
            instruments.dialogClosed()
        }
        host?.tabPageDialogClosed(self)
    }

    func webView(_ webView: WinkWebView, didReceiveDevToolsEvent method: String, params paramsJSON: Data) {
        _cdp?.handleEvent(method: method, params: paramsJSON)
    }
}

/// A continuation resumed by the first answer only; any later one comes to nothing. Main thread only.
private final class FirstAnswer<Value>: @unchecked Sendable {
    private var continuation: CheckedContinuation<Value, Never>?
    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }
    func give(_ value: Value) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}
