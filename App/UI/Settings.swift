import AppKit
import SwiftUI
import WinkEngine

@MainActor
enum SettingsWindow {
    static func make() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Wink Settings"
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.isRestorable = false  // (see BrowserWindowController)
        window.contentView = NSHostingView(rootView: SettingsView())
        return window
    }
}

/// Which Settings tab shows (so other places can open a specific one).
@MainActor
@Observable
final class SettingsNavigation {
    static let shared = SettingsNavigation()
    var tab = "general"
}

struct SettingsView: View {
    @Bindable private var navigation = SettingsNavigation.shared

    var body: some View {
        TabView(selection: $navigation.tab) {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }.tag("general")
            PrivacySettings().tabItem { Label("Privacy", systemImage: "hand.raised") }.tag("privacy")
            AgentSettings().tabItem { Label("Agents", systemImage: "sparkles") }.tag("agents")
            PerformanceSettings().tabItem { Label("Performance", systemImage: "gauge.with.dots.needle.67percent") }.tag("performance")
            AboutSettings().tabItem { Label("About", systemImage: "info.circle") }.tag("about")
        }
        .frame(width: 640, height: 560)
    }
}

struct GeneralSettings: View {
    @Bindable var settings = WinkSettings.shared
    @Bindable var profile = Profile.shared
    @State private var defaultBrowserMessage = ""

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    ProfileAvatar(size: 52)
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("Name", text: $profile.name, prompt: Text("Your name"))
                        HStack(spacing: 12) {
                            Button(profile.photo == nil ? "Add Photo…" : "Change Photo…") { profile.choosePhoto() }
                            if profile.photo != nil { Button("Remove Photo") { profile.removePhoto() } }
                        }
                        .controlSize(.small)
                    }
                }
            } header: {
                Text("Profile")
            } footer: {
                Text("Your profile stays on this Mac; there is no account. Winky uses your first name when you chat with her.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("Tabs", selection: $settings.tabPlacement) {
                Text("On the left").tag(TabPlacement.left)
                Text("On top").tag(TabPlacement.top)
            }
            Picker("Search engine", selection: $settings.searchEngine) {
                ForEach(SearchEngine.allCases) { Text($0.displayName).tag($0) }
            }
            Toggle("Reopen tabs from last session", isOn: $settings.restoreSession)
            if PageTranslator.isAvailable {
                Toggle("Offer to translate pages in other languages", isOn: $settings.offerTranslation)
                    .help("A page in a language you don't read shows a button in the address bar that translates it, "
                          + "on your Mac. View › Translate Page works either way.")
            }
            LabeledContent("Default browser") {
                VStack(alignment: .trailing, spacing: 4) {
                    Button("Make Wink the Default Browser") { makeDefault() }
                    if !defaultBrowserMessage.isEmpty {
                        Text(defaultBrowserMessage).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                Picker("Page zoom", selection: $settings.pageZoom) {
                    ForEach(PageZoom.choices, id: \.self) { Text("\($0)%").tag($0) }
                }
                Picker("Smallest font size", selection: $settings.minimumFontSize) {
                    Text("Any size").tag(0)
                    Divider()
                    ForEach([9, 10, 11, 12, 14, 18, 24], id: \.self) { Text("\($0)").tag($0) }
                }
            } footer: {
                Text("Every site shows at this zoom, except those you zoom yourself. "
                     + "Text smaller than the smallest font size is shown at that size, in pages loaded from then on.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Downloads") {
                LabeledContent("Save downloads to") {
                    HStack(spacing: 6) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: downloadFolder.path))
                            .resizable().frame(width: 16, height: 16)
                        Text(FileManager.default.displayName(atPath: downloadFolder.path))
                        Button("Change…") { chooseDownloadFolder() }
                            .controlSize(.small)
                    }
                }
                Toggle("Ask where to save each download", isOn: $settings.askForEachDownload)
            }
        }
        .formStyle(.grouped)
        // (Chromium keeps a download there while it waits to be told its place.)
        .onChange(of: settings.downloadFolder) { AppDelegate.shared?.applyProfilePreferences() }
        .onChange(of: settings.minimumFontSize) { AppDelegate.shared?.applyProfilePreferences() }
        .onChange(of: settings.pageZoom) { PageZoom.changed() }
    }

    /// Where downloads go now (the Downloads folder, unless another was chosen and is still there).
    private var downloadFolder: URL {
        _ = settings.downloadFolder  // (read, so a change redraws)
        return DownloadManager.folder
    }

    private func chooseDownloadFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder Wink saves downloads to."
        panel.directoryURL = DownloadManager.folder
        panel.begin { response in
            guard response == .OK, let folder = panel.url else { return }
            // (The Downloads folder itself is the one Wink uses when none is chosen.)
            settings.downloadFolder = folder.standardizedFileURL == DownloadManager.downloadsFolder.standardizedFileURL
                ? "" : folder.path
        }
    }

    private func makeDefault() {
        let app = Bundle.main.bundleURL
        NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "http") { error in
            DispatchQueue.main.async {
                defaultBrowserMessage = error == nil ? "Wink is now your default browser." : "Could not change the default browser."
            }
        }
    }
}

