import Foundation
import WinkEngine

enum Site {
    /// eTLD+1, e.g. "news.bbc.co.uk" -> "bbc.co.uk".
    static func registrableDomain(_ host: String) -> String {
        WinkContentBlocker.registrableDomain(forHost: host.lowercased())
    }

    static func host(of urlString: String) -> String {
        URLComponents(string: urlString)?.host?.lowercased() ?? ""
    }

    /// A site on this Mac that a developer is building: localhost, loopback
    /// addresses, and the reserved .localhost / .test names.
    static func isLocalDevelopment(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h.isEmpty { return false }
        if h == "localhost" || h == "::1" || h == "0.0.0.0" || h.hasPrefix("127.") { return true }
        return h.hasSuffix(".localhost") || h.hasSuffix(".test")
    }
}

enum URLInput {
    /// What typed text means: the address, and whether its "https" is Wink's.
    struct Resolved: Equatable {
        let url: String
        /// True for a bare name ("example.com"), which Wink takes to be an
        /// https site. A tab then tries HTTPS first and falls back to plain
        /// http only where the site has none (Tab.load).
        var schemeAssumed = false
    }

    /// Turns omnibox text into a URL: explicit URLs, bare hostnames, local
    /// addresses, or a search on the user's search engine.
    static func resolve(_ raw: String, searchEngine: SearchEngine) -> String {
        resolution(raw, searchEngine: searchEngine).url
    }

    static func resolution(_ raw: String, searchEngine: SearchEngine) -> Resolved {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return Resolved(url: "") }

        let lower = text.lowercased()
        let explicitSchemes = ["http://", "https://", "file://", "about:", "view-source:", "data:", "chrome://", "blob:"]
        if explicitSchemes.contains(where: { lower.hasPrefix($0) }) { return Resolved(url: text) }

        if text.contains(" ") { return Resolved(url: searchEngine.searchURL(for: text)) }

        if lower.hasPrefix("localhost") || lower.hasPrefix("127.0.0.1") || lower.hasPrefix("[::1]") ||
            lower.hasPrefix("0.0.0.0") {
            return Resolved(url: "http://" + text)
        }
        // host:port (e.g. "myapp.test:3000", "192.168.1.10:8080") — keep http for local dev.
        if let colon = text.firstIndex(of: ":"), Int(text[text.index(after: colon)...].prefix { $0.isNumber }) != nil {
            return Resolved(url: "http://" + text)
        }
        if looksLikeHost(text) { return Resolved(url: "https://" + text, schemeAssumed: true) }
        return Resolved(url: searchEngine.searchURL(for: text))
    }

    static func looksLikeHost(_ text: String) -> Bool {
        let hostPart = text.split(separator: "/", maxSplits: 1).first.map(String.init) ?? text
        guard hostPart.contains("."), !hostPart.hasPrefix("."), !hostPart.hasSuffix(".") else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_:"))
        guard hostPart.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        let tld = hostPart.split(separator: ".").last.map(String.init) ?? ""
        let tldLetters = tld.split(separator: ":").first.map(String.init) ?? tld
        return tldLetters.count >= 2 && tldLetters.allSatisfy { $0.isLetter } || isIPv4(hostPart)
    }

    static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ":").first?.split(separator: ".") ?? []
        return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
    }

    /// The address without a name and password written into it
    /// ("https://name:secret@site/page" becomes "https://site/page"). The
    /// engine keeps them for its own page (the sign-in, Back); nothing Wink
    /// keeps, shows or hands on has them, as in Chrome.
    static func withoutCredentials(_ address: String) -> String {
        guard let schemeEnd = address.range(of: "://"),
              ["http", "https", "ws", "wss", "ftp"].contains(address[..<schemeEnd.lowerBound].lowercased()) else { return address }
        let rest = address[schemeEnd.upperBound...]
        let authorityEnd = rest.firstIndex(where: { "/?#\\".contains($0) }) ?? rest.endIndex
        guard let at = rest[..<authorityEnd].lastIndex(of: "@") else { return address }
        return String(address[..<schemeEnd.upperBound]) + rest[rest.index(after: at)...]
    }

    /// `text` with the name and password written into `address` taken out
    /// wherever the address's start appears with them: a saved page names its
    /// own address, and that of each part of it, as the engine has them.
    static func withoutCredentials(_ text: String, writtenIn address: String) -> String {
        guard let schemeEnd = address.range(of: "://") else { return text }
        let rest = address[schemeEnd.upperBound...]
        let start = String(address[..<(rest.firstIndex(where: { "/?#\\".contains($0) }) ?? rest.endIndex)])
        let bare = withoutCredentials(start)
        return bare == start ? text : text.replacingOccurrences(of: start, with: bare)
    }

    /// Compact, human-friendly display ("github.com/anthropics").
    static func display(_ urlString: String) -> String {
        guard let components = URLComponents(string: urlString), let host = components.host else {
            return urlString
        }
        var display = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let path = components.path
        if path.count > 1 { display += path }
        return display
    }
}
