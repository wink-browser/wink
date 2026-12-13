import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WinkEngine

struct SidebarView: View {
    let state: BrowserWindowState
    let controller: BrowserWindowController
    /// A link, words or a file over the list, off the tabs: let go of, they open in a new tab.
    @State private var linkOverList = false

    var body: some View {
        VStack(spacing: 0) {
            AddressBar(controller: controller, placement: .left)
                .frame(height: AddressBarView.height)
                .padding(.horizontal, 10)
                .padding(.bottom, 10)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 2) {
                    if !state.pinnedTabs.isEmpty {
                        PinnedGrid(state: state, controller: controller)
                            .padding(.bottom, 8)
                    }
                    ForEach(state.userTabs) { tab in
                        TabRow(tab: tab, isActive: tab.id == state.activeTabID, controller: controller)
                            .modifier(TabDragging(tab: tab, controller: controller, list: .sidebar))
                    }
                    NewTabRow(controller: controller, droppingHere: linkOverList)

                    if !state.agentTabs.isEmpty {
                        AgentTabsSection(state: state, controller: controller)
                            .padding(.top, 14)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
            .onDrop(of: LinkDrop.kinds, delegate: NewTabDropDelegate(controller: controller, linkOver: $linkOverList))

            SidebarFooter(state: state, controller: controller)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Privacy shield (in the address bar)

struct ShieldButton: View {
    let tab: Tab
    let state: BrowserWindowState
    @State private var showing = false

    var body: some View {
        let down = WinkSettings.shared.isShieldsDown(for: tab.host_)
        Button { showing.toggle() } label: {
            HStack(spacing: 3) {
                Image(systemName: down ? "shield.slash" : "shield.lefthalf.filled")
                    .font(.system(size: 11))
                if tab.blockedCount > 0 && !down {
                    Text("\(tab.blockedCount)").font(.system(size: 10.5, weight: .medium).monospacedDigit())
                }
            }
            .foregroundStyle(down ? Color.secondary : Color.accentColor)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            ShieldsPopover(tab: tab)
        }
        .help("Privacy protections")
        .accessibilityLabel("Privacy Protections")
        .accessibilityValue(down ? "Off for this site" : tab.blockedCount > 0 ? "\(tab.blockedCount) blocked" : "On")
    }
}

struct ShieldsPopover: View {
    let tab: Tab

    var body: some View {
        let settings = WinkSettings.shared
        let site = Site.registrableDomain(tab.host_)
        let down = settings.isShieldsDown(for: tab.host_)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(site).font(.system(size: 14, weight: .semibold))
                    Text(down ? "Protections are off for this site" : "Protections are on")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { !down },
                    set: { on in ContentBlockerService.shared.setShields(on, for: tab.host_); tab.reload() }))
                .toggleStyle(.switch).labelsHidden()
            }
            Divider()
            stat("Trackers & ads blocked on this page", "\(tab.blockedCount)")
            stat("Blocked this session", "\(PrivacyStats.shared.blockedThisSession)")
            stat("Third-party cookies", settings.blockThirdPartyCookies ? "Blocked" : "Allowed")
            stat("HTTPS upgrades", settings.httpsUpgrades ? "On" : "Off")
            stat("Global Privacy Control", settings.globalPrivacyControl ? "Sent" : "Off")
            if !tab.lastBlockedHost.isEmpty {
                Text("Last blocked: \(tab.lastBlockedHost)")
                    .font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1)
            }
            let asked = SitePermissions.shared.answers(where: { $0 == site || $0.hasSuffix("." + site) }, in: tab.profile)
            if !asked.isEmpty {
                Divider()
                Text("Permissions this session").font(.system(size: 12, weight: .semibold))
                ForEach(asked) { answer in
                    // (Another part of the site than the page's says which.)
                    stat(SitePermissions.name(of: answer.kind) + (answer.host == tab.host_ ? "" : " · \(answer.host)"),
                         answer.allowed ? "Allowed" : "Blocked")
                }
                Button("Ask Again") { SitePermissions.shared.askAgain(in: tab) }
                    .controlSize(.small)
                    .help("Forget these answers and reload the page, so that the site asks again")
                Divider()
            }
            HStack {
                Button("Forget This Site…") { ContentBlockerService.shared.forget(site: site, tab: tab) }
                Spacer()
                Button("Privacy Report") { PrivacyReportWindow.show() }
                    .help("The trackers and ad servers Wink blocked on the websites you visited")
            }
            .controlSize(.small)
        }
        .padding(16)
        .frame(width: 300)
    }

    private func stat(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.system(size: 12))
            Spacer()
            Text(value).font(.system(size: 12, weight: .medium).monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Tabs

struct FaviconView: View {
    let tab: Tab

    var body: some View {
        Group {
            if tab.isLoading && tab.favicon == nil {
                ProgressView().controlSize(.mini).scaleEffect(0.8)
            } else if let favicon = tab.favicon {
                Image(nsImage: favicon).resizable().interpolation(.high)
            } else {
                Image(systemName: tab.isPrivate ? "eyeglasses" : "globe")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .frame(width: 16, height: 16)
        .opacity(tab.isAsleep ? 0.55 : 1)
    }
}

struct TabRow: View {
    let tab: Tab
    let isActive: Bool
    let controller: BrowserWindowController
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 9) {
            FaviconView(tab: tab)
            Text(tab.displayTitle)
                .font(.system(size: 13, weight: isActive ? .medium : .regular))
                .foregroundStyle(tab.isAsleep && !isActive ? .secondary : .primary)
                .lineLimit(1)
            Spacer(minLength: 2)
            TabBadges(tab: tab)
            TabAsksMark(tab: tab)
            TabAudioButton(tab: tab)
            if hovering { TabCloseButton(tab: tab, controller: controller) }
        }
        .padding(.horizontal, 8)
        .frame(height: Theme.rowHeight)
        .background(
            RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous)
                .fill(isActive ? Theme.rowSelected : (hovering ? Theme.rowHover : .clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous)
                .strokeBorder(isActive ? Theme.rowSelectedEdge : .clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { controller.select(tab) }
        .closesOnMiddleClick(tab, controller: controller)
        .tabAccessibility(tab, isActive: isActive, controller: controller)
        .contextMenu { TabContextMenu(tab: tab, controller: controller) }
        .help(tab.url)
    }
}

/// What a tab is up to: an agent at work, shared, recording. Sound has its own button.
struct TabBadges: View {
    let tab: Tab

    var body: some View {
        if tab.agentActive || tab.agentOwnerID != nil {
            EyeMark(width: 17, blinking: tab.agentActive)
                .help(tab.agentActive ? "An agent is working here" : "Opened by an agent")
        }
        if tab.sharedWithAgents {
            Image(systemName: "person.2.wave.2").font(.system(size: 9)).foregroundStyle(.secondary)
                .help("Shared with agents")
        }
        if tab.isCapturingMedia {
            Image(systemName: "record.circle").font(.system(size: 10)).foregroundStyle(.red)
        }
    }
}

/// On a tab whose page has asked something and waits for the answer (see
/// PageDialog): the question shows when the tab is in front.
struct TabAsksMark: View {
    let tab: Tab

    var body: some View {
        if tab.hasWaitingDialog || tab.hasWaitingCard {
            Image(systemName: "exclamationmark.bubble.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 18, height: 18)
                .help("This page is waiting for an answer")
                .accessibilityLabel("Waiting for an answer")
        }
    }
}

/// The speaker on a tab that is making sound, or is muted, or is being read aloud (Listen to Page). Click to mute or
/// unmute; a tab being read pauses or goes on.
struct TabAudioButton: View {
    enum Style {
        /// In a row, beside the title.
        case inline
        /// A small disc on the corner of an icon-only tab.
        case badge
    }

    let tab: Tab
    var style: Style = .inline
    @State private var hovering = false

    var body: some View {
        let reading = Listening.shared.isReading(tab)
        if reading || tab.isPlayingAudio || tab.isAudioMuted {
            let muted = reading ? Listening.shared.phase == .paused : tab.isAudioMuted
            let badge = style == .badge
            let help = reading ? (muted ? "Resume Listening" : "Pause Listening") : (muted ? "Unmute Tab" : "Mute Tab")
            Button { if reading { Listening.shared.togglePause() } else { tab.isAudioMuted.toggle() } } label: {
                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: badge ? 7.5 : 10, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(muted ? Color.secondary : Color.primary.opacity(DisplayOptions.shared.increaseContrast ? 1 : 0.75))
                    .frame(width: badge ? 15 : 18, height: badge ? 15 : 18)
                    .background {
                        if badge {
                            Circle().fill(Color(nsColor: .windowBackgroundColor))
                                .overlay(Circle().strokeBorder(Theme.hairline))
                        } else {
                            Circle().fill(Color.primary.opacity(hovering ? 0.1 : 0))
                        }
                    }
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help(help)
            .accessibilityLabel(help)
        }
    }
}

struct TabCloseButton: View {
    let tab: Tab
    let controller: BrowserWindowController

    var body: some View {
        Button { controller.closeTab(tab) } label: {
            Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                .frame(width: 18, height: 18)
                .background(Circle().fill(Theme.fill(0.08)))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help("Close Tab (⌘W)")
        .accessibilityLabel("Close Tab")
    }
}

struct TabContextMenu: View {
    let tab: Tab
    let controller: BrowserWindowController

    var body: some View {
        ForEach(Array(TabMenu.items(for: tab, in: controller).enumerated()), id: \.offset) { _, item in
            if let item {
                Button(item.title, action: item.perform).disabled(!item.enabled)
            } else {
                Divider()
            }
        }
    }
}

/// A tab's right-click menu, in the sidebar and along the top, as its items: SwiftUI's menu draws them, and a
/// test reads and chooses them through the driver's "tab-menu" (a hidden Wink can't open the menu itself).
@MainActor
enum TabMenu {
    struct Item {
        let title: String
        var enabled = true
        let perform: () -> Void
    }

    /// In order, nil where a line divides them.
    static func items(for tab: Tab, in controller: BrowserWindowController) -> [Item?] {
        var items: [Item?] = [
            Item(title: "Reload") { tab.reload() },
            Item(title: "Duplicate") { controller.duplicate(tab) },
            Item(title: "Move to New Window", enabled: controller.canMoveToNewWindow(tab)) { controller.moveToNewWindow(tab) },
            Item(title: tab.isPinned ? "Unpin" : "Pin") { controller.togglePin(tab) },
            Item(title: tab.isAudioMuted ? "Unmute" : "Mute") { tab.isAudioMuted.toggle() },
            nil,
            Item(title: tab.sharedWithAgents ? "Stop Sharing with Agents" : "Share with Agents") { tab.sharedWithAgents.toggle() },
            Item(title: "Copy Link") { NSPasteboard.copy(tab.url) },
            Item(title: ReadingList.shared.contains(tab.url) ? "Remove from Reading List" : "Add to Reading List",
                 enabled: tab.hasPage && HistoryStore.isRecordable(tab.url)) { controller.toggleReadingList(tab) },
            nil,
            Item(title: "Close Other Tabs") { controller.closeOtherTabs(except: tab) },
        ]
        // The tabs after it in its own list, as Safari's and Chrome's menus offer: below it, or to its right
        // along the top (a pinned tab's and an agent's lists are their own).
        if !tab.isPinned && tab.agentOwnerID == nil {
            let title = WinkSettings.shared.tabPlacement == .top ? "Close Tabs to the Right" : "Close Tabs Below"
            items.append(Item(title: title, enabled: !controller.tabs(after: tab).isEmpty) { controller.closeTabs(after: tab) })
        }
        items.append(Item(title: "Close Tab") { controller.closeTab(tab) })
        return items
    }
}

struct NewTabRow: View {
    let controller: BrowserWindowController
    /// Something dropped now would open in a new tab (NewTabDropDelegate).
    var droppingHere = false
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "plus").font(.system(size: 12, weight: .medium)).frame(width: 16)
            Text("New Tab").font(.system(size: 13))
            Spacer()
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .frame(height: Theme.rowHeight)
        .background(RoundedRectangle(cornerRadius: Theme.rowRadius).fill(hovering || droppingHere ? Theme.rowHover : .clear))
        .modifier(DropRing(shown: droppingHere))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { CommandBarController.shared.show(for: controller, mode: .newTab) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("New Tab")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { CommandBarController.shared.show(for: controller, mode: .newTab) }
        .modifier(TabRowFrame(id: controller.newTabRowID, list: .sidebar))
    }
}

struct PinnedGrid: View {
    let state: BrowserWindowState
    let controller: BrowserWindowController

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
            ForEach(state.pinnedTabs) { tab in
                PinnedTile(tab: tab, isActive: tab.id == state.activeTabID, controller: controller)
                    .modifier(TabDragging(tab: tab, controller: controller, list: .sidebar))
            }
        }
    }
}

struct PinnedTile: View {
    let tab: Tab
    let isActive: Bool
    let controller: BrowserWindowController
    @State private var hovering = false

    var body: some View {
        FaviconView(tab: tab)
            .scaleEffect(1.1)
            .overlay(alignment: .bottomTrailing) {
                TabAudioButton(tab: tab, style: .badge).offset(x: 8, y: 7)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 42)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isActive ? Theme.rowSelected : Theme.fill(hovering ? 0.07 : 0.04)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Theme.tileEdge(selected: isActive)))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .onTapGesture { controller.select(tab) }
            .closesOnMiddleClick(tab, controller: controller)
            .tabAccessibility(tab, isActive: isActive, controller: controller)
            .contextMenu { TabContextMenu(tab: tab, controller: controller) }
            .help(tab.displayTitle)
    }
}

struct AgentTabsSection: View {
    let state: BrowserWindowState
    let controller: BrowserWindowController

    var body: some View {
        ForEach(AgentTabGroup.groups(state.agentTabs)) { group in
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    EyeMark(width: 16)
                    Text(group.owner.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Close All") { group.tabs.forEach { controller.closeTab($0) } }
                        .buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 8).padding(.bottom, 2)
                ForEach(group.tabs) { tab in
                    TabRow(tab: tab, isActive: tab.id == state.activeTabID, controller: controller)
                }
            }
        }
    }
}

