import Foundation
import Observation

enum SearchEngine: String, CaseIterable, Identifiable {
    case duckDuckGo, kagi, brave, startpage, ecosia, google, bing

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .duckDuckGo: "DuckDuckGo"
        case .kagi: "Kagi"
        case .brave: "Brave Search"
        case .startpage: "Startpage"
        case .ecosia: "Ecosia"
        case .google: "Google"
        case .bing: "Bing"
        }
    }

    func searchURL(for query: String) -> String {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? query
        switch self {
        case .duckDuckGo: return "https://duckduckgo.com/?q=\(q)"
        case .kagi: return "https://kagi.com/search?q=\(q)"
        case .brave: return "https://search.brave.com/search?q=\(q)"
        case .startpage: return "https://www.startpage.com/do/search?q=\(q)"
        case .ecosia: return "https://www.ecosia.org/search?q=\(q)"
        case .google: return "https://www.google.com/search?q=\(q)"
        case .bing: return "https://www.bing.com/search?q=\(q)"
        }
    }

    /// How every page of the engine's results starts (its search address up to the query): such pages say
    /// what was searched, so they're never offered as a site visited often.
    var resultsPrefix: String {
        let address = searchURL(for: "")
        guard let query = address.range(of: "q=", options: .backwards) else { return address }
        return String(address[..<query.lowerBound])
    }

    /// Where the engine suggests searches for what's being typed, the way
    /// browsers ask (OpenSearch's suggestions: `["text", ["suggestion", …]]`).
    /// Each is one the engine names for this itself (Firefox asks the same),
    /// over HTTPS. Google's is asked for suggestions of searches alone
    /// (Chrome's kind mixes in addresses, told apart only by a field beside them).
    func suggestionsURL(for query: String) -> String {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? query
        switch self {
        case .duckDuckGo: return "https://duckduckgo.com/ac/?q=\(q)&type=list"
        case .kagi: return "https://kagi.com/api/autosuggest?q=\(q)"
        case .brave: return "https://search.brave.com/api/suggest?q=\(q)"
        case .startpage: return "https://www.startpage.com/osuggestions?q=\(q)"
        case .ecosia: return "https://ac.ecosia.org/autocomplete?q=\(q)&type=list"
        case .google: return "https://suggestqueries.google.com/complete/search?client=firefox&q=\(q)"
        case .bing: return "https://www.bing.com/osjson.aspx?query=\(q)"
        }
    }
}

/// Where a window's tabs live.
enum TabPlacement: String, CaseIterable, Identifiable {
    /// A vertical list in the sidebar, beside the page.
    case left
    /// A strip above the page, under the address bar.
    case top

    var id: String { rawValue }
}

enum AgentEngineKind: String, CaseIterable, Identifiable {
    /// Wink's built-in agent talking to the Anthropic API with the user's key.
    case claudeAPI
    /// The user's local Claude Code CLI, with Wink attached as an MCP server.
    case claudeCode

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .claudeAPI: "Claude"
        case .claudeCode: "Claude Code"
        }
    }
}

enum AgentBrowsingProfile: String, CaseIterable, Identifiable {
    /// Agent-opened tabs get a fresh in-memory profile: no cookies, no logins.
    case isolated
    /// Agent-opened tabs share the user's profile (signed-in sessions).
    case shared

    var id: String { rawValue }
}

/// When Wink asks before an agent sends, buys, deletes, or connects.
enum AgentConfirmMode: String, CaseIterable, Identifiable {
    /// Ask the first time per site; the answer lasts for that agent session.
    case oncePerSite
    case always
    case never

    var id: String { rawValue }
}

extension CharacterSet {
    static let urlQueryValueAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "&+=?#")
        return set
    }()
}

/// User preferences, persisted to UserDefaults. Defaults are privacy-first.
@Observable
final class WinkSettings: @unchecked Sendable {
    static let shared = WinkSettings()

    @ObservationIgnored private let defaults = UserDefaults.standard

    // General
    var searchEngine: SearchEngine { didSet { save(searchEngine.rawValue, "searchEngine") } }
    var restoreSession: Bool { didSet { save(restoreSession, "restoreSession") } }
    /// The address bar offers to translate a page in a language you don't read (PageTranslator). View › Translate
    /// Page works either way.
    var offerTranslation: Bool { didSet { save(offerTranslation, "offerTranslation") } }
    var tabPlacement: TabPlacement { didSet { save(tabPlacement.rawValue, "tabPlacement") } }
    var sidebarVisible: Bool { didSet { save(sidebarVisible, "sidebarVisible") } }
    var sidebarWidth: Double { didSet { save(sidebarWidth, "sidebarWidth") } }
    var agentPanelWidth: Double { didSet { save(agentPanelWidth, "agentPanelWidth") } }

