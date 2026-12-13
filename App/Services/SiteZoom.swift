import AppKit
import WinkEngine

/// What Chromium keeps of page zoom: a level per host, in the everyday
/// profile's preferences (each host with when it was zoomed, so a list of
/// sites), and in memory until Wink quits. Clear Browsing Data and Forget This
/// Site forget it: the preferences at once, the pages open on those hosts at
/// once, and the memory as each forgotten host is next shown (CEF zooms a
/// browser only through the page it shows, so there is no other way in).
@MainActor
enum SiteZoom {
    private static let preference = "partition.per_host_zoom_levels"
    /// Hosts forgotten while Chromium may still hold their zoom in memory.
    private static var forgotten: Set<String> = []

    /// Forgets the zoom of every host that `matches` (every host, when nil),
    /// or with `since`, of those zoomed at that time or later.
    static func forget(where matches: ((String) -> Bool)? = nil, since: Date? = nil) {
        let profile = WinkProfile.default
        guard let kept = profile.preferenceValue(forName: preference) as? [String: Any] else { return }
        var left: [String: Any] = [:]
        var gone: Set<String> = []
        for (partition, value) in kept {
            guard var hosts = value as? [String: Any] else {
                left[partition] = value
                continue
            }
            for host in hosts.keys where (matches?(host) ?? true) && (since.map { ChromiumTime.of(hosts[host], at: $0) } ?? true) {
                hosts.removeValue(forKey: host)
                gone.insert(host)
            }
            left[partition] = hosts
        }
        guard !gone.isEmpty else { return }
        var error: NSString?
        if !profile.setPreference(preference, value: left, error: &error) {
            NSLog("Wink: couldn't forget zoom in the profile: %@", error ?? "?")
        }
        forgotten.formUnion(gone)
        for tab in AppDelegate.shared?.allTabs ?? [] { resetIfForgotten(tab) }
    }

    /// A tab now on a forgotten host goes back to the default zoom (PageZoom):
    /// in the everyday profile, that is Chromium forgetting the host in memory too. (A private
    /// window opened since starts from that memory; it is put right as well,
    /// but only the everyday profile's reset settles it.)
    static func resetIfForgotten(_ tab: Tab) {
        guard !forgotten.isEmpty, let view = tab.webView else { return }
        let host = Site.host(of: tab.url)
        guard forgotten.contains(host) else { return }
        if !PageZoom.same(view.zoomLevel, PageZoom.level) { PageZoom.reset(tab) }
        if tab.profile === WinkProfile.default { forgotten.remove(host) }
    }

    /// Development (DebugDriver `state`): the hosts the everyday profile keeps a zoom for.
    static var keptHosts: [String] {
        let kept = WinkProfile.default.preferenceValue(forName: preference) as? [String: Any] ?? [:]
        return kept.values.compactMap { $0 as? [String: Any] }.flatMap(\.keys).sorted()
    }
}
