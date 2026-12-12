import AppKit
import WinkEngine

/// What sites keep on this Mac, for Settings › Privacy › Manage Website Data…, as in Safari: their cookies, and what
/// they store at the addresses history and those cookies know of (only the everyday profile's: a private window's
/// goes with it). The engine tells another site's local storage to none of its pages, so that isn't listed; it goes
/// with the rest. Removing a site's data takes its cookies and storage at every address of it known, without
/// visiting it. Its history stays, as in Safari: Forget This Site and Clear Browsing Data take that.
@MainActor @Observable
final class WebsiteData {
    static let shared = WebsiteData()

    enum Kind: Int, CaseIterable, Comparable {
        case cookies, databases, offline, workers

        var name: String {
            switch self {
            case .cookies: "Cookies"
            case .databases: "Databases"
            case .offline: "Offline data"
            case .workers: "Service workers"
            }
        }

        static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }
    }

    struct Entry: Identifiable, Equatable {
        let name: String
        var kinds: Set<Kind> = []
        /// Its addresses where something is kept, or may be: those its cookies name, and those found storing.
        var origins: Set<String> = []
        var id: String { name }
        var kindsText: String { kinds.sorted().map(\.name).joined(separator: ", ") }
    }

    /// The sites found keeping something, by name.
    private(set) var sites: [Entry] = []
    private(set) var isLooking = false
    /// How many looks have ended (the driver waits on it).
    private(set) var looks = 0
    /// Sites removed while a look was on its way (all of them, for Remove All): what it found of them is old news.
    @ObservationIgnored private var removedMeanwhile = Set<String>()
    @ObservationIgnored private var allRemovedMeanwhile = false

    /// Looks again: the cookies (one question to the engine), then what each address known keeps, a few at a time.
    func look() async {
        guard !isLooking else { return }
        isLooking = true
        defer { isLooking = false; looks += 1 }
        var found: [String: Entry] = [:]
        removedMeanwhile = []
        allRemovedMeanwhile = false
        // A first look shows sites as it finds them; a look again keeps what it showed until it's done.
        let progressive = sites.isEmpty
        let domains: [String] = await withCheckedContinuation { done in
            WinkProfile.default.cookieDomains { done.resume(returning: $0) }
        }
        for domain in domains {
            let host = (domain.hasPrefix(".") ? String(domain.dropFirst()) : domain).lowercased()
            guard !host.isEmpty else { continue }
            let name = Self.siteName(host)
            found[name, default: Entry(name: name)].kinds.insert(.cookies)
            found[name]?.origins.formUnion(["https://\(host)", "http://\(host)"])
        }
        if progressive { sites = shown(found) }
        var addresses = Set(HistoryStore.shared.allOrigins())
        addresses.formUnion(found.values.flatMap(\.origins))
        let channel = ProfileChannel()
        defer { channel.close() }
        let ordered = addresses.sorted()
        for start in stride(from: 0, to: ordered.count, by: 8) {
            let batch = ordered[start..<min(start + 8, ordered.count)]
            let answers = await withTaskGroup(of: (String, Set<Kind>).self) { group in
                for origin in batch { group.addTask { @MainActor in (origin, await Self.kinds(at: origin, through: channel)) } }
                var all: [(String, Set<Kind>)] = []
                for await answer in group { all.append(answer) }
                return all
            }
            for (origin, kinds) in answers where !kinds.isEmpty {
                let name = Self.siteName(Site.host(of: origin))
                found[name, default: Entry(name: name)].kinds.formUnion(kinds)
                found[name]?.origins.insert(origin)
            }
            if progressive { sites = shown(found) }
        }
        sites = shown(found)
    }

    /// What a look found, by name, less what was removed meanwhile.
    private func shown(_ found: [String: Entry]) -> [Entry] {
        allRemovedMeanwhile ? [] : found.values.filter { !removedMeanwhile.contains($0.name) }.sorted { $0.name < $1.name }
    }

    /// Takes these sites' cookies and storage away; their history stays.
    func remove(_ names: Set<String>) async {
        let going = sites.filter { names.contains($0.name) }
        guard !going.isEmpty else { return }
        sites.removeAll { names.contains($0.name) }
        if isLooking { removedMeanwhile.formUnion(names) }
        for entry in going { _ = await WinkProfile.default.deleteCookies(forDomain: entry.name) }
        await Self.clearStorage(at: going.flatMap(Self.addresses))
    }

    /// Every cookie, and the storage of every site listed or in the history (local storage, which isn't listed, too).
    func removeAll() async {
        let going = sites
        sites = []
        if isLooking { allRemovedMeanwhile = true }
        await WinkProfile.default.clearBrowsingData(.cookies)
        await Self.clearStorage(at: going.flatMap(Self.addresses) + HistoryStore.shared.allOrigins())
    }

    // MARK: - Asking the engine

    private static func siteName(_ host: String) -> String {
        let name = Site.registrableDomain(host)
        return name.isEmpty ? host : name
    }

    /// Every address of a site where something may be kept: those found, the usual ones, and those history knows
    /// (its subdomains' and ports' too), as Forget This Site clears.
    private static func addresses(of entry: Entry) -> [String] {
        let name = entry.name
        return Array(entry.origins.union(["https://\(name)", "https://www.\(name)", "http://\(name)", "http://www.\(name)"])
            .union(HistoryStore.shared.origins(ofSite: name)))
    }

    /// What one address keeps, as the quota counts it (DevTools tells it for any address, unlike local storage,
    /// which it tells only for a page's own).
    private static func kinds(at origin: String, through channel: ProfileChannel) async -> Set<Kind> {
        var kinds = Set<Kind>()
        guard let usage = await channel.send("Storage.getUsageAndQuota", ["origin": origin]),
              let parts = usage["usageBreakdown"] as? [[String: Any]] else { return kinds }
        for part in parts where ((part["usage"] as? NSNumber)?.doubleValue ?? 0) > 0 {
            switch part["storageType"] as? String {
            case "indexeddb", "websql", "file_systems", "storage_buckets": kinds.insert(.databases)
            case "cache_storage": kinds.insert(.offline)
            case "service_workers": kinds.insert(.workers)
            default: break
            }
        }
        return kinds
    }

    private static func clearStorage(at origins: [String]) async {
        guard !origins.isEmpty else { return }
        let channel = ProfileChannel()
        defer { channel.close() }
        for origin in Set(origins).sorted() {
            _ = await channel.send("Storage.clearDataForOrigin", ["origin": origin, "storageTypes": PrivacyActions.storageButCookies])
        }
    }
}