    // Privacy
    var blockTrackers: Bool { didSet { save(blockTrackers, "blockTrackers") } }
    var httpsUpgrades: Bool { didSet { save(httpsUpgrades, "httpsUpgrades") } }
    var globalPrivacyControl: Bool { didSet { save(globalPrivacyControl, "globalPrivacyControl") } }
    var blockThirdPartyCookies: Bool { didSet { save(blockThirdPartyCookies, "blockThirdPartyCookies") } }
    var searchSuggestions: Bool { didSet { save(searchSuggestions, "searchSuggestions") } }
    /// The sites visited most, offered in the new tab bar (⌘T) before anything is typed (`HistoryStore.frequentSites`).
    var frequentSites: Bool { didSet { save(frequentSites, "frequentSites") } }
    /// Edit › Spelling and Grammar › Check Spelling While Typing.
    var checkSpellingWhileTyping: Bool { didSet { save(checkSpellingWhileTyping, "checkSpellingWhileTyping") } }
    var shieldsDownSites: [String] { didSet { save(shieldsDownSites, "shieldsDownSites") } }
    /// Sites that may open windows by themselves (see PopupBlocking).
    var popupSites: [String] { didSet { save(popupSites, "popupSites") } }
    /// The same, said in a private window: kept until Wink quits, never written down.
    var privatePopupSites: Set<String> = []
    var historyRetentionDays: Int { didSet { save(historyRetentionDays, "historyRetentionDays") } }
    /// The folder downloads go to; empty for the Downloads folder (DownloadManager.folder).
    var downloadFolder: String { didSet { save(downloadFolder, "downloadFolder") } }
    /// Ask where to save each download, in a save panel (DownloadAsking).
    var askForEachDownload: Bool { didSet { save(askForEachDownload, "askForEachDownload") } }
    /// The smallest font size a page's text is shown at, in CSS pixels (0: any size), as Safari's and Chrome's
    /// settings have it.
    var minimumFontSize: Int { didSet { save(minimumFontSize, "minimumFontSize") } }
    /// The zoom every site shows unless you zoomed it yourself, in percent (PageZoom), as Safari's and Chrome's
    /// settings have it.
    var pageZoom: Int { didSet { save(pageZoom, "pageZoom") } }

    // Performance
    /// Minutes of inactivity before a background tab is put to sleep (0 = never).
    var tabSleepMinutes: Int { didSet { save(tabSleepMinutes, "tabSleepMinutes") } }
    /// Reader's own zoom, in percent: the same for every article (ReaderZoom).
    var readerZoom: Int { didSet { save(readerZoom, "readerZoom") } }

    // Agents
    var agentEngine: AgentEngineKind { didSet { save(agentEngine.rawValue, "agentEngine") } }
    var claudeModel: String { didSet { save(claudeModel, "claudeModel") } }
    var claudeCodePath: String { didSet { save(claudeCodePath, "claudeCodePath") } }
    var claudeCodeWorkingDirectory: String { didSet { save(claudeCodeWorkingDirectory, "claudeCodeWorkingDirectory") } }
    var mcpServerEnabled: Bool { didSet { save(mcpServerEnabled, "mcpServerEnabled") } }
    var agentBrowsingProfile: AgentBrowsingProfile { didSet { save(agentBrowsingProfile.rawValue, "agentBrowsingProfile") } }
    var allowAgentJavaScript: Bool { didSet { save(allowAgentJavaScript, "allowAgentJavaScript") } }
    /// Sites agents may never read or act on (banking, password managers, ...).
    var agentProtectedSites: [String] { didSet { save(agentProtectedSites, "agentProtectedSites") } }
    /// MCP clients the user chose to always allow (by client name).
    var trustedAgentClients: [String] { didSet { save(trustedAgentClients, "trustedAgentClients") } }
    /// Guardrail: confirm consequential actions (send, buy, delete, connect).
    var agentConfirmMode: AgentConfirmMode { didSet { save(agentConfirmMode.rawValue, "agentConfirmMode") } }
    /// Guardrail: check in with the user after this many consequential actions
    /// on one site within an hour (0 = never).
    var agentHourlyLimit: Int { didSet { save(agentHourlyLimit, "agentHourlyLimit") } }
    /// Clicking or typing into a page an agent is driving pauses the agent.
    var agentPauseOnTakeover: Bool { didSet { save(agentPauseOnTakeover, "agentPauseOnTakeover") } }
    /// Show the agent's cursor and target highlights on the page.
    var agentShowCursor: Bool { didSet { save(agentShowCursor, "agentShowCursor") } }
    /// The on-page activity pill is collapsed to its orb.
    var agentPillMinimized: Bool { didSet { save(agentPillMinimized, "agentPillMinimized") } }
    /// Listen to Page's speed (1 is the voice's own).
    var listenSpeed: Double { didSet { save(listenSpeed, "listenSpeed") } }

    // Updates & onboarding
    /// Ask wink.minnebo.ai once a day whether a newer Wink exists.
    var checkForUpdates: Bool { didSet { save(checkForUpdates, "checkForUpdates") } }
    /// Add anonymous counts (version, macOS, active this week/month) to that check.
    var shareUsageCounts: Bool { didSet { save(shareUsageCounts, "shareUsageCounts") } }
    var onboardingComplete: Bool { didSet { save(onboardingComplete, "onboardingComplete") } }

