import AppKit
import Observation
import WinkEngine

// MARK: - Favicons

/// Memory + disk favicon cache keyed by host. Never populated from private tabs.
final class FaviconCache: @unchecked Sendable {
    static let shared = FaviconCache()

    private let memory = NSCache<NSString, NSImage>()
    private let directory = WinkPaths.shared.state.appendingPathComponent("Favicons", isDirectory: true)
    private let ioQueue = DispatchQueue(label: "app.wink.favicons", qos: .utility)

    init() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        memory.countLimit = 512
    }

    private func file(for host: String) -> URL {
        let safe = host.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        return directory.appendingPathComponent(safe + ".png")
    }

    func image(for host: String) -> NSImage? {
        guard !host.isEmpty else { return nil }
        if let image = memory.object(forKey: host as NSString) { return image }
        guard let image = NSImage(contentsOf: file(for: host)) else { return nil }
        memory.setObject(image, forKey: host as NSString)
        return image
    }

    func store(_ image: NSImage, for host: String) {
        guard !host.isEmpty else { return }
        memory.setObject(image, forKey: host as NSString)
        let target = file(for: host)
        ioQueue.async {
            guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else { return }
            try? png.write(to: target, options: .atomic)
        }
    }

    func clear() {
        memory.removeAllObjects()
        ioQueue.async { [directory] in
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    /// With Forget This Site: the icons kept for hosts that match (each file
    /// is named after its host).
    func forget(where matches: (String) -> Bool) {
        let files = ioQueue.sync { [directory] in
            (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        }
        let gone = files.filter { $0.pathExtension == "png" && matches($0.deletingPathExtension().lastPathComponent) }
        for file in gone {
            memory.removeObject(forKey: file.deletingPathExtension().lastPathComponent as NSString)
        }
        ioQueue.async {
            for file in gone { try? FileManager.default.removeItem(at: file) }
        }
    }
}

// MARK: - Downloads

@MainActor
@Observable
final class DownloadItem: Identifiable {
    let id: UInt32
    var fileName: String
    /// Where the file is, once it is whole. Until then it grows under
    /// `partPath`, so nothing half-finished carries the real name.
    var path: String
    let partPath: String
    /// The address that was asked for: what another try asks again.
    let url: String
    var received: Int64 = 0
    var total: Int64 = 0
    var speed: Int64 = 0
    var isComplete = false
    var isFailed = false
    var isCanceled = false
    var isPaused = false
    /// Why it failed, in Chromium's numbering (WinkDownloadInfo.interruptReason).
    var failureReason = 0
    /// The finished file is no longer where it was saved.
    var isMissing = false
    /// Its place was chosen over an older file's, which the user said to replace (DownloadAsking).
    @ObservationIgnored var replaces = false
    /// It broke off a moment ago; whether that lasts is not known yet.
    @ObservationIgnored fileprivate var breakSeen: Date?
    let started = Date()
    /// The page view that started it: the only handle to stop or hold it. The
    /// engine keeps that view alive, even after its tab closed, until the
    /// download is over.
    @ObservationIgnored fileprivate(set) weak var source: WinkWebView?
    /// Whose cookies and sign-ins the download ran with (a private window's are its own).
    @ObservationIgnored fileprivate(set) weak var profile: WinkProfile?
    /// A private window's download: never on an everyday window's list, and off every list once no window has its
    /// profile any more (DownloadManager.forgetEndedPrivate).
    let isPrivate: Bool

    init(id: UInt32, fileName: String, path: String, url: String, source: WinkWebView?, isPrivate: Bool = false) {
        self.id = id
        self.fileName = fileName
        self.path = path
        self.partPath = path + DownloadManager.partSuffix
        self.url = url
        self.source = source
        self.profile = source?.profile
        self.isPrivate = isPrivate
    }

    var fraction: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }
    var isActive: Bool { !isComplete && !isFailed && !isCanceled }
    /// The site the file came from, for the line under its name.
    var site: String { Site.host(of: url) }
    /// Only an address anyone can ask again makes for another try (not a file a page made up on the spot).
    var canRetry: Bool {
        guard !isActive, !isComplete else { return false }
        if isFailed, source != nil { return true }
        return url.hasPrefix("http://") || url.hasPrefix("https://")
    }

    /// "1.2 MB of 40 MB · 3 MB/s · 12 s left", or whatever part of that is known.
    var progressText: String {
        let format: (Int64) -> String = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        var text = total > 0 ? "\(format(received)) of \(format(total))" : format(received)
        if isPaused { return text + " · Paused" }
        if speed > 0 {
            text += " · \(format(speed))/s"
            if total > received {
                text += " · " + Self.remaining(seconds: Double(total - received) / Double(speed))
            }
        }
        return text
    }

    /// The one line under the name, whatever state the download is in.
    var statusText: String {
        if isActive { return progressText }
        if isCanceled { return "Canceled" }
        if isFailed { return Self.failureText(failureReason) }
        if isMissing { return "Moved or deleted" }
        let size = ByteCountFormatter.string(fromByteCount: max(total, received), countStyle: .file)
        return site.isEmpty ? size : "\(size) · \(site)"
    }

    static func remaining(seconds: Double) -> String {
        if seconds < 60 { return "\(max(1, Int(seconds.rounded()))) s left" }
        if seconds < 3600 { return "\(Int((seconds / 60).rounded())) min left" }
        return String(format: "%.1f h left", seconds / 3600)
    }

    /// Chromium's reason for a broken download, said plainly.
    static func failureText(_ reason: Int) -> String {
        switch reason {
        case 3: return "Failed: your disk is full"
        case 2: return "Failed: Wink can’t write to that folder"
        case 5: return "Failed: the file’s name is too long"
        case 1, 6, 10, 13, 14, 15: return "Failed: the file couldn’t be saved"
        case 20, 21, 22, 23, 37: return "Failed: the connection was lost"
        case 34, 36: return "Failed: the site refused"
        case 35: return "Failed: the site’s certificate isn’t trusted"
        case 30, 31, 33, 38, 39: return "Failed: the site stopped sending the file"
        case 50: return "Failed: Wink quit unexpectedly"
        default: return "Failed"
        }
    }
}

@MainActor
@Observable
final class DownloadManager: NSObject, WinkDownloadObserver {
    static let shared = DownloadManager()
    /// A file that is still arriving carries this on its name, like "report.pdf.part".
    nonisolated static let partSuffix = ".part"
    /// How long a broken download gets to come back by itself before the list calls it failed.
    nonisolated static let breakPatience: TimeInterval = 1.0

    var items: [DownloadItem] = []
    var hasActive: Bool { items.hasActive }
    var activeCount: Int { items.activeCount }
    var overallFraction: Double? { items.overallFraction }

    /// What a window's list shows: an everyday window never shows what a private window downloaded (Safari leaves a
    /// private window's downloads off its list); a private window shows both, as Chrome's Incognito windows do.
    func shown(inPrivateWindow isPrivate: Bool) -> [DownloadItem] {
        isPrivate ? items : items.filter { !$0.isPrivate }
    }

    override init() {
        super.init()
        // Progress comes straight from the engine: a download outlives its tab.
        WinkWebView.downloadObserver = self
    }

    /// Where downloads land: the folder chosen in Settings › General, or the Downloads folder when none is
    /// chosen or it's gone (an unplugged disk), as in Chrome.
    static var folder: URL {
        let chosen = WinkSettings.shared.downloadFolder
        var isFolder: ObjCBool = false
        if !chosen.isEmpty, FileManager.default.fileExists(atPath: chosen, isDirectory: &isFolder), isFolder.boolValue {
            return URL(fileURLWithPath: chosen, isDirectory: true)
        }
        return downloadsFolder
    }

    /// The user's Downloads folder (tests redirect it).
    static var downloadsFolder: URL {
        if let override = ProcessInfo.processInfo.environment["WINK_DEBUG_DOWNLOADS"], !override.isEmpty {
            let url = URL(fileURLWithPath: override, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    }

    /// Another try from the list, by address: where the first try was saved, so it goes there again unasked.
    private var retries: [String: URL] = [:]

    /// A name in `folder` that nothing has: no file, no file still arriving
    /// under it, no download on its way to it. "report.pdf", "report 2.pdf", …
    private func freeName(_ name: String, in folder: URL) -> URL {
        let wanted = folder.appendingPathComponent(name)
        let base = wanted.deletingPathExtension().lastPathComponent
        let ext = wanted.pathExtension
        let claimed = Set(items.filter(\.isActive).map(\.path))
        var target = wanted
        var counter = 1
        while FileManager.default.fileExists(atPath: target.path)
            || FileManager.default.fileExists(atPath: target.path + Self.partSuffix)
            || claimed.contains(target.path) {
            counter += 1
            target = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)")
        }
        return target
    }

    /// Where the engine should write a new download, given to `answer`: the file's place, under a working name
    /// until it is whole, or nil to let it go. The place is in the download folder, or, with "Ask where to save
    /// each download" on and someone there to ask (`mayAsk`: not an agent's tab), wherever the user picks.
    func destination(for info: WinkDownloadInfo, from source: WinkWebView?, mayAsk: Bool,
                     answer: @escaping (String?) -> Void) {
        // Chromium asks again when it starts a broken download over: same file.
        if let known = items.first(where: { $0.id == info.identifier && !$0.isComplete }) {
            known.isCanceled = false
            known.isFailed = false
            answer(known.partPath)
            return
        }
        var name = info.suggestedFileName.isEmpty ? "download" : info.suggestedFileName
        name = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        if name.hasPrefix(".") { name = "download" + name }  // never a hidden file
        let url = info.originalURL.isEmpty ? info.url : info.originalURL
        if let earlier = retries.removeValue(forKey: url) {
            let folder = earlier.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: folder.path) {
                answer(start(info, url: url, at: freeName(earlier.lastPathComponent, in: folder), from: source))
                return
            }
        }
        guard mayAsk, WinkSettings.shared.askForEachDownload, !DebugDriver.isAgentHeadless else {
            answer(start(info, url: url, at: freeName(name, in: Self.folder), from: source))
            return
        }
        DownloadAsking.shared.ask(name: name, in: Self.folder, window: source?.window) { [weak self] chosen in
            guard let self, let chosen else { answer(nil); return }
            // (The save panel has asked already whether to replace a file of that name.)
            let replacing = FileManager.default.fileExists(atPath: chosen.path)
            answer(self.start(info, url: url, at: chosen, from: source, replacing: replacing))
        }
    }

    /// A download given its place: on the list, and its working path for the engine.
    private func start(_ info: WinkDownloadInfo, url: String, at target: URL, from source: WinkWebView?,
                       replacing: Bool = false) -> String {
        let item = DownloadItem(id: info.identifier, fileName: target.lastPathComponent, path: target.path,
                                url: url, source: source, isPrivate: Self.isPrivateWindows(source?.profile))
        item.replaces = replacing
        items.insert(item, at: 0)
        return item.partPath
    }

    /// Whether a profile is a private window's (a tab moved out of one takes it along).
    private static func isPrivateWindows(_ profile: WinkProfile?) -> Bool {
        guard let profile, let app = AppDelegate.shared else { return false }
        return app.windows.contains { $0.privateProfiles.contains { $0 === profile } }
    }

    /// A private window's downloads leave the list once no window has its profile any more (its own window, and any
    /// a tab of it moved to, closed), as the rest of what was done there goes. One still arriving carries on, as a
    /// download does when its tab closes, and leaves once it's over; no everyday window shows it meanwhile (Finder and
    /// the Dock do, as for any download). The files stay, as in Safari and Chrome.
    func forgetEndedPrivate() {
        guard items.contains(where: \.isPrivate) else { return }
        let live = AppDelegate.shared?.windows.flatMap(\.privateProfiles) ?? []
        let ended = items.filter { item in item.isPrivate && !item.isActive && !live.contains { $0 === item.profile } }
        guard !ended.isEmpty else { return }
        // Off the list first: what the engine says while it lets them go is then about nothing on it.
        items.removeAll { item in ended.contains { $0 === item } }
        ended.forEach(cancel)  // (a broken one's unfinished file: nothing is left to try it again)
    }

    /// Stops a download; Chromium removes the unfinished file. Also clears
    /// away what a broken download left behind.
    func cancel(_ item: DownloadItem) {
        guard !item.isComplete, !item.isCanceled else { return }
        if let source = item.source {
            source.cancelDownload(item.id)
        } else if item.isActive {
            item.isCanceled = true  // its view is gone, and the download with it
        }
    }

    func togglePause(_ item: DownloadItem) {
        guard item.isActive, let source = item.source else { return }
        if item.isPaused { source.resumeDownload(item.id) } else { source.pauseDownload(item.id) }
    }

    /// Another try. A broken download whose page is still open carries on
    /// where it stopped; anything else is asked for again from the start.
    func retry(_ item: DownloadItem) {
        guard item.canRetry else { return }
        if item.isFailed, let source = item.source {
            item.isFailed = false
            source.resumeDownload(item.id)
            return
        }
        guard let view = Self.liveView(for: item.profile) else { return }
        items.removeAll { $0 === item }
        retries[item.url] = URL(fileURLWithPath: item.path)
        view.startDownload(ofURL: item.url)
    }

    /// Any open page of the same profile: a download needs one to run in.
    private static func liveView(for profile: WinkProfile?) -> WinkWebView? {
        guard let profile else { return nil }
        return AppDelegate.shared?.allTabs.first { $0.profile === profile && $0.webView?.hasBrowser == true }?.webView
    }

    func remove(_ item: DownloadItem) {
        cancel(item)
        items.removeAll { $0 === item }
    }

    // WinkDownloadObserver
    func webView(_ webView: WinkWebView, downloadDidUpdate download: WinkDownloadInfo) {
        update(download)
    }

    func update(_ info: WinkDownloadInfo) {
        guard let item = items.first(where: { $0.id == info.identifier }) else { return }
        let wasComplete = item.isComplete
        item.received = info.receivedBytes
        item.total = info.totalBytes
        item.speed = info.currentSpeed
        item.isComplete = info.complete
        if info.interrupted, !info.complete {
            item.failureReason = info.interruptReason
            // Chromium tries a dropped connection again by itself, at once and
            // a few times over. Only a break that lasts is a failure.
            if !item.isFailed, item.breakSeen == nil {
                let seen = Date()
                item.breakSeen = seen
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.breakPatience) { [weak item] in
                    guard let item, item.breakSeen == seen else { return }
                    item.breakSeen = nil
                    item.isFailed = true
                    item.isPaused = false
                    if item.isPrivate { DownloadManager.shared.forgetEndedPrivate() }
                }
            }
        } else {
            item.breakSeen = nil
            // A download that broke off stays "failed" when what it left is cleared away.
            let failed = item.isFailed && info.canceled && !info.complete
            item.isFailed = failed
            item.isCanceled = info.canceled && !failed
        }
        item.isPaused = info.paused && !info.complete && !info.canceled && !info.interrupted
        if item.isComplete && !wasComplete {
            settle(item)
            // Bounce the Dock's Downloads stack, like Safari does.
            DistributedNotificationCenter.default().post(name: .init("com.apple.DownloadFileFinished"),
                                                         object: item.path)
        }
        if item.isPrivate, !item.isActive { forgetEndedPrivate() }  // (a private window's that is gone: off the list)
    }

    /// The file is whole: it takes its real name.
    private func settle(_ item: DownloadItem) {
        let files = FileManager.default
        guard files.fileExists(atPath: item.partPath) else { return }
        var target = URL(fileURLWithPath: item.path)
        // A place chosen over an older file: the new one takes its place, with only its own marks (the Mac's
        // first-open check, where it came from).
        if item.replaces, files.fileExists(atPath: target.path),
           (try? files.replaceItemAt(target, withItemAt: URL(fileURLWithPath: item.partPath),
                                     options: .usingNewMetadataOnly)) != nil {
            return
        }
        if files.fileExists(atPath: target.path) {  // something took the name meanwhile
            target = freeName(target.lastPathComponent, in: target.deletingLastPathComponent())
        }
        do {
            try files.moveItem(atPath: item.partPath, toPath: target.path)
            item.path = target.path
            item.fileName = target.lastPathComponent
        } catch {
            // Whole, but still under its working name: better than losing track of it.
            item.path = item.partPath
            item.fileName = URL(fileURLWithPath: item.partPath).lastPathComponent
        }
    }

    /// Notices finished files that were moved or deleted since (when the list is shown).
    func refreshMissing() {
        for item in items where item.isComplete {
            let missing = !FileManager.default.fileExists(atPath: item.path)
            if missing != item.isMissing { item.isMissing = missing }
        }
    }

    func reveal(_ item: DownloadItem) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
    }

    func open(_ item: DownloadItem) {
        NSWorkspace.shared.open(URL(fileURLWithPath: item.path))
    }

    func openFolder() {
        NSWorkspace.shared.open(Self.folder)
    }

    /// Takes what is over off the list, all of it or what `goes` names; the files stay. (Clear in the list; Clear
    /// Browsing Data; Forget This Site.)
    func clearFinished(where goes: (DownloadItem) -> Bool = { _ in true }) {
        let over = items.filter { !$0.isActive && goes($0) }
        items.removeAll { item in over.contains { $0 === item } }
        over.forEach(cancel)  // a broken one leaves its unfinished file otherwise
    }

    /// For quitting: whatever is still arriving is stopped and its unfinished
    /// file removed, so nothing half-done is left looking like a file.
    func stopAllForQuit() {
        for item in items where !item.isComplete && !item.isCanceled { cancel(item) }
    }
}

