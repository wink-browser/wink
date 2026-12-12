import Foundation

/// What a page asks of whoever is looking at it: alert(), confirm(), prompt(),
/// and "leave?" when it is closed, left or reloaded with changes it calls
/// unsaved.
///
/// Wink shows these itself, in a card that belongs to the page's tab
/// (BrowserWindowController.tab(_:asks:)). Only the tab in front shows its
/// question; a tab behind waits with a mark on it and takes nobody's
/// attention; the rest of the window stays in use meanwhile. From a page's
/// second question on, the card offers to silence the page. The engine never
/// shows a dialog of its own (WinkWebViewDelegate, javaScriptDialogOpened).
struct PageDialog {
    enum Kind {
        case alert, confirm, prompt
        /// The page is being closed or left, or reloaded, and says it has unsaved changes.
        case leave, reload

        /// Something the page says by itself, as against a question about the user's own doing.
        var isThePagesOwn: Bool { self == .alert || self == .confirm || self == .prompt }
    }

    let kind: Kind
    let message: String
    /// What a prompt's line starts out with.
    let defaultText: String
    /// Where the frame that asks comes from: not always the page's own site.
    let origin: String

    /// `type` as the engine names it.
    init(type: String, message: String, defaultText: String, origin: String) {
        switch type {
        case "confirm": kind = .confirm
        case "prompt": kind = .prompt
        case "beforeunload": kind = .leave
        case "beforereload": kind = .reload
        default: kind = .alert
        }
        self.message = message
        self.defaultText = defaultText
        self.origin = origin
    }

    /// The most of a page's message a card shows: a page can say megabytes.
    static let longest = 600

    /// Who asks. A frame inside the page can ask too, and it may come from
    /// somewhere else (an advertisement, an embedded player): then the card
    /// names where from, and not the site in the address bar. A frame with no
    /// address of its own (about:blank, srcdoc, data:, blob:) was put there by
    /// somebody inside the page, and the engine doesn't say by whom: that one
    /// isn't lent the page's name either.
    func title(page: String) -> String {
        switch kind {
        case .leave: return "Leave this page?"
        case .reload: return "Reload this page?"
        case .alert, .confirm, .prompt:
            let site = Self.short(Site.host(of: page))
            let asker = Self.short(Site.host(of: origin))
            if !asker.isEmpty, asker != site { return "An embedded page from \(asker) says" }
            if asker.isEmpty, !site.isEmpty { return "An embedded page says" }
            return "\(site.isEmpty ? "This page" : site) says"
        }
    }

    private static func short(_ host: String) -> String {
        host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// What the card says under its title. A page's words for "leave?" are not
    /// shown, as in every browser: they were used to frighten people into staying.
    var shown: String {
        switch kind {
        case .leave, .reload: return "Changes you made may not be saved."
        case .alert, .confirm, .prompt:
            let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.count > Self.longest ? text.prefix(Self.longest - 1) + "…" : text
        }
    }
}