    private init() {
        let d = UserDefaults.standard
        searchEngine = SearchEngine(rawValue: d.string(forKey: "searchEngine") ?? "") ?? .duckDuckGo
        restoreSession = d.object(forKey: "restoreSession") as? Bool ?? true
        offerTranslation = d.object(forKey: "offerTranslation") as? Bool ?? true
        tabPlacement = TabPlacement(rawValue: d.string(forKey: "tabPlacement") ?? "") ?? .left
        sidebarVisible = d.object(forKey: "sidebarVisible") as? Bool ?? true
        sidebarWidth = d.object(forKey: "sidebarWidth") as? Double ?? 248
        agentPanelWidth = d.object(forKey: "agentPanelWidth") as? Double ?? 380

        blockTrackers = d.object(forKey: "blockTrackers") as? Bool ?? true
        httpsUpgrades = d.object(forKey: "httpsUpgrades") as? Bool ?? true
        globalPrivacyControl = d.object(forKey: "globalPrivacyControl") as? Bool ?? true
        blockThirdPartyCookies = d.object(forKey: "blockThirdPartyCookies") as? Bool ?? true
        searchSuggestions = d.object(forKey: "searchSuggestions") as? Bool ?? false
        frequentSites = d.object(forKey: "frequentSites") as? Bool ?? true
        checkSpellingWhileTyping = d.object(forKey: "checkSpellingWhileTyping") as? Bool ?? true
        shieldsDownSites = d.stringArray(forKey: "shieldsDownSites") ?? []
        popupSites = d.stringArray(forKey: "popupSites") ?? []
        historyRetentionDays = d.object(forKey: "historyRetentionDays") as? Int ?? 90
        downloadFolder = d.string(forKey: "downloadFolder") ?? ""
        askForEachDownload = d.object(forKey: "askForEachDownload") as? Bool ?? false
        minimumFontSize = d.object(forKey: "minimumFontSize") as? Int ?? 0
        pageZoom = (d.object(forKey: "pageZoom") as? Int).flatMap { PageZoom.choices.contains($0) ? $0 : nil } ?? 100

        tabSleepMinutes = d.object(forKey: "tabSleepMinutes") as? Int ?? 30
        readerZoom = (d.object(forKey: "readerZoom") as? Int).flatMap { ReaderZoom.steps.contains($0) ? $0 : nil } ?? 100

        agentEngine = AgentEngineKind(rawValue: d.string(forKey: "agentEngine") ?? "") ?? .claudeCode
        claudeModel = d.string(forKey: "claudeModel") ?? "claude-opus-5-5"
        claudeCodePath = d.string(forKey: "claudeCodePath") ?? ""
        claudeCodeWorkingDirectory = d.string(forKey: "claudeCodeWorkingDirectory")
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        mcpServerEnabled = d.object(forKey: "mcpServerEnabled") as? Bool ?? true
        agentBrowsingProfile = AgentBrowsingProfile(rawValue: d.string(forKey: "agentBrowsingProfile") ?? "") ?? .isolated
        allowAgentJavaScript = d.object(forKey: "allowAgentJavaScript") as? Bool ?? false
        agentProtectedSites = d.stringArray(forKey: "agentProtectedSites") ?? [
            "1password.com", "bitwarden.com", "lastpass.com", "dashlane.com", "proton.me",
        ]
        trustedAgentClients = d.stringArray(forKey: "trustedAgentClients") ?? []
        agentConfirmMode = AgentConfirmMode(rawValue: d.string(forKey: "agentConfirmMode") ?? "") ?? .oncePerSite
        agentHourlyLimit = d.object(forKey: "agentHourlyLimit") as? Int ?? 30
        agentPauseOnTakeover = d.object(forKey: "agentPauseOnTakeover") as? Bool ?? true
        agentShowCursor = d.object(forKey: "agentShowCursor") as? Bool ?? true
        agentPillMinimized = d.object(forKey: "agentPillMinimized") as? Bool ?? false
        listenSpeed = d.object(forKey: "listenSpeed") as? Double ?? 1
        checkForUpdates = d.object(forKey: "checkForUpdates") as? Bool ?? true
        shareUsageCounts = d.object(forKey: "shareUsageCounts") as? Bool ?? true
        onboardingComplete = d.object(forKey: "onboardingComplete") as? Bool ?? false
    }

    private func save(_ value: Any, _ key: String) {
        defaults.set(value, forKey: key)
    }

    func isShieldsDown(for host: String) -> Bool {
        let site = Site.registrableDomain(host)
        return shieldsDownSites.contains(site)
    }

    func isAgentProtected(host: String) -> Bool {
        let site = Site.registrableDomain(host)
        return agentProtectedSites.contains { site == $0 || host.hasSuffix("." + $0) || host == $0 }
    }
}