@MainActor
extension [DownloadItem] {
    var hasActive: Bool { contains { $0.isActive } }
    var activeCount: Int { filter(\.isActive).count }

    /// How far along everything still arriving is, 0…1; nil when no size is known.
    var overallFraction: Double? {
        let known = filter { $0.isActive && $0.total > 0 }
        guard !known.isEmpty else { return nil }
        let total = known.reduce(Int64(0)) { $0 + $1.total }
        return Swift.min(1, Double(known.reduce(Int64(0)) { $0 + $1.received }) / Double(total))
    }
}

// MARK: - Privacy stats

@MainActor
@Observable
final class PrivacyStats {
    static let shared = PrivacyStats()

    var blockedThisSession = 0
    private(set) var topHosts: [String: Int] = [:]

    func recordBlocked(host: String) {
        blockedThisSession += 1
        guard !host.isEmpty else { return }
        topHosts[Site.registrableDomain(host), default: 0] += 1
    }

    var ranked: [(host: String, count: Int)] {
        topHosts.sorted { $0.value > $1.value }.prefix(12).map { ($0.key, $0.value) }
    }
}

// MARK: - Session persistence

struct SessionSnapshot: Codable {
    struct TabState: Codable {
        var id: UUID
        var url: String
        var title: String
        var pinned: Bool
        /// Its Back and Forward list, `url` the page it is on; nil when there's nothing to go back or forward to.
        var history: KeptHistory? = nil
        /// Where that page was scrolled to; nil at the top.
        var scroll: PageScroll? = nil
    }

