import Foundation
import WinkEngine

/// The zoom every site shows unless you zoomed it yourself (Settings › General › Page zoom), as Safari's
/// Websites › Page Zoom and Chrome's Appearance › Page zoom are. Chromium keeps it in the profile
/// (`partition.default_zoom_level`), and takes it only as Wink starts. From then on its own zoom goes by it, in
/// every window, private ones too: Actual Size goes back to it, and a site zoomed back to it keeps no zoom of
/// its own. Until Wink starts again after a change, Wink brings each page still at the engine's old default to
/// the new one itself (`settle`). The sites that touches have the new default as their own zoom for that
/// session, and Chromium forgets them as Wink next starts, since they are at its default.
@MainActor
enum PageZoom {
    /// Chromium's own steps, from 75% to 200%.
    static let choices = [75, 80, 90, 100, 110, 125, 150, 175, 200]

    /// The default, in percent.
    static var percent: Int { WinkSettings.shared.pageZoom }

    /// The default as Chromium's zoom level.
    static var level: Double { level(percent) }

    /// A percent as Chromium's zoom level: 0 is 100%, and each step of 1 is 1.2 times bigger.
    nonisolated static func level(_ percent: Int) -> Double { log(Double(percent) / 100) / log(1.2) }

    /// The profile preference that holds it, for the profile's one storage partition ("x").
    nonisolated static func preference(_ percent: Int) -> [String: Any] { ["x": level(percent)] }

    /// Whether two levels are the same zoom.
    nonisolated static func same(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.001 }

    /// Sets the level of the page in `view` (and its site). CEF takes exactly 0 as "the default", whatever that
    /// is, so 100% is asked for as a hair above it, which Chromium counts as 100% (its zoom compares to 0.001).
    static func set(_ view: WinkWebView, _ level: Double) { view.zoomLevel = level == 0 ? 0.000001 : level }

    /// The sites Wink has brought to the default in this session, in each profile (see `settle`).
    private static var settled: Set<String> = []

    private static func key(_ tab: Tab, _ host: String) -> String { "\(ObjectIdentifier(tab.profile).hashValue) \(host)" }

    /// Settings changed it: the engine takes it as Wink next starts, and every page open follows now.
    static func changed() {
        AppDelegate.shared?.applyProfilePreferences()
        let tabs = AppDelegate.shared?.allTabs ?? []
        tabs.forEach(settle)
        tabs.forEach { $0.refreshZoom() }
    }

    /// Brings the page in `tab` to the default, when its site has no zoom of its own and the engine still holds
    /// another default (after a change, until Wink starts again). A site is at the engine's default when it has
    /// no zoom of its own; one Wink brought here before is moved again if the setting changed again.
    static func settle(_ tab: Tab) {
        guard tab.reader == nil, let view = tab.webView else { return }
        let host = Site.host(of: tab.url)
        guard !host.isEmpty else { return }
        let wanted = level, current = view.zoomLevel, engine = view.defaultZoomLevel
        guard !same(current, wanted), same(current, engine) || settled.contains(key(tab, host)) else { return }
        set(view, wanted)
        if same(wanted, engine) { settled.remove(key(tab, host)) } else { settled.insert(key(tab, host)) }
    }

    /// Whether the page in `tab` can go back to the default (View › Actual Size).
    static func canReset(_ tab: Tab) -> Bool {
        guard let view = tab.webView else { return false }
        if same(view.defaultZoomLevel, level) { return view.canResetZoom }
        return (view.canZoomIn || view.canZoomOut) && !same(view.zoomLevel, level)
    }

    /// The page in `tab` goes back to the default (View › Actual Size), and its site with it.
    static func reset(_ tab: Tab) {
        guard let view = tab.webView else { return }
        if same(view.defaultZoomLevel, level) {
            view.resetZoom()
        } else {
            set(view, level)
            let host = Site.host(of: tab.url)
            if !host.isEmpty { settled.insert(key(tab, host)) }
        }
    }

    /// The site in `tab` was zoomed by hand: the zoom it has is its own now, whatever the default becomes.
    static func zoomedByHand(_ tab: Tab) {
        settled.remove(key(tab, Site.host(of: tab.url)))
    }
}
