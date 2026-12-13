import AppKit
import WinkEngine

/// The times Clear Browsing Data offers, as Safari does.
enum ClearRange: String, CaseIterable {
    case hour, today, yesterday, all

    var title: String {
        switch self {
        case .hour: return "the last hour"
        case .today: return "today"
        case .yesterday: return "today and yesterday"
        case .all: return "all history"
        }
    }

    /// Where the time starts (nil: all of it).
    func start(now: Date = Date(), calendar: Calendar = .current) -> Date? {
        switch self {
        case .hour: return now.addingTimeInterval(-3600)
        case .today: return calendar.startOfDay(for: now)
        case .yesterday: return calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now))
        case .all: return nil
        }
    }
}

@MainActor
enum PrivacyActions {
    /// History › Clear Browsing Data…: asks for a time, then clears it.
    static func clearBrowsingData() {
        let (alert, choice) = clearQuestion()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        clear(ClearRange.allCases[max(0, choice.indexOfSelectedItem)])
    }

    /// The question, with its choice of time: the one chosen last, or the last hour.
    static func clearQuestion() -> (NSAlert, NSPopUpButton) {
        let alert = NSAlert()
        alert.messageText = "Clear browsing data?"
        alert.informativeText = "Deletes the history of that time, the cookies set during it, the data of the sites you used then, "
            + "and the cache. Clearing all history signs you out of every site."
        alert.addButton(withTitle: "Clear")
        alert.addButton(withTitle: "Cancel")
        let choice = NSPopUpButton(frame: .zero, pullsDown: false)
        choice.addItems(withTitles: ClearRange.allCases.map(\.title))
        choice.selectItem(at: ClearRange.allCases.firstIndex(of: lastRange) ?? 0)
        let row = NSStackView(views: [NSTextField(labelWithString: "Clear:"), choice])
        row.orientation = .horizontal
        row.spacing = 6
        row.setFrameSize(row.fittingSize)
        alert.accessoryView = row
        return (alert, choice)
    }

    private static let rangeKey = "clearBrowsingDataRange"

    /// The time chosen last in the question (the last hour, at first).
    static var lastRange: ClearRange {
        UserDefaults.standard.string(forKey: rangeKey).flatMap(ClearRange.init(rawValue:)) ?? .hour
    }

    /// Clears the time chosen, and keeps the choice for next time.
    static func clear(_ range: ClearRange) {
        UserDefaults.standard.set(range.rawValue, forKey: rangeKey)
        if let start = range.start() { clearNow(since: start) } else { clearNow() }
    }

    /// Clear Browsing Data for a time, as Chrome clears one: the pages last
    /// visited in it; the cookies set in it (a cookie from before that a site
    /// set again unchanged stays, so does a sign-in kept that way); the
    /// storage of every other kind of the sites used in it; the zoom set and Chromium's records of sites used in it;
    /// the tabs closed in it; the icons of sites nothing else is left of. The
    /// caches go whole: they can't be cleared by time, and cost only a
    /// download. So do sign-ins typed into a page's card and certificates
    /// accepted by hand, which last only until Wink quits anyway.
    static func clearNow(since start: Date) {
        let pages = HistoryStore.shared.deleteVisits(since: start)
        let hosts = Set(pages.map { Site.host(of: $0) }.filter { !$0.isEmpty })
        let gone = hosts.subtracting(HistoryStore.shared.knownHosts(among: hosts))
        let origins = Set(pages.compactMap(webOrigin)).sorted()
        WinkProfile.default.deleteCookiesCreated(since: start) { _ in }
        WinkProfile.default.clearBrowsingData([.cache, .httpAuth, .connections, .certificateExceptions]) {}
        RecentlyClosed.shared.forget(since: start)
        SearchSuggestions.shared.forget()  // (the engine's answers kept in memory: what was typed)
        DownloadManager.shared.clearFinished { $0.started >= start }  // (the list; the files stay)
        forgetTabHistory { ($0.visited ?? .distantFuture) >= start }  // (a page with no time known goes too)
        FaviconCache.shared.forget { gone.contains($0) }
        SiteZoom.forget(since: start)
        HiddenItems.shared.forget(since: start)  // (the pages where something was hidden in that time show it again)
        SiteEngagement.forget(since: start)
        PrivacyReport.shared.forget(since: start)  // (the sites used in that time)
        askProfile([("Network.clearBrowserCache", [:])] + origins.map {
            ("Storage.clearDataForOrigin", ["origin": $0, "storageTypes": storageButCookies])
        })
    }

