import AppKit
import WinkEngine

/// What sites asked to use (the camera, the microphone, the location, downloading several files…) and the
/// answers, kept as the card says, "for this session only": one answer per site and kind for a profile, in
/// all its windows, until Wink quits. A private window has a profile of its own, so its answers are its own.
///
/// Chromium keeps a card's answer for good, in the profile's content settings, and from then on answers the
/// site itself, without asking, after a relaunch too. So Wink clears those as it starts, and with any answer
/// forgotten here. (The camera's and the microphone's it never keeps: Wink answers those request by request.)
@MainActor @Observable
final class SitePermissions {
    static let shared = SitePermissions()

    struct Answer: Identifiable {
        let origin: String
        /// One kind.
        let kind: WinkPermissionKinds
        let allowed: Bool
        var id: String { "\(origin)|\(kind.rawValue)" }
        var host: String { Site.host(of: origin) }
    }

    /// A profile's answers, by origin, then kind (one bit each). The profile is held weakly, and checked: a
    /// private window's profile, made after another's has gone, can come at that one's address, and must not
    /// find its answers.
    private struct Kept {
        weak var profile: WinkProfile?
        var origins: [String: [UInt: Bool]] = [:]
    }
    private var byProfile: [ObjectIdentifier: Kept] = [:]

    private func origins(of profile: WinkProfile) -> [String: [UInt: Bool]] {
        guard let entry = byProfile[ObjectIdentifier(profile)], entry.profile === profile else { return [:] }
        return entry.origins
    }

    private func change(_ profile: WinkProfile, _ edit: (inout [String: [UInt: Bool]]) -> Void) {
        var origins = origins(of: profile)
        edit(&origins)
        byProfile[ObjectIdentifier(profile)] = Kept(profile: profile, origins: origins)
    }

    /// The answer to a request for all of `kinds`: refused if any of them was, allowed if each was, and nil
    /// (to be asked) otherwise. Seeing the screen is asked each time, as in Chrome and Safari: a page let see
    /// it once would see it again, unasked.
    func answer(_ kinds: WinkPermissionKinds, for origin: String, in profile: WinkProfile) -> Bool? {
        if kinds.contains(.screenCapture) { return nil }
        let given = Self.each(kinds).map { origins(of: profile)[origin]?[$0.rawValue] }
        if given.contains(false) { return false }
        return given.allSatisfy { $0 == true } ? true : nil
    }

    func remember(_ kinds: WinkPermissionKinds, allowed: Bool, for origin: String, in profile: WinkProfile) {
        change(profile) { origins in
            for kind in Self.each(kinds) where kind != .screenCapture { origins[origin, default: [:]][kind.rawValue] = allowed }
        }
    }

    /// The answers given to the sites `matches` names (by host) in the profile, in a steady order.
    func answers(where matches: (String) -> Bool, in profile: WinkProfile) -> [Answer] {
        origins(of: profile)
            .filter { matches(Site.host(of: $0.key)) }
            .flatMap { origin, kinds in
                kinds.map { Answer(origin: origin, kind: WinkPermissionKinds(rawValue: $0.key), allowed: $0.value) }
            }
            .sorted { ($0.origin, $0.kind.rawValue) < ($1.origin, $1.kind.rawValue) }
    }

    /// Forgets the answers given to those sites, here and in Chromium's content settings, so that they are
    /// asked again. (What a page was given already, a camera it has open, it keeps until it is loaded again.)
    func forget(where matches: @escaping (String) -> Bool, in profile: WinkProfile) {
        change(profile) { origins in origins = origins.filter { !matches(Site.host(of: $0.key)) } }
        Self.clearKept(in: profile, where: matches)
    }

    /// The shield's Ask Again: forgets the answers given to the tab's site, and loads its page again, which
    /// asks anew for what it needs.
    func askAgain(in tab: Tab) {
        let site = Site.registrableDomain(Site.host(of: tab.url))
        guard !site.isEmpty else { return }
        forget(where: { $0 == site || $0.hasSuffix("." + site) }, in: tab.profile)
        tab.reload()
    }

    /// Clears what Chromium keeps of the answers to the kinds Wink asks about, for the sites `matches` names
    /// (every site, when nil): as Wink starts, for those of an earlier session (and of a Wink that left them).
    static func clearKept(in profile: WinkProfile, where matches: ((String) -> Bool)? = nil) {
        for name in contentSettings {
            let preference = "profile.content_settings.exceptions.\(name)"
            guard let kept = profile.preferenceValue(forName: preference) as? [String: Any], !kept.isEmpty else { continue }
            let left = matches.map { matches in kept.filter { !matches(SiteEngagement.host(of: $0.key)) } } ?? [:]
            guard left.count != kept.count else { continue }
            var error: NSString?
            if !profile.setPreference(preference, value: left, error: &error) {
                NSLog("Wink: couldn't forget %@: %@", preference, error ?? "?")
            }
        }
    }

    /// The content settings Chromium keeps those answers in (with its count of cards set aside, which would
    /// refuse a site for a week by itself). Chromium reads one again when its preference changes.
    static let contentSettings = [
        "media_stream_camera", "media_stream_mic", "geolocation", "geolocation_with_options", "notifications",
        "clipboard", "midi_sysex", "midi", "storage_access", "top_level_storage_access", "local_network_access",
        "local_network", "loopback_network", "automatic_downloads", "permission_autoblocking_data",
    ]

    /// Development (DebugDriver `permissions-kept`): what Chromium keeps for those, "name origin,* setting".
    static func kept(in profile: WinkProfile) -> [String] {
        contentSettings.flatMap { name in
            ((profile.preferenceValue(forName: "profile.content_settings.exceptions.\(name)") as? [String: Any]) ?? [:])
                .map { key, value in "\(name) \(key) \((value as? [String: Any])?["setting"] ?? "-")" }
        }.sorted()
    }

    static func each(_ kinds: WinkPermissionKinds) -> [WinkPermissionKinds] {
        (0..<16).map { WinkPermissionKinds(rawValue: UInt(1) << $0) }.filter { kinds.contains($0) }
    }

    /// A kind's name, as the shield lists it.
    static func name(of kind: WinkPermissionKinds) -> String {
        switch kind {
        case .camera: "Camera"
        case .microphone: "Microphone"
        case .screenCapture: "Screen sharing"
        case .geolocation: "Location"
        case .notifications: "Notifications"
        case .clipboard: "Clipboard"
        case .MIDI: "MIDI devices"
        case .storageAccess: "Cookies across sites"
        case .localNetwork: "Local network"
        case .multipleDownloads: "Several downloads"
        default: "Other"
        }
    }
}