/// An agent's tabs, shown together under its name.
struct AgentTabGroup: Identifiable {
    let owner: String
    let tabs: [Tab]
    var id: String { owner }

    @MainActor
    static func groups(_ agentTabs: [Tab]) -> [AgentTabGroup] {
        let byOwner = Dictionary(grouping: agentTabs) { $0.agentOwnerName ?? "Agent" }
        return byOwner.keys.sorted().map { AgentTabGroup(owner: $0, tabs: byOwner[$0] ?? []) }
    }
}

// MARK: - Footer

struct SidebarFooter: View {
    let state: BrowserWindowState
    let controller: BrowserWindowController

    var body: some View {
        HStack(spacing: 4) {
            AgentsButton(state: state, controller: controller)
            Spacer()
            BrowserToolButtons(state: state)
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
    }
}

/// Which agents are connected; opens Winky's sidebar.
struct AgentsButton: View {
    let state: BrowserWindowState
    let controller: BrowserWindowController
    /// The label truncates past this width (the top bar has less room than the sidebar).
    var maxWidth: CGFloat?

    var body: some View {
        let hub = AgentHub.shared
        Button { controller.toggleAgentPanel() } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(hub.connectedClientNames.isEmpty ? Color.secondary.opacity(0.4) : Color.green)
                    .frame(width: 6, height: 6)
                Text(hub.connectedClientNames.isEmpty ? "Agents" : hub.connectedClientNames.joined(separator: ", "))
                    .font(.system(size: 12)).lineLimit(1)
            }
            .padding(.horizontal, 8).frame(height: 26)
            .frame(maxWidth: maxWidth)
            .background(RoundedRectangle(cornerRadius: 7).fill(state.agentPanelVisible ? Theme.rowSelected : .clear))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help("Agents (⌥⌘J)")
    }
}

