import AppKit
import Observation

/// Wink › Privacy Report, as Safari's: the trackers and ad servers Wink's protections kept from the websites you
/// visited in the last 30 days, by website and by tracker. Kept on this Mac only, in `privacy-report.json`: each site
/// visited in an everyday window with protections on (its registrable domain, as the shield names it) and when it was
/// last used, and the sites refused on its pages, each with when it last was. Never a page's address, nor what was
/// asked of a tracker; never a private window's sites, nor what agents' tabs visit. What is older than 30 days goes
/// (or than history is kept, if that's shorter).
/// Clear Browsing Data clears it (for a time: the sites used in that time, as their history goes), and Forget This
/// Site forgets its site.
@MainActor
@Observable
final class PrivacyReport {
    static let shared = PrivacyReport()
    /// How long it remembers, in days: 30, or as long as history is kept when that's shorter (Settings › Privacy).
    static var keptDays: Int {
        let history = WinkSettings.shared.historyRetentionDays
        return history > 0 ? min(30, history) : 30
    }

    struct Entry: Codable, Equatable {
        /// When the site was last used: a page of it loaded, or something refused on one.
        var last: Date
        /// The sites refused on its pages, with when each last was.
        var trackers: [String: Date] = [:]
    }

    /// What the window shows.
    struct Summary {
        /// The websites visited in the last 30 days.
        var visited = 0
        /// The websites, of those, whose pages tried to load trackers, with them (most first).
        var websites: [(site: String, trackers: [String])] = []
        /// The trackers refused, with the websites each was on (on the most websites first).
        var trackers: [(tracker: String, sites: [String])] = []

        /// The share of the websites visited that tried to load trackers, in whole percent.
        var percent: Int { visited == 0 ? 0 : Int((Double(websites.count) / Double(visited) * 100).rounded()) }
    }

    private(set) var sites: [String: Entry] = [:]
    @ObservationIgnored private let file = WinkPaths.shared.state.appendingPathComponent("privacy-report.json")
    @ObservationIgnored private var savePending = false

    private init() {
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([String: Entry].self, from: data) {
            sites = saved
        }
        prune()
        // (What a moment's browsing added is written within two seconds; at the latest, as Wink quits.)
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PrivacyReport.shared.saveNow() }
        }
    }

    /// Whether a tab's browsing goes into the report: the user's own, in an everyday window (as history does; a
    /// private window's tabs and an agent's own are of other kinds).
    static func records(_ tab: Tab) -> Bool {
        tab.profileKind == .standard && tab.agentOwnerID == nil
    }

    /// A page loaded in an everyday tab (a visit, as history counts one): its site was used, if Wink's protections
    /// were on for it (with them off, nothing is known of its trackers).
    func visited(_ tab: Tab) {
        guard Self.records(tab), tab.loadFailure == nil, WinkSettings.shared.blockTrackers,
              let scheme = URLComponents(string: tab.url)?.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        let host = Site.host(of: tab.url)
        guard !host.isEmpty, !WinkSettings.shared.isShieldsDown(for: host) else { return }
        let now = Date()
        sites[Site.registrableDomain(host), default: Entry(last: now)].last = now
        changed()
    }

    /// The engine refused these on an everyday tab's pages: by the site of the page that asked, the sites refused.
    func blocked(_ refused: [String: [String: NSNumber]], in tab: Tab) {
        guard Self.records(tab), !refused.isEmpty else { return }
        let now = Date()
        for (site, trackers) in refused where !site.isEmpty && !trackers.isEmpty {
            var entry = sites[site] ?? Entry(last: now)
            entry.last = now
            for tracker in trackers.keys where !tracker.isEmpty { entry.trackers[tracker] = now }
            sites[site] = entry
        }
        changed()
    }

    /// Clear Browsing Data and Forget This Site: the sites `matches` names (all, when nil), or with `since`, those used
    /// at that time or later (a site used then goes whole, as its pages leave history whole).
    func forget(where matches: ((String) -> Bool)? = nil, since: Date? = nil) {
        let kept = sites.filter { site, entry in !((matches?(site) ?? true) && (since.map { entry.last >= $0 } ?? true)) }
        guard kept.count != sites.count else { return }
        sites = kept
        saveNow()
    }

    /// What is older than 30 days goes: the sites last used before then, and the trackers last refused before then.
    func prune(now: Date = Date()) {
        let oldest = now.addingTimeInterval(-Double(Self.keptDays) * 86_400)
        var kept: [String: Entry] = [:]
        for (site, entry) in sites where entry.last >= oldest {
            var entry = entry
            entry.trackers = entry.trackers.filter { $0.value >= oldest }
            kept[site] = entry
        }
        guard kept != sites else { return }
        sites = kept
        saveNow()
    }

    /// The last 30 days, as the window shows them.
    func summary(now: Date = Date()) -> Summary {
        let oldest = now.addingTimeInterval(-Double(Self.keptDays) * 86_400)
        var summary = Summary()
        var onSites: [String: [String]] = [:]
        for (site, entry) in sites where entry.last >= oldest {
            summary.visited += 1
            let trackers = entry.trackers.filter { $0.value >= oldest }.keys.sorted()
            guard !trackers.isEmpty else { continue }
            summary.websites.append((site, trackers))
            for tracker in trackers { onSites[tracker, default: []].append(site) }
        }
        summary.websites.sort { $0.trackers.count != $1.trackers.count ? $0.trackers.count > $1.trackers.count : $0.site < $1.site }
        summary.trackers = onSites.map { ($0.key, $0.value.sorted()) }
            .sorted { $0.sites.count != $1.sites.count ? $0.sites.count > $1.sites.count : $0.tracker < $1.tracker }
        return summary
    }

    // MARK: Keeping it

    private func changed() {
        guard !savePending else { return }
        savePending = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            // (What's older than it keeps goes first, so the file never holds more, however long Wink runs.)
            PrivacyReport.shared.prune()
            if PrivacyReport.shared.savePending { PrivacyReport.shared.saveNow() }
        }
    }

    /// Written now (an empty report leaves no file).
    func saveNow() {
        savePending = false
        guard !sites.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        guard let data = try? JSONEncoder().encode(sites) else { return }
        try? data.write(to: file, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// Development: a site as if it was used `daysAgo` days ago, with these trackers refused on it then.
    func debugSeed(site: String, trackers: [String], daysAgo: Double) {
        let then = Date().addingTimeInterval(-daysAgo * 86_400)
        var entry = sites[site] ?? Entry(last: then)
        entry.last = max(entry.last, then)
        for tracker in trackers { entry.trackers[tracker] = max(entry.trackers[tracker] ?? then, then) }
        sites[site] = entry
        saveNow()
    }

    /// Development (DebugDriver `state`).
    var debugSummary: String {
        let summary = summary()
        func json(_ value: Any) -> String {
            (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "null"
        }
        let top = summary.trackers.first.map { "\($0.tracker):\($0.sites.count)" } ?? "-"
        return "privacy report open=\(PrivacyReportWindow.isOpen) days=\(Self.keptDays) visited=\(summary.visited) with=\(summary.websites.count) "
            + "percent=\(summary.percent) trackers=\(summary.trackers.count) top=\(top) "
            + "showing=\(PrivacyReportWindow.model.showing.rawValue) session=\(PrivacyStats.shared.blockedThisSession) "
            + "websites=\(json(summary.websites.map { [$0.site] + $0.trackers })) trackers-list=\(json(summary.trackers.map { [$0.tracker] + $0.sites }))"
    }
}