/// DevTools commands for the everyday profile that answer: through an open page of it, or else a blank one made for
/// them, never shown, closed when done (as PrivacyActions.askProfile does for commands that need no answer).
@MainActor
private final class ProfileChannel {
    private let tab: Tab?
    private var view: WinkWebView?
    private var waiting: [Int: CheckedContinuation<[String: Any]?, Never>] = [:]
    private var lastID = 0

    init() {
        tab = AppDelegate.shared?.allTabs.first {
            $0.webView != nil && !$0.isAsleep && $0.profileKind == .standard && !$0.isPrivate
        }
        guard tab == nil else { return }
        let view = WinkWebView(frame: NSRect(x: 0, y: 0, width: 16, height: 16), profile: WinkProfile.default, initialURL: nil)
        view.devToolsResultHandler = { [weak self] id, success, result in
            Task { @MainActor in self?.answer(Int(id), success ? result : nil) }
        }
        self.view = view
    }

    func send(_ method: String, _ params: [String: Any] = [:]) async -> [String: Any]? {
        if let tab { return try? await tab.cdp.send(method, params, timeout: 5) }
        guard let view else { return nil }
        lastID += 1
        let id = lastID
        guard let message = try? JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params]) else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            waiting[id] = continuation
            guard view.sendDevToolsMessage(message) else { return answer(id, nil) }
            Task { @MainActor [weak self] in  // (no answer in five seconds: none)
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                self?.answer(id, nil)
            }
        }
    }

    private func answer(_ id: Int, _ result: Data?) {
        guard let continuation = waiting.removeValue(forKey: id) else { return }
        continuation.resume(returning: result.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
    }

    func close() {
        for id in Array(waiting.keys) { answer(id, nil) }
        guard let view else { return }
        self.view = nil
        view.devToolsResultHandler = nil
        view.closeBrowserForce(true)
        Task { @MainActor in  // (kept a moment longer while the engine closes it, as Reader does)
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            withExtendedLifetime(view) {}
        }
    }
}