/// Downloads, a ready update, Settings and the profile.
struct BrowserToolButtons: View {
    let state: BrowserWindowState

    var body: some View {
        @Bindable var state = state
        let downloads = DownloadManager.shared.shown(inPrivateWindow: state.isPrivate)
        HStack(spacing: 4) {
            if !downloads.isEmpty {
                Button { state.downloadsVisible.toggle() } label: { DownloadsGlyph(inPrivateWindow: state.isPrivate) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .popover(isPresented: $state.downloadsVisible, arrowEdge: .top) {
                        DownloadsPopover(inPrivateWindow: state.isPrivate)
                    }
                    .help(downloads.hasActive ? "Downloads: \(downloads.activeCount) on the way (⌥⌘L)" : "Downloads (⌥⌘L)")
                    .accessibilityLabel("Downloads")
            }
            if let version = UpdateCenter.shared.readyVersion {
                Button { UpdateCenter.shared.installAndRelaunch() } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Color(nsColor: Theme.cobaltNS))
                }
                .buttonStyle(.plain)
                .help("Wink \(version) is ready. Click to restart and update; your tabs come back.")
                .accessibilityLabel("Restart to update to Wink \(version)")
            }
            Button { AppDelegate.shared?.showSettings(nil) } label: {
                Image(systemName: "gearshape").font(.system(size: 13))
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .help("Settings (⌘,)")
            .accessibilityLabel("Settings")
            Button { AppDelegate.shared?.showSettings(nil) } label: { ProfileAvatar(size: 22) }
                .buttonStyle(.plain)
                .help(Profile.shared.name.isEmpty ? "Your profile" : Profile.shared.name)
                .accessibilityLabel("Profile")
                .accessibilityValue(Profile.shared.name)
        }
    }
}