    struct WindowState: Codable {
        var frame: String?
        var sidebarVisible: Bool
        var activeTabID: UUID?
        var tabs: [TabState]
    }

    var windows: [WindowState]
}

/// Where a tab's page was scrolled to, to put it back there when the page loads again: after a sleep, after Wink
/// starts again, in a tab reopened or duplicated (Tab.noteScroll, Tab.scrollWhenLoaded).
struct PageScroll: Codable, Equatable {
    var url: String
    var x: Int
    var y: Int

    /// Itself, unless it's the top of the page, where every page starts anyway.
    var worthKeeping: PageScroll? { x > 0 || y > 0 ? self : nil }
}

/// A tab's Back and Forward list, kept where the tab has no view of its own to
/// keep it: in session.json for when Wink starts again, with a closed tab until
/// it's reopened (RecentlyClosed, never written down), for a duplicate, and for
/// a tab put to sleep without its view. The engine builds it again when the tab
/// next makes its view (WinkWebView's initializer with a history): the page the
/// tab is on loads, the others when the tab goes back or forward to them.
struct KeptHistory: Codable, Equatable {
    struct Page: Codable, Equatable {
        var url: String
        var title: String
        /// When it was last shown in the tab; nil if not known.
        var visited: Date?
    }

    /// Oldest first.
    var pages: [Page]
    /// The one the tab is on.
    var index: Int

