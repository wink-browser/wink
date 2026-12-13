import AppKit
import Observation
import WinkEngine

/// A pending decision shown as a small card above the page: site permission
/// requests, agent consent requests and sign-in prompts share this one surface.
@MainActor
final class PromptRequest: Identifiable {
    struct Button {
        enum Role { case primary, normal, cancel }
        let title: String
        let role: Role
        let action: () -> Void
    }

    /// A line to fill in before answering (a name, a password, the answer to a page's prompt).
    @MainActor
    @Observable
    final class Field: Identifiable {
        enum Kind { case name, password, text }
        let id = UUID()
        let label: String
        let kind: Kind
        var text = ""

        init(label: String, kind: Kind) {
            self.label = label
            self.kind = kind
        }
    }

    let id = UUID()
    let symbol: String
    let title: String
    let message: String
    let isAgent: Bool
    /// The tab it is for: it shows while that tab is in front (see `shownPrompts`). A sign-in card moves to a
    /// tab in front that waits on the same answer, and to another tab waiting on it when its own closes.
    var tabID: UUID?
    let fields: [Field]
    let buttons: [Button]
    /// Runs when the prompt goes away unanswered (its tab closed), so whoever
    /// waits for the answer is not left waiting.
    let onDismiss: (() -> Void)?

    init(symbol: String, title: String, message: String, isAgent: Bool = false, tabID: UUID?,
         fields: [Field] = [], buttons: [Button], onDismiss: (() -> Void)? = nil) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.isAgent = isAgent
        self.tabID = tabID
        self.fields = fields
        self.buttons = buttons
        self.onDismiss = onDismiss
    }
}

/// Words to translate, the tab they were selected in, and the point in its
/// page (from the top left) that the translation popover points at.
struct PageTranslation: Equatable {
    let text: String
    let tabID: UUID
    let point: CGPoint
}

@MainActor
@Observable
final class BrowserWindowState {
    var tabs: [Tab] = []
    var activeTabID: UUID?
    let isPrivate: Bool
    var sidebarVisible: Bool
    var sidebarPeeking = false
    var agentPanelVisible = false
    var contentFullscreen = false
    var findBarVisible = false
    /// History › Show All History: the History view is over the page (HistoryBrowser).
    var historyShown = false
    /// Bookmarks › Show All Bookmarks: the Bookmarks view is over the page (BookmarksBrowser).
    var bookmarksShown = false
    /// View › Hide Distracting Items… is choosing parts of the page in front (HidePicker), and how many it hid.
    var hidePicking = false
    var hiddenThisTime = 0
    /// A word for a moment in the status bubble: "Zoom 125%" after a zoom
    /// while the address bar (which shows it otherwise) is off screen, "Added
    /// to Bookmarks" after ⌘D.
    var notice: String?
    var findQuery = ""
    var prompts: [PromptRequest] = []
    /// The agent pill's activity log is open.
    var agentLogExpanded = false
    /// Winky's welcome card is showing over this window.
    var welcomeVisible = false
    /// Winky's prompt bar floats over the page (⌘J).
    var winkyBarVisible = false
    var shieldsPopoverVisible = false
    /// The certificate warning shows the certificate and the way through.
    var failureDetailsVisible = false
    /// The downloads list is open under its button.
    var downloadsVisible = false
    var downloadsPopoverVisible = false
    /// A selection's "Translate “…”": the Mac's translation popover shows the
    /// words, pointing at where they were right-clicked (TranslationAnchorView).
    var translation: PageTranslation?
    /// Languages Translate Page needs, which the Mac is asked to download in this window (PageTranslator).
    var languageDownload: LanguageDownload?

    @ObservationIgnored let privateProfile: WinkProfile?

    init(isPrivate: Bool, sidebarVisible: Bool = WinkSettings.shared.sidebarVisible, privateProfile shared: WinkProfile? = nil) {
        self.isPrivate = isPrivate
        self.sidebarVisible = sidebarVisible
        // (A private window made for another's tab carries on with that window's profile.)
        privateProfile = isPrivate ? shared ?? WinkProfile.ephemeralProfile(withName: "Private") : nil
    }

    var activeTab: Tab? {
        guard let activeTabID else { return nil }
        return tabs.first { $0.id == activeTabID }
    }

    /// The cards on show: those of the tab in front, an agent's, and those of no tab. A card of a tab behind
    /// waits there for it, as in Chrome and Safari, and the tab says so (`Tab.hasWaitingCard`).
    var shownPrompts: [PromptRequest] {
        prompts.filter { $0.isAgent || $0.tabID == nil || $0.tabID == activeTabID }
    }

    var visibleTabs: [Tab] { tabs.filter { !$0.isClosing && !$0.closeRequested } }
    var pinnedTabs: [Tab] { visibleTabs.filter { $0.isPinned } }
    var userTabs: [Tab] { visibleTabs.filter { !$0.isPinned && $0.agentOwnerID == nil } }
    var agentTabs: [Tab] { visibleTabs.filter { !$0.isPinned && $0.agentOwnerID != nil } }

    /// Tabs in the order they appear in the sidebar (for ⌘1…⌘9 / ⌃Tab).
    var orderedTabs: [Tab] { pinnedTabs + userTabs + agentTabs }

    /// The same order with `tab` in its place even when it is on its way out
    /// and listed nowhere any more: to find who stands next to it.
    func orderedTabs(with tab: Tab) -> [Tab] {
        let shown = tabs.filter { $0.id == tab.id || (!$0.isClosing && !$0.closeRequested) }
        return shown.filter { $0.isPinned } + shown.filter { !$0.isPinned && $0.agentOwnerID == nil }
            + shown.filter { !$0.isPinned && $0.agentOwnerID != nil }
    }

    var defaultProfile: WinkProfile { privateProfile ?? WinkProfile.default }
}