    /// Every kind of storage a site keeps but cookies, as DevTools names them.
    static let storageButCookies = "file_systems,indexeddb,local_storage,shader_cache,service_workers,cache_storage,"
        + "interest_groups,shared_storage,storage_buckets"

    /// A web page's origin, nil for any other address.
    private static func webOrigin(_ url: String) -> String? {
        guard let scheme = URLComponents(string: url)?.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        return originOf(url)
    }

    /// The clearing itself, without the question. Sign-ins and certificates
    /// accepted by hand go too, and open connections close so neither lives on in one.
    static func clearNow() {
        WinkProfile.default.clearBrowsingData(.all) {}
        SiteZoom.forget()  // (the profile keeps each zoomed site, and when)
        HiddenItems.shared.forget()  // (and the pages where something was hidden)
        SiteEngagement.forget()  // (and each site used, and played)
        PrivacyReport.shared.forget()  // (and the sites visited, with what was blocked on them)
        HistoryStore.shared.clearAll()
        RecentlyClosed.shared.clear()
        SearchSuggestions.shared.forget()  // (the engine's answers kept in memory: what was typed)
        DownloadManager.shared.clearFinished()  // the list of what was downloaded, as Safari's Clear History; the files stay
        forgetTabHistory { _ in true }
        FaviconCache.shared.clear()
        // Local storage / IndexedDB are wiped per open origin; the rest of the
        // profile's site storage is removed on next launch.
        UserDefaults.standard.set(true, forKey: "wipeSiteStorageOnLaunch")
        emptyEngineCaches()
        for tab in AppDelegate.shared?.allTabs ?? [] where tab.webView != nil && !tab.isAsleep {
            Task { _ = try? await tab.cdp.send("Storage.clearDataForOrigin",
                                               ["origin": originOf(tab.url), "storageTypes": "all"]) }
        }
    }

    /// The pages `goes` names leave the Back and Forward lists of the open tabs (all but private ones, whose lists
    /// are never kept), and so the session kept for the next launch (Tab.forgetHistory).
    static func forgetTabHistory(where goes: (KeptHistory.Page) -> Bool) {
        for tab in AppDelegate.shared?.allTabs ?? [] where !tab.isPrivate { tab.forgetHistory(where: goes) }
        SessionStore.shared.scheduleSave()
    }

    /// The engine's other caches go with its files: its compiled copies of
    /// scripts (which name them), and what the network learnt of the servers it
    /// reached. Only a page of the profile can ask for that: an open one, or
    /// else a blank one made for it, never shown, closed once it has answered.
    /// (The next launch removes them anyway: performPendingWipe.)
    private static func emptyEngineCaches() {
        askProfile([("Network.clearBrowserCache", [:])])
    }

    /// DevTools commands for the everyday profile, in turn: through an open
    /// page of it, or else a blank one made for them, never shown, closed once
    /// the last has answered (or after ten seconds, answered or not).
    private static func askProfile(_ calls: [(String, [String: Any])]) {
        if let tab = AppDelegate.shared?.allTabs.first(where: {
            $0.webView != nil && !$0.isAsleep && $0.profileKind == .standard && !$0.isPrivate
        }) {
            Task { for (method, params) in calls { _ = try? await tab.cdp.send(method, params) } }
            return
        }
        let view = WinkWebView(frame: NSRect(x: 0, y: 0, width: 16, height: 16), profile: WinkProfile.default, initialURL: nil)
        blankPages.append(view)
        unanswered[ObjectIdentifier(view)] = calls.count
        view.devToolsResultHandler = { [weak view] _, _, _ in
            Task { @MainActor in if let view { answered(view) } }
        }
        for (index, call) in calls.enumerated() {
            let message: [String: Any] = ["id": index + 1, "method": call.0, "params": call.1]
            guard let data = try? JSONSerialization.data(withJSONObject: message), view.sendDevToolsMessage(data) else {
                return closeBlankPage(view)
            }
        }
        Task { @MainActor [weak view] in  // (with no answer in time, it goes anyway)
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if let view { closeBlankPage(view) }
        }
    }