    /// How many pages are kept on either side of the one the tab is on.
    static let reach = 20

    var current: Page { pages[index] }

    /// The engine's list (oldest first), as it can be kept: web pages only, without names and passwords; a page
    /// sent by a form only where the tab is on it (its address alone asks for another page), and no address that
    /// is too long to keep. Nil when the tab is on a page that isn't on the web, or has nothing to go back or
    /// forward to.
    static func of(_ entries: [WinkHistoryEntry]) -> KeptHistory? {
        guard let on = entries.firstIndex(where: \.isCurrent) else { return nil }
        var pages: [Page] = []
        var index = 0
        for (i, entry) in entries.enumerated()
        where i == on || (!entry.cameFromForm && entry.url.utf8.count <= 8192 && isWebPage(entry.url)) {
            if i == on { index = pages.count }
            pages.append(Page(url: URLInput.withoutCredentials(entry.url), title: String(entry.title.prefix(300)),
                              visited: entry.visited))
        }
        return KeptHistory(pages: pages, index: index).checked
    }

    /// Itself, `reach` pages on either side at most, if the engine can build it: the tab is on a web page, and has
    /// another to go back or forward to.
    var checked: KeptHistory? {
        guard pages.indices.contains(index), Self.isWebPage(pages[index].url) else { return nil }
        let from = max(0, index - Self.reach), to = min(pages.count, index + Self.reach + 1)
        let kept = KeptHistory(pages: Array(pages[from..<to]), index: index - from)
        return kept.pages.count > 1 && kept.pages.allSatisfy({ Self.isWebPage($0.url) }) ? kept : nil
    }