/// The downloads button's face. While files arrive, the circle around the
/// arrow fills with how far along they are.
struct DownloadsGlyph: View {
    /// (A private window's downloads count only in private windows: DownloadManager.shown.)
    let inPrivateWindow: Bool

    var body: some View {
        let downloads = DownloadManager.shared.shown(inPrivateWindow: inPrivateWindow)
        if !downloads.hasActive {
            Image(systemName: "arrow.down.circle").font(.system(size: 13))
        } else if let fraction = downloads.overallFraction {
            ZStack {
                Circle().stroke(Theme.line(0.2), lineWidth: 1.3)
                Circle().trim(from: 0, to: max(0.03, fraction))
                    .stroke(Color(nsColor: Theme.cobaltNS), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.3), value: fraction)
                Image(systemName: "arrow.down").font(.system(size: 7.5, weight: .bold))
            }
            .frame(width: 14, height: 14)
            .padding(1)
        } else {
            // Nothing says how big the files are: a quiet pulse instead of a measure.
            Image(systemName: "arrow.down.circle.dotted").font(.system(size: 13))
                .symbolEffect(.pulse, isActive: !Motion.shared.reduced)  // (still, with Reduce Motion on)
        }
    }
}

struct DownloadsPopover: View {
    /// (An everyday window's list leaves out what private windows downloaded: DownloadManager.shown.)
    let inPrivateWindow: Bool