    /// The blank pages made for DevTools commands, kept until they have
    /// answered, with how many answers each still waits for.
    private static var blankPages: [WinkWebView] = []
    private static var unanswered: [ObjectIdentifier: Int] = [:]

    private static func answered(_ view: WinkWebView) {
        let left = (unanswered[ObjectIdentifier(view)] ?? 1) - 1
        unanswered[ObjectIdentifier(view)] = left
        if left <= 0 { closeBlankPage(view) }
    }

    private static func closeBlankPage(_ view: WinkWebView) {
        guard let index = blankPages.firstIndex(where: { $0 === view }) else { return }
        blankPages.remove(at: index)
        unanswered.removeValue(forKey: ObjectIdentifier(view))
        view.devToolsResultHandler = nil
        view.closeBrowserForce(true)
        Task { @MainActor in  // (kept a moment longer while the engine closes it, as Reader does)
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            withExtendedLifetime(view) {}
        }
    }

    static func originOf(_ url: String) -> String {
        guard let components = URLComponents(string: url), let scheme = components.scheme, let host = components.host else {
            return url
        }
        return components.port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)"
    }

    /// Runs before the engine starts, at every launch: what Chromium keeps of
    /// the pages visited besides Wink's own history, which is the only one.
    /// Chromium's history is off (history.saving_disabled, PrivacyPreferences),
    /// so this is what an older Wink left, or anything Chromium wrote anyway:
    /// its history (every page, with its title), what it derives from it, and
    /// the store of page addresses its on-device models are fed from.
    static func removeChromiumHistory(paths: WinkPaths) {
        let fm = FileManager.default
        for name in ["History", "History-journal", "History-wal", "History-shm", "Visited Links",
                     "Top Sites", "Top Sites-journal", "Favicons-journal", "Favicons-wal", "Favicons-shm"] {
            try? fm.removeItem(at: paths.defaultProfile.appendingPathComponent(name))
        }
        try? fm.removeItem(at: paths.userData.appendingPathComponent("segmentation_platform"))
        // Chromium keeps each page's icon by the page's address, its history off
        // or not. Wink keeps icons itself (by host: FaviconCache), so a folder
        // stands where that database would be: Chromium can't open it, and goes
        // on without one, as it is made to (engine.log says so once a launch:
        // "Could not initialize the favicon database").
        let icons = paths.defaultProfile.appendingPathComponent("Favicons", isDirectory: true)
        var isFolder: ObjCBool = false
        if fm.fileExists(atPath: icons.path, isDirectory: &isFolder), !isFolder.boolValue {
            try? fm.removeItem(at: icons)
        }
        try? fm.createDirectory(at: icons, withIntermediateDirectories: true)
        let note = icons.appendingPathComponent("Kept by Wink")  // (and a folder with something in it can't be taken for an empty database)
        if !fm.fileExists(atPath: note.path) {
            try? Data("Wink keeps page icons itself. This folder stands where Chromium would keep each page's icon by its address.\n".utf8)
                .write(to: note)
        }
    }

    /// Runs before the engine starts: completes a pending full wipe.
    static func performPendingWipe(paths: WinkPaths) {
        guard UserDefaults.standard.bool(forKey: "wipeSiteStorageOnLaunch") else { return }
        UserDefaults.standard.removeObject(forKey: "wipeSiteStorageOnLaunch")
        let fm = FileManager.default
        for name in ["Local Storage", "IndexedDB", "Service Worker", "Session Storage", "Shared Storage",
                     "File System", "WebStorage", "blob_storage",
                     // What the network keeps of the sites it reached, as Chrome
                     // clears with history: the servers it spoke HTTP/2 or QUIC
                     // with (by name), and the security policies sites set.
                     "Network/Network Persistent State", "Network/TransportSecurity",
                     "Network Persistent State", "TransportSecurity",
                     "Network/Reporting and NEL", "Network/Reporting and NEL-journal",
                     "Reporting and NEL", "Reporting and NEL-journal",
                     // The engine's compiled copies of scripts, by the scripts'
                     // addresses, and the other records it keeps by site:
                     // compression dictionaries sites sent, the sites that
                     // bounced a page on (DIPS), what sites do in the background.
                     "Code Cache", "Shared Dictionary", "DIPS", "DIPS-journal", "DIPS-wal", "DIPS-shm",
                     "Site Characteristics Database"] {
            try? fm.removeItem(at: paths.defaultProfile.appendingPathComponent(name))
        }
    }
}
