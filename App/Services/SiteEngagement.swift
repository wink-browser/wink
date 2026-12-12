import AppKit
import WinkEngine

/// What Chromium keeps per site in the everyday profile's preferences besides
/// zoom: how much each site was used (site engagement: visits, time, typing)
/// and how often its media played (media engagement, which lets a site where
/// sound is often played start playing by itself). Each is a list of sites,
/// with when. Chromium forgets them when its own history is cleared, which
/// Wink never does (its history is its own), so Clear Browsing Data and Forget
/// This Site forget them here. They are content settings, which Chromium
/// reads again when their preference changes.
@MainActor
enum SiteEngagement {
    static let preferences = ["profile.content_settings.exceptions.site_engagement",
                              "profile.content_settings.exceptions.media_engagement"]

    /// Forgets the engagement of every site that `matches` (every site, when
    /// nil), or with `since`, of those used at that time or later.
    static func forget(where matches: ((String) -> Bool)? = nil, since: Date? = nil) {
        let profile = WinkProfile.default
        for name in preferences {
            guard let kept = profile.preferenceValue(forName: name) as? [String: Any], !kept.isEmpty else { continue }
            let left = kept.filter { key, value in
                !((matches?(host(of: key)) ?? true) && (since.map { ChromiumTime.of(value, at: $0) } ?? true))
            }
            guard left.count != kept.count else { continue }
            var error: NSString?
            if !profile.setPreference(name, value: left, error: &error) {
                NSLog("Wink: couldn't forget %@: %@", name, error ?? "?")
            }
        }
    }

    /// The host a content setting is kept for: "https://www.example.com:443,*"
    /// is www.example.com, "[*.]example.com,*" is example.com.
    static func host(of key: String) -> String {
        var primary = key.split(separator: ",", maxSplits: 1).first.map(String.init) ?? key
        if primary.hasPrefix("[*.]") { primary.removeFirst(4) }
        return URLComponents(string: primary)?.host ?? primary
    }

    /// Development (DebugDriver `state`): the sites with an engagement kept, for either.
    static var keptHosts: [String] {
        let profile = WinkProfile.default
        let keys = preferences.flatMap { (profile.preferenceValue(forName: $0) as? [String: Any] ?? [:]).keys }
        return Set(keys.map(host(of:))).sorted()
    }
}

/// The times Chromium keeps with a preference's entries: "last_modified", a
/// string of microseconds since 1601.
enum ChromiumTime {
    static func date(_ value: Any?) -> Date? {
        let micro: Double?
        switch value {
        case let text as String: micro = Double(text)
        case let number as NSNumber: micro = number.doubleValue
        default: micro = nil
        }
        return micro.map { Date(timeIntervalSince1970: $0 / 1_000_000 - 11_644_473_600) }
    }

    /// Whether an entry was last changed at `date` or later (one with no time
    /// is taken as older).
    static func of(_ entry: Any?, at date: Date) -> Bool {
        guard let modified = Self.date((entry as? [String: Any])?["last_modified"]) else { return false }
        return modified >= date
    }
}