    var body: some View {
        let manager = DownloadManager.shared
        let shown = manager.shown(inPrivateWindow: inPrivateWindow)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("Downloads").font(.system(size: 13, weight: .semibold))
                Spacer()
                if shown.contains(where: { !$0.isActive }) {
                    Button("Clear") { [inPrivateWindow] in manager.clearFinished { inPrivateWindow || !$0.isPrivate } }
                        .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary)
                        .help("Clear finished downloads from this list. The files stay.")
                }
                Button { manager.openFolder() } label: { Image(systemName: "folder").font(.system(size: 11.5)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("Open the Downloads folder")
                    .accessibilityLabel("Open the Downloads folder")
            }
            .padding(.horizontal, 4)
            if shown.isEmpty {
                Text("Nothing here. Files you download show up in this list.")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .padding(.horizontal, 4).padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(shown) { item in DownloadRow(item: item) }
                    }
                }
                .frame(maxHeight: 340)
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .padding(10)
        .frame(width: 340)
        .onAppear { manager.refreshMissing() }
    }
}

/// How far along a download is: a hairline that fills. When the size isn't
/// known, a short stretch of it glides instead.
struct DownloadBar: View {
    let fraction: Double?
    let paused: Bool
    /// (The Mac's Reduce Motion, or the test driver's stand-in for it.)
    private var reduceMotion: Bool { Motion.shared.reduced }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let tint = paused ? Color.secondary.opacity(0.55) : Color(nsColor: Theme.cobaltNS)
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.line(0.1))
                if let fraction {
                    Capsule().fill(tint)
                        .frame(width: max(3, width * fraction))
                        .animation(.linear(duration: 0.25), value: fraction)
                } else if paused || reduceMotion {
                    Capsule().fill(tint).frame(width: width * 0.3)
                } else {
                    TimelineView(.animation) { timeline in
                        let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
                        Capsule().fill(tint)
                            .frame(width: width * 0.3)
                            .offset(x: (width * 1.3) * phase - width * 0.3)
                    }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }
}

