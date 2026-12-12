import AppKit

/// Handoff, as in Safari and Chrome: the page in front is offered to the user's other Apple devices (an
/// iPhone, an iPad, another Mac) to carry on there, and a page handed over from one of them opens here.
/// Only an http or https page of an everyday window: never a private window's, nor a tab an agent is
/// using, and never a name and password written into the address. Whether this Mac takes part at all is
/// System Settings › General › AirDrop & Handoff.
@MainActor
final class Handoff {
    static let shared = Handoff()

    /// The page on offer now, or nil.
    private(set) var offered: URL?
    private var activity: NSUserActivity?
    private var refreshing = false

    /// Whether the page is out there for the user's devices (never in a hidden test copy).
    var isAdvertising: Bool { activity != nil }

    /// Looks again at the window and tab in front, once the change under way is through (a window
    /// closing is still key while it says so).
    func setNeedsRefresh() {
        guard !refreshing else { return }
        refreshing = true
        DispatchQueue.main.async { [self] in
            refreshing = false
            refresh()
        }
    }

    private func refresh() {
        let page = Self.page(in: AppDelegate.shared?.activeWindow)
        guard page != offered else { return }
        offered = page
        // A hidden test copy offers nothing to the devices of whoever is at this Mac.
        guard !DebugDriver.isHeadless else { return }
        guard let page else {
            activity?.invalidate()
            activity = nil
            return
        }
        let activity = self.activity ?? NSUserActivity(activityType: NSUserActivityTypeBrowsingWeb)
        activity.webpageURL = page
        self.activity = activity
        activity.becomeCurrent()
    }

    /// What a window would offer: the page of its tab in front, if it is one to offer.
    static func page(in window: BrowserWindowController?) -> URL? {
        guard let window, !window.state.isPrivate, let tab = window.state.activeTab, tab.agentOwnerID == nil,
              HistoryStore.isRecordable(tab.url), var parts = URLComponents(string: tab.url) else { return nil }
        parts.user = nil
        parts.password = nil
        return parts.url
    }

    /// A page handed over from another device: an http or https address, or nothing.
    static func received(_ activity: NSUserActivity) -> URL? {
        guard activity.activityType == NSUserActivityTypeBrowsingWeb, let url = activity.webpageURL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }
}