    /// Without the pages `goes` names, but the one the tab is on (Clear Browsing Data, Forget This Site).
    func without(_ goes: (Page) -> Bool) -> KeptHistory? {
        var pages: [Page] = []
        var index = 0
        for (i, page) in self.pages.enumerated() where i == self.index || !goes(page) {
            if i == self.index { index = pages.count }
            pages.append(page)
        }
        return KeptHistory(pages: pages, index: index).checked
    }

    /// As the engine takes it.
    var entries: [WinkHistoryEntry] {
        pages.map { page in
            let entry = WinkHistoryEntry()
            entry.url = page.url
            entry.title = page.title
            entry.visited = page.visited
            return entry
        }
    }

    static func isWebPage(_ url: String) -> Bool {
        guard let scheme = URLComponents(string: url)?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }
}

@MainActor
final class SessionStore {
    static let shared = SessionStore()

    private let file = WinkPaths.shared.state.appendingPathComponent("session.json")
    private var pendingSave: DispatchWorkItem?
    var snapshotProvider: (() -> SessionSnapshot)?

    func load() -> SessionSnapshot? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(SessionSnapshot.self, from: data)
    }

    func scheduleSave() {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveNow() }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    func saveNow() {
        pendingSave?.cancel()
        pendingSave = nil
        guard let snapshot = snapshotProvider?(),
              let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: file, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

// MARK: - Tab sleeping (memory)

/// Puts background tabs that have been idle for a while to sleep: their pages
/// stop and their memory goes (Tab.sleep). A sleeping tab keeps its place,
/// title, icon and Back and Forward list, and loads its page again when it's
/// selected, scrolled to where it was. When the Mac runs short of memory, or is
/// in Low Power Mode, they go sooner (`pressure`, `lowPower`).
@MainActor
final class TabSleeper {
    static let shared = TabSleeper()

    private var timer: Timer?
    private var pressureSource: DispatchSourceMemoryPressure?
    var windowsProvider: (() -> [BrowserWindowState])?

    /// How short of memory the Mac is, as macOS says: from `warning` (memory being compressed, Activity Monitor's
    /// yellow) idle tabs sleep after five minutes at most, at `critical` (swapping, red) after one, as Chrome and
    /// Safari free their background tabs then. Never when the user has said Never.
    enum Pressure: Int, Comparable {
        case normal, warning, critical
        static func < (a: Pressure, b: Pressure) -> Bool { a.rawValue < b.rawValue }
        /// The longest a tab behind is left idle at this pressure, against the setting's `minutes`.
        func idleMinutes(_ minutes: Int) -> Int {
            switch self {
            case .normal: minutes
            case .warning: min(minutes, 5)
            case .critical: min(minutes, 1)
            }
        }
    }
    private(set) var pressure = Pressure.normal
    /// Whether the Mac is in Low Power Mode (System Settings › Battery): idle tabs sleep after five minutes at most
    /// then, as at the warning, since a page asleep takes no power at all.
    private(set) var lowPower = false
    private var powerObserver: NSObjectProtocol?

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sweep() }
        }
        timer?.tolerance = 15
        // (A hidden test copy hears of memory pressure and Low Power Mode from its test alone, the debug driver's
        // "memory-pressure" and "low-power", never the Mac's own: what a test sees mustn't hang on what else the
        // Mac is doing.)
        guard pressureSource == nil, !DebugDriver.isHeadless else { return }
        lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        powerObserver = NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil,
                                                               queue: .main) { _ in
            MainActor.assumeIsolated { TabSleeper.shared.setLowPower(ProcessInfo.processInfo.isLowPowerModeEnabled) }
        }
        pressure = Self.pressureNow()
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let event = source?.data else { return }
            MainActor.assumeIsolated {
                self?.memoryPressure(event.contains(.critical) ? .critical : event.contains(.warning) ? .warning : .normal)
            }
        }
        source.activate()
        pressureSource = source
    }

    /// The Mac's memory pressure as Wink starts: macOS tells of it only when it changes.
    private static func pressureNow() -> Pressure {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return .normal }
        return level >= 4 ? .critical : level >= 2 ? .warning : .normal  // (1, 2 and 4, as DispatchSource has them)
    }

    /// macOS says the Mac's memory pressure changed. Rising, the tabs behind that have been idle long enough for
    /// it go to sleep at once; and while it lasts, the minute's sweep goes by it too.
    func memoryPressure(_ level: Pressure) {
        let rising = level > pressure
        pressure = level
        if rising { sweep() }
    }

    /// The Mac went into Low Power Mode, or out of it. Going in, the tabs behind idle five minutes or more go to
    /// sleep at once; and while it lasts, the minute's sweep goes by it too.
    func setLowPower(_ on: Bool) {
        let rising = on && !lowPower
        lowPower = on
        if rising { sweep() }
    }

    /// The longest a tab behind is left idle now, against the setting's `minutes`: shorter when memory runs short
    /// and in Low Power Mode.
    private func idleMinutes(_ minutes: Int) -> Int {
        let byPressure = pressure.idleMinutes(minutes)
        return lowPower ? min(byPressure, 5) : byPressure
    }

    /// How long a tab that couldn't be put to sleep without losing something is left awake before it's tried again.
    static let postponement: TimeInterval = 10 * 60

    /// `everyIdleTab`: as if every tab behind had been idle long enough, and none had been tried before (for tests:
    /// the rules, without the wait).
    func sweep(everyIdleTab: Bool = false) {
        let minutes = WinkSettings.shared.tabSleepMinutes
        guard minutes > 0 || everyIdleTab else { return }
        let now = Date()
        let cutoff = everyIdleTab ? Date.distantFuture : now.addingTimeInterval(-Double(idleMinutes(minutes)) * 60)
        for window in windowsProvider?() ?? [] {
            for tab in window.tabs where tab.id != window.activeTabID && !tab.isAsleep {
                guard tab.lastActive < cutoff, everyIdleTab || (tab.sleepPostponedUntil ?? now) <= now,
                      !tab.isCapturingMedia, !tab.isPlayingAudio, !tab.agentActive,
                      !tab.hasWaitingDialog,  // (its page is in the middle of asking something)
                      !tab.hasWaitingCard,  // (a card waits for it: a sign-in, a site's question, an app to open)
                      // (A page that came from a form: waking loads the address, without the form, and the page
                      // that came is another, or one that does something else.)
                      !(tab.webView?.pageCameFromForm ?? false),
                      tab.agentOwnerID == nil, !tab.isLoading else { continue }
                Task { @MainActor in
                    // Keep tabs that are audibly playing media awake, and tabs with something typed or chosen in
                    // them and not yet sent, which a sleep would lose, as Chrome's memory saver does.
                    let state = try? await tab.cdp.evaluateAgent(
                        "__wink.mediaPlaying() ? 'playing' : __wink.restState().endsWith(' 1') ? 'typed' : 'idle'")
                    switch state as? String {
                    case "playing": break
                    case "typed": tab.sleepPostponedUntil = Date().addingTimeInterval(Self.postponement)
                    default: tab.sleep()
                    }
                }
            }
        }
    }
}