/// One download: what it is, how it is going, and what can be done with it.
struct DownloadRow: View {
    let item: DownloadItem
    @State private var hovering = false

    var body: some View {
        let manager = DownloadManager.shared
        let faded = item.isCanceled || item.isFailed || item.isMissing
        HStack(spacing: 10) {
            Image(nsImage: Self.icon(for: item.fileName))
                .resizable().frame(width: 28, height: 28)
                .opacity(faded ? 0.45 : 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.fileName).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(faded ? .secondary : .primary)
                if item.isActive {
                    DownloadBar(fraction: item.total > 0 ? item.fraction : nil, paused: item.isPaused)
                        .padding(.vertical, 1)
                }
                Text(item.statusText).font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail).monospacedDigit()
            }
            Spacer(minLength: 4)
            HStack(spacing: 2) {
                if item.isActive {
                    if item.source != nil {
                        action(item.isPaused ? "play.fill" : "pause.fill", item.isPaused ? "Resume" : "Pause") {
                            manager.togglePause(item)
                        }
                    }
                    action("xmark", "Stop this download") { manager.cancel(item) }
                } else if item.isComplete {
                    if !item.isMissing {
                        action("magnifyingglass", "Show in Finder") { manager.reveal(item) }
                    }
                } else if item.canRetry {
                    action("arrow.clockwise", "Try again") { manager.retry(item) }
                }
                if !item.isActive && hovering {
                    action("xmark", "Remove from this list") { manager.remove(item) }
                }
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.primary.opacity(hovering ? 0.06 : 0)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { if item.isComplete && !item.isMissing { manager.open(item) } }
        .onDrag {
            // A finished file can be dragged straight out of the list.
            item.isComplete && !item.isMissing
                ? (NSItemProvider(contentsOf: URL(fileURLWithPath: item.path)) ?? NSItemProvider())
                : NSItemProvider()
        }
        .contextMenu {
            if item.isComplete && !item.isMissing {
                Button("Open") { manager.open(item) }
                Button("Show in Finder") { manager.reveal(item) }
                Divider()
            }
            if item.isActive {
                if item.source != nil {
                    Button(item.isPaused ? "Resume" : "Pause") { manager.togglePause(item) }
                }
                Button("Stop") { manager.cancel(item) }
                Divider()
            } else if item.canRetry {
                Button("Try Again") { manager.retry(item) }
                Divider()
            }
            if !item.url.isEmpty && !item.url.hasPrefix("blob:") && !item.url.hasPrefix("data:") {
                Button("Copy Address") { NSPasteboard.copy(URLInput.withoutCredentials(item.url)) }
            }
            if !item.isActive { Button("Remove from List") { manager.remove(item) } }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.fileName), \(item.statusText)")
    }

    private func action(_ symbol: String, _ label: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold))
                .frame(width: 22, height: 22)
                .background(Circle().fill(Theme.fill(0.07)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain).foregroundStyle(.secondary)
        .help(label)
        .accessibilityLabel(label)
    }

    /// The icon files of this kind have (the file itself may not exist yet).
    static func icon(for fileName: String) -> NSImage {
        let ext = (fileName as NSString).pathExtension
        if let type = UTType(filenameExtension: ext), !ext.isEmpty { return NSWorkspace.shared.icon(for: type) }
        return NSWorkspace.shared.icon(for: .data)
    }
}
