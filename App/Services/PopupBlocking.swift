import Foundation

/// Windows a page opens by itself, with no click behind them.
///
/// Wink holds them back (Tab's createWebViewForPopup) and says so in the
/// address bar, where each can still be opened (PopupButton). A site the user
/// trusts with them can be let through for good; said in a private window,
/// that lasts until Wink quits and is never written down.
@MainActor
enum PopupBlocking {
    /// How many held-back windows a page's list keeps.
    static let remembered = 20

    static func allows(_ host: String, isPrivate: Bool) -> Bool {
        let site = Site.registrableDomain(host)
        guard !site.isEmpty else { return false }
        let settings = WinkSettings.shared
        return settings.popupSites.contains(site) || (isPrivate && settings.privatePopupSites.contains(site))
    }

    /// Whether the site is on the list in Settings (and not just let through
    /// in a private window, until Wink quits).
    static func alwaysAllows(_ host: String) -> Bool {
        let site = Site.registrableDomain(host)
        return !site.isEmpty && WinkSettings.shared.popupSites.contains(site)
    }

    static func setAllowed(_ allowed: Bool, for host: String, isPrivate: Bool) {
        let site = Site.registrableDomain(host)
        guard !site.isEmpty else { return }
        let settings = WinkSettings.shared
        if isPrivate {
            if allowed { settings.privatePopupSites.insert(site) } else { settings.privatePopupSites.remove(site) }
            // (A private window changes nothing that is written down: a site on
            // the list in Settings stays there, and the popover says so.)
            return
        }
        var sites = settings.popupSites
        if allowed { if !sites.contains(site) { sites.append(site) } } else { sites.removeAll { $0 == site } }
        settings.popupSites = sites
    }

    /// Whether "Open" can still show a window that was held back: only a web
    /// address stands on its own in a tab.
    static func canOpen(_ address: String) -> Bool {
        let lower = address.lowercased()
        return lower.hasPrefix("https://") || lower.hasPrefix("http://")
    }

    static func summary(_ count: Int) -> String {
        count == 1 ? "Pop-up blocked" : "\(count) pop-ups blocked"
    }
}
