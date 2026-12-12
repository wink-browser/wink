import AppKit

/// Links that belong to another app: mailto:, tel:, a chat or notes app's own
/// kind of address ("tg://…", "notion://…", "webcal://…").
///
/// The engine opens none of them: it hands each to the app, and the page stays
/// as it is. A click on one of the kinds everyone knows goes to the Mac at
/// once. For any other kind, and for a page that goes there by itself, Wink
/// asks first, naming the app (BrowserWindowController.tab(_:openInAnotherApp:origin:askedBy:)).
/// Kinds that reach into the Mac itself, and kinds no app here opens, go nowhere.
@MainActor
enum ExternalLinks {
    /// Opened without asking, at the user's own click or from an address they
    /// gave: mail, calls and messages, maps, and the apps people follow links
    /// into every day. These are the kinds Wink has always opened. Any other
    /// kind asks first.
    static let known: Set<String> = [
        "mailto", "tel", "sms", "facetime", "facetime-audio", "maps", "zoommtg", "zoomus",
        "msteams", "slack", "spotify", "vscode", "cursor", "claude", "itms-apps", "x-apple.systempreferences",
    ]

    /// Never handed over, whatever is installed: Chromium's own list of kinds
    /// that reach into the computer, and the kinds a browser shows itself.
    static let never: Set<String> = [
        "afp", "disk", "disks", "hcp", "ie.http", "mk", "ms-help", "nntp", "res", "shell", "vbscript", "vnd.ms.radio",
        "http", "https", "file", "about", "data", "blob", "javascript", "view-source", "chrome", "devtools",
    ]

    /// The name of the app that opens this link on this Mac, if any does
    /// (other than Wink). A test names its own.
    static var appName: (URL) -> String? = { url in
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url),
              app.standardizedFileURL.path != Bundle.main.bundleURL.standardizedFileURL.path else { return nil }
        let name = FileManager.default.displayName(atPath: app.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    /// Hands the link to the Mac. (A test's hidden Wink only writes it down:
    /// it opens nothing on the Mac of whoever is sitting there.)
    static var open: (URL) -> Void = { url in NSWorkspace.shared.open(url) }

    /// The link as a prompt shows it: whole if short, else its beginning.
    static func shown(_ link: String) -> String {
        link.count > 90 ? link.prefix(89) + "…" : link
    }
}
