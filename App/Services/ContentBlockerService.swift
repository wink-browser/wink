import AppKit
import WinkEngine

/// Keeps the engine's network protections in sync with the user's settings.
@MainActor
final class ContentBlockerService {
    static let shared = ContentBlockerService()

    func start() {
        apply()
        if let rules = WinkPaths.shared.bundledBlocklist, FileManager.default.fileExists(atPath: rules.path) {
            WinkContentBlocker.loadRules(fromFile: rules.path) { count in
                NSLog("[wink] content blocker ready: %ld rules", count)
            }
        }
    }

    func apply() {
        let settings = WinkSettings.shared
        WinkContentBlocker.blockingEnabled = settings.blockTrackers
        WinkContentBlocker.httpsUpgradesEnabled = settings.httpsUpgrades
        WinkContentBlocker.globalPrivacyControlEnabled = settings.globalPrivacyControl
        WinkContentBlocker.setAllowlistedSites(settings.shieldsDownSites)
    }

    /// Applies cookie preferences to live profiles after a settings change.
    func applyProfilePreferences(to profiles: [WinkProfile]) {
        let preferences = PrivacyPreferences.chromiumPreferences(for: WinkSettings.shared)
        // ...and to the profiles still to come (a private window opened later).
        EngineConfiguration.current?.profilePreferences = preferences
        for profile in profiles {
            for (name, value) in preferences {
                var error: NSString?
                _ = profile.setPreference(name, value: value, error: &error)
            }
        }
    }

    func setShields(_ on: Bool, for host: String) {
        let site = Site.registrableDomain(host)
        var sites = WinkSettings.shared.shieldsDownSites
        if on { sites.removeAll { $0 == site } } else if !sites.contains(site) { sites.append(site) }
        WinkSettings.shared.shieldsDownSites = sites
        apply()
    }

    /// Deletes everything Wink knows about a site: cookies, storage, history,
    /// closed tabs, icon, zoom, the engine's records of it, and the caches.
    func forget(site: String, tab: Tab) {
        let alert = NSAlert()
        alert.messageText = "Forget \(site)?"
        alert.informativeText = "Wink will delete this site's cookies, storage, cache and history, and forget what you let it use. You'll be signed out."
        alert.addButton(withTitle: "Forget")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        forgetNow(site: site, tab: tab)
    }

    /// The forgetting itself, without the question.
    func forgetNow(site: String, tab: Tab) {
        let matches: (String) -> Bool = { $0 == site || $0.hasSuffix("." + site) }
        tab.profile.deleteCookies(forDomain: site) { _ in }
        // Storage is kept per origin: the page's own, the usual ones, and every
        // one of the site's the history knows (subdomains and ports too),
        // read before its visits go.
        var origins = [PrivacyActions.originOf(tab.url)]
        for origin in ["https://\(site)", "https://www.\(site)", "http://\(site)", "http://www.\(site)"]
            + HistoryStore.shared.origins(ofSite: site) where !origins.contains(origin) {
            origins.append(origin)
        }
        HistoryStore.shared.deleteSite(site)
        RecentlyClosed.shared.forget(where: matches)
        DownloadManager.shared.clearFinished { matches($0.site) }  // (off the list; the files stay)
        PrivacyActions.forgetTabHistory { matches(Site.host(of: $0.url)) }
        FaviconCache.shared.forget(where: matches)
        SiteZoom.forget(where: matches)
        HiddenItems.shared.forget(where: matches)
        SiteEngagement.forget(where: matches)
        PrivacyReport.shared.forget(where: matches)
        SitePermissions.shared.forget(where: matches, in: tab.profile)
        // The caches can't be cleared by site, so they go whole (which costs
        // other sites a download, nothing more), with the engine's compiled
        // copies of scripts, which name them.
        tab.profile.clearBrowsingData(.cache) {}
        Task { @MainActor in
            for origin in origins {
                _ = try? await tab.cdp.send("Storage.clearDataForOrigin", ["origin": origin, "storageTypes": "all"])
            }
            _ = try? await tab.cdp.send("Network.clearBrowserCache")
            tab.reload()
        }
    }

    static func isLocal(_ url: String) -> Bool {
        let host = Site.host(of: url)
        return host == "localhost" || host.hasSuffix(".localhost") || host.hasPrefix("127.") || host.hasSuffix(".local")
            || host.hasSuffix(".test") || !host.contains(".")
    }
}