/// Settings › Privacy › Manage Website Data…: the sites that keep cookies or other data on this Mac, as Safari lists
/// them, and taking a site's away (or every site's) without visiting it. History stays.
struct WebsiteDataSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var selection = Set<String>()
    @State private var confirmingAll = false

    var body: some View {
        let data = WebsiteData.shared
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        let shown = query.isEmpty ? data.sites : data.sites.filter { $0.name.contains(query) }
        VStack(alignment: .leading, spacing: 10) {
            Text("Website Data").font(.headline)
            Text("These sites keep cookies or other data on your Mac, which they can use to recognize you. "
                 + "Removing it, with their local storage, may sign you out of them. Your history stays.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Search", text: $search)
                .textFieldStyle(.roundedBorder)
            List(selection: $selection) {
                ForEach(shown) { site in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(site.name)
                        Text(site.kindsText).font(.caption).foregroundStyle(.secondary)
                    }
                    .tag(site.name)
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .overlay {
                if shown.isEmpty {
                    if data.isLooking {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(query.isEmpty ? "No site keeps anything." : "No site matches.").foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Button("Remove") {
                    let going = selection
                    selection = []
                    Task { await data.remove(going) }
                }
                .disabled(selection.isEmpty)
                Button("Remove All…") { confirmingAll = true }
                    .disabled(data.sites.isEmpty)
                if data.isLooking && !shown.isEmpty {
                    ProgressView().controlSize(.small).padding(.leading, 4)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 520, height: 440)
        .task { await data.look() }
        .confirmationDialog("Remove every site's data?", isPresented: $confirmingAll) {
            Button("Remove All", role: .destructive) {
                selection = []
                Task { await data.removeAll() }
            }
        } message: {
            Text("Every cookie goes, with what the sites listed keep. You'll be signed out of them. Your history stays.")
        }
    }
}

struct PrivacySettings: View {
    @Bindable var settings = WinkSettings.shared
    @State private var newSite = ""
    @State private var showingWebsiteData = false

    var body: some View {
        Form {
            Section {
                Toggle("Block trackers and ads", isOn: $settings.blockTrackers)
                Toggle("Upgrade connections to HTTPS", isOn: $settings.httpsUpgrades)
                Toggle("Block third-party cookies", isOn: $settings.blockThirdPartyCookies)
                Toggle("Send Global Privacy Control", isOn: $settings.globalPrivacyControl)
                Toggle("Search suggestions while typing", isOn: $settings.searchSuggestions)
                    .help("Sends what you type, when Wink would search for it, to your search engine as you type, "
                          + "without cookies: never an address, never from a private window. Off by default.")
                    .onChange(of: settings.searchSuggestions) {
                        if !settings.searchSuggestions { SearchSuggestions.shared.forget() }
                    }
                Toggle("Show frequently visited sites", isOn: $settings.frequentSites)
                    .help("Offers the sites you visit most, from your history on this Mac, in the new tab bar (⌘T) "
                          + "before you type: one a site, never one open in a tab, never in a private window.")
            } footer: {
                Text("\(WinkContentBlocker.ruleCount) blocking rules loaded. Wink never sends your browsing data anywhere.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Update Wink automatically", isOn: $settings.checkForUpdates)
                    .onChange(of: settings.checkForUpdates) { UpdateCenter.shared.applySettings() }
                Toggle("Share anonymous usage counts", isOn: $settings.shareUsageCounts)
                    .disabled(!settings.checkForUpdates)
            } header: {
                Text("Updates")
            } footer: {
                Text("Once a day Wink asks wink.minnebo.ai for the newest version, sending only Wink's and macOS's version. Updates are signed, verified, and installed when you quit. With usage counts on, the first check each day also says whether it's your first today, this week or this month. No identifier, history or profile detail is ever sent.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("History") {
                Picker("Keep history for", selection: $settings.historyRetentionDays) {
                    Text("1 day").tag(1); Text("1 week").tag(7); Text("1 month").tag(30)
                    Text("3 months").tag(90); Text("1 year").tag(365); Text("Forever").tag(0)
                }
                Button("Clear Browsing Data…") { PrivacyActions.clearBrowsingData() }
                Button("Manage Website Data…") { showingWebsiteData = true }
                    .help("The sites that keep cookies or other data on your Mac, and taking it away site by site.")
            }
            .sheet(isPresented: $showingWebsiteData) { WebsiteDataSheet() }
            Section("Protections turned off") {
                if settings.shieldsDownSites.isEmpty {
                    Text("None").foregroundStyle(.secondary)
                }
                ForEach(settings.shieldsDownSites, id: \.self) { site in
                    HStack {
                        Text(site)
                        Spacer()
                        Button("Remove") { ContentBlockerService.shared.setShields(true, for: site) }
                            .buttonStyle(.borderless)
                    }
                }
            }
            Section {
                if settings.popupSites.isEmpty {
                    Text("None").foregroundStyle(.secondary)
                }
                ForEach(settings.popupSites, id: \.self) { site in
                    HStack {
                        Text(site)
                        Spacer()
                        Button("Remove") { PopupBlocking.setAllowed(false, for: site, isPrivate: false) }
                            .buttonStyle(.borderless)
                    }
                }
            } header: {
                Text("Pop-ups allowed")
            } footer: {
                Text("Wink holds back windows a page opens by itself and says so in the address bar. These sites may open them.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onChange(of: settings.blockTrackers) { ContentBlockerService.shared.apply() }
        .onChange(of: settings.httpsUpgrades) { ContentBlockerService.shared.apply() }
        .onChange(of: settings.globalPrivacyControl) { ContentBlockerService.shared.apply() }
        .onChange(of: settings.blockThirdPartyCookies) {
            ContentBlockerService.shared.applyProfilePreferences(to: [WinkProfile.default])
        }
    }
}

struct AgentSettings: View {
    @Bindable var settings = WinkSettings.shared
    @State private var apiKey = ""
    @State private var apiKeySaved = Keychain.read("anthropic-api-key") != nil
    @State private var newProtected = ""
    @State private var claudeCodeStatus = ""

    var body: some View {
        Form {
            Section("Built-in agent") {
                Picker("Agent", selection: $settings.agentEngine) {
                    ForEach(AgentEngineKind.allCases) { Text($0.displayName).tag($0) }
                }
                if settings.agentEngine == .claudeAPI {
                    TextField("Model", text: $settings.claudeModel)
                    HStack {
                        SecureField(apiKeySaved ? "API key saved in Keychain" : "Anthropic API key", text: $apiKey)
                        Button(apiKeySaved && apiKey.isEmpty ? "Remove" : "Save") {
                            if apiKey.isEmpty {
                                Keychain.delete("anthropic-api-key"); apiKeySaved = false
                            } else {
                                apiKeySaved = Keychain.write(apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
                                                             account: "anthropic-api-key")
                                apiKey = ""
                            }
                        }
                    }
                } else {
                    TextField("Claude Code path", text: $settings.claudeCodePath, prompt: Text(ClaudeCodeLocator.find() ?? "claude"))
                    TextField("Working directory", text: $settings.claudeCodeWorkingDirectory)
                }
            }
            Section {
                Toggle("Let agents connect to Wink (MCP)", isOn: $settings.mcpServerEnabled)
                    .onChange(of: settings.mcpServerEnabled) { AgentHub.shared.restartServer() }
                ClaudeCodeLinkRow()
            } header: {
                Text("External agents")
            } footer: {
                Text("Agents connect through a private socket only you can reach, and Wink opens when one starts browsing. Wink asks before any new agent can browse, and agents only see tabs they open or that you share.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Picker("Before an agent sends, buys, deletes or connects", selection: $settings.agentConfirmMode) {
                    Text("Ask once per site").tag(AgentConfirmMode.oncePerSite)
                    Text("Ask every time").tag(AgentConfirmMode.always)
                    Text("Don't ask").tag(AgentConfirmMode.never)
                }
                Picker("Check in after", selection: $settings.agentHourlyLimit) {
                    Text("10 per site per hour").tag(10)
                    Text("30 per site per hour").tag(30)
                    Text("100 per site per hour").tag(100)
                    Text("Never").tag(0)
                }
                Toggle("Pause agents when I click or type in their page", isOn: $settings.agentPauseOnTakeover)
                Toggle("Show the agent's cursor and highlights", isOn: $settings.agentShowCursor)
            } header: {
                Text("Guardrails")
            } footer: {
                Text("Wink enforces these itself, whatever the agent was told. Sites can restrict accounts that send too many invitations or messages, so the hourly check-in also protects you.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Agent safeguards") {
                Picker("Agent tabs use", selection: $settings.agentBrowsingProfile) {
                    Text("A private, signed-out profile").tag(AgentBrowsingProfile.isolated)
                    Text("My profile and logins").tag(AgentBrowsingProfile.shared)
                }
                Toggle("Allow agents to run JavaScript on any site (always allowed on localhost)", isOn: $settings.allowAgentJavaScript)
                    .onChange(of: settings.allowAgentJavaScript) { AgentHub.shared.refreshHandshake() }
                ForEach(settings.agentProtectedSites, id: \.self) { site in
                    HStack {
                        Image(systemName: "lock.shield").foregroundStyle(.secondary)
                        Text(site)
                        Spacer()
                        Button("Remove") { settings.agentProtectedSites.removeAll { $0 == site } }.buttonStyle(.borderless)
                    }
                }
                HStack {
                    TextField("Never let agents use…", text: $newProtected, prompt: Text("e.g. mybank.com"))
                    Button("Add") {
                        let site = newProtected.trimmingCharacters(in: .whitespaces).lowercased()
                        if !site.isEmpty && !settings.agentProtectedSites.contains(site) { settings.agentProtectedSites.append(site) }
                        newProtected = ""
                    }
                }
                if !settings.trustedAgentClients.isEmpty {
                    ForEach(settings.trustedAgentClients, id: \.self) { client in
                        HStack {
                            Text("Always allowed: \(client)")
                            Spacer()
                            Button("Revoke") { settings.trustedAgentClients.removeAll { $0 == client } }.buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct PerformanceSettings: View {
    @Bindable var settings = WinkSettings.shared

    var body: some View {
        Form {
            Picker("Put inactive tabs to sleep after", selection: $settings.tabSleepMinutes) {
                Text("5 minutes").tag(5); Text("15 minutes").tag(15); Text("30 minutes").tag(30)
                Text("1 hour").tag(60); Text("4 hours").tag(240); Text("Never").tag(0)
            }
            Text("Sleeping tabs use no memory or CPU. They keep their place and reload when you select them. "
                 + "When your Mac runs short of memory or is in Low Power Mode, they go to sleep sooner.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}

struct AboutSettings: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 112, height: 112)
            Text("wink").font(.system(size: 30, weight: .semibold, design: .rounded))
            Text("Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev")")
                .foregroundStyle(.secondary)
            Text("Chromium \(WinkRuntime.chromiumVersion)").font(.caption).foregroundStyle(.secondary)
            Text("Engine \(WinkRuntime.engineVersion)").font(.caption2).foregroundStyle(.tertiary)
            Button("Check for Updates…") { UpdateCenter.shared.checkNow() }
                .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Settings › Agents: whether Claude Code has Wink's browser tools.
struct ClaudeCodeLinkRow: View {
    @Bindable private var link = ClaudeCodeLink.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Claude Code can browse with Wink", isOn: Binding(
                get: { link.status == .connected || link.status == .plugin },
                set: { $0 ? link.connect() : link.disconnect() }))
                .disabled(link.busy || link.status == .notInstalled || link.status == .plugin
                          || !WinkSettings.shared.mcpServerEnabled)
            HStack(spacing: 8) {
                Text(detail)
                Spacer(minLength: 0)
                Button("Copy Setup Command") { link.copyAddCommand() }
                    .buttonStyle(.link)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .onAppear {
            link.refresh()
            link.refreshPlugin()
        }
    }

    private var detail: String {
        switch link.status {
        case .connected: "In Claude Code's MCP servers, for every project. Try “open localhost:3000 in Wink”."
        case .plugin: "Through the Wink plugin for Claude. Manage it with /plugin in Claude Code."
        case .otherCopy(let path): "Claude Code uses the Wink at \((path as NSString).deletingLastPathComponent.replacingOccurrences(of: "/Contents/MacOS", with: "")). Turn on to use this one."
        case .notInstalled: "Install Claude Code and Wink connects to it by itself."
        case .notConnected, .unknown: "Off. Turn on to add Wink to Claude Code's MCP servers."
        }
    }
}

/// Finds the user's Claude Code CLI.
enum ClaudeCodeLocator {
    static func find() -> String? {
        let configured = WinkSettings.shared.claudeCodePath
        if !configured.isEmpty, FileManager.default.isExecutableFile(atPath: configured) { return configured }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/claude", "\(home)/.claude/local/claude", "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude", "\(home)/.npm-global/bin/claude", "\(home)/.bun/bin/claude",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
