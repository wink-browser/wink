import AppKit

/// The tabs and windows closed since Wink started, so that a close can be
/// taken back: ⇧⌘T for the last one, the History menu for the others.
/// Private windows and the tabs agents open for themselves are never
/// remembered here, and nothing of it is written to disk.
@MainActor
final class RecentlyClosed {
    static let shared = RecentlyClosed()
    static let limit = 25

    struct Entry: Identifiable {
        enum Kind {
            /// A tab, its place among its window's tabs, its Back and Forward list, and where its page was scrolled to.
            case tab(url: String, title: String, pinned: Bool, index: Int, history: KeptHistory?, scroll: PageScroll?)
            case window(SessionSnapshot.WindowState)
        }

        let id = UUID()
        /// When it was closed.
        let closed = Date()
        var kind: Kind
        /// For a tab: the window it was in, for as long as that is open.
        weak var window: BrowserWindowController?
        /// For a tab: which tab it was (Tab.id), for its page's last word on where it was scrolled to.
        var tabID: UUID?

        var isWindow: Bool {
            if case .window = kind { return true }
            return false
        }

        /// The page that stands for the entry: the tab, or the tab its window was showing.
        var page: (url: String, title: String) {
            switch kind {
            case let .tab(url, title, _, _, _, _):
                return (url, title)
            case let .window(saved):
                let shown = saved.tabs.first { $0.id == saved.activeTabID } ?? saved.tabs.first
                return (shown?.url ?? "", shown?.title ?? "")
            }
        }

        /// How many tabs come back with it.
        var tabCount: Int {
            if case let .window(saved) = kind { return saved.tabs.count }
            return 1
        }

        /// One line for a menu.
        var menuTitle: String {
            var name = page.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty { name = URLInput.display(page.url) }
            if name.count > 56 { name = name.prefix(55) + "…" }
            switch tabCount {
            case 1: return name
            case 2: return "\(name) and 1 other tab"
            default: return "\(name) and \(tabCount - 1) other tabs"
            }
        }
    }

    /// Oldest first.
    private(set) var entries: [Entry] = []

    /// A tab was closed by itself (not with its whole window).
    func closed(_ tab: Tab, at index: Int, in window: BrowserWindowController) {
        guard !tab.isPrivate, tab.agentOwnerID == nil, HistoryStore.isRecordable(tab.url) else { return }
        add(Entry(kind: .tab(url: tab.url, title: tab.title, pinned: tab.isPinned, index: index, history: tab.keptHistory,
                             scroll: tab.keptScroll),
                  window: window, tabID: tab.id))
    }

    /// A closed tab's page said where it was scrolled to only after the tab was closed (Tab.noteScroll).
    func scrolled(closedTab id: UUID, to spot: PageScroll) {
        guard let index = entries.lastIndex(where: { $0.tabID == id }),
              case let .tab(url, title, pinned, place, history, _) = entries[index].kind, url == spot.url else { return }
        entries[index].kind = .tab(url: url, title: title, pinned: pinned, index: place, history: history, scroll: spot.worthKeeping)
    }

    /// A window is closing, with these tabs.
    func closed(_ window: SessionSnapshot.WindowState) {
        var window = window
        window.tabs.removeAll { !HistoryStore.isRecordable($0.url) }
        guard !window.tabs.isEmpty else { return }
        add(Entry(kind: .window(window), window: nil))
    }

    private func add(_ entry: Entry) {
        entries.append(entry)
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
    }

    /// ⇧⌘T.
    func reopenLast() {
        if let last = entries.last { reopen(last.id) }
    }

    func reopen(_ id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }), let app = AppDelegate.shared else { return }
        let entry = entries.remove(at: index)
        switch entry.kind {
        case let .tab(url, title, pinned, place, history, scroll):
            // Back where it was. If its window is gone: the window in front,
            // though never a private one.
            let home = entry.window.flatMap { window in app.windows.first { $0 === window } }
            let front = app.activeWindow.flatMap { $0.state.isPrivate ? nil : $0 }
            let controller = home ?? front ?? app.windows.first { !$0.state.isPrivate } ?? app.makeWindow(isPrivate: false)
            controller.reopenTab(url: url, title: title, pinned: pinned, at: place, history: history, scroll: scroll)
            if controller.window?.isKeyWindow != true { controller.window?.makeKeyAndOrderFront(nil) }
            app.lastActiveWindow = controller
        case var .window(saved):
            // These are new tabs that show the old pages, not the closed tabs themselves.
            let shown = saved.tabs.firstIndex { $0.id == saved.activeTabID }
            for index in saved.tabs.indices { saved.tabs[index].id = UUID() }
            saved.activeTabID = shown.map { saved.tabs[$0].id }
            let controller = app.makeWindow(isPrivate: false, frame: saved.frame.map { NSRectFromString($0) },
                                            sidebarVisible: saved.sidebarVisible)
            controller.restore(saved)
        }
    }

    /// With Clear Browsing Data.
    func clear() {
        entries.removeAll()
    }

    /// With Clear Browsing Data for a time: what was closed since `date`.
    func forget(since date: Date) {
        entries.removeAll { $0.closed >= date }
    }

    /// With Forget This Site: the closed tabs on hosts that match, and such
    /// tabs of closed windows (a window left with none goes too); and the
    /// pages on them from the Back and Forward lists of the others.
    func forget(where matches: (String) -> Bool) {
        // (Each changed in place: it keeps its name and when it was closed.)
        entries = entries.compactMap { entry in
            var entry = entry
            switch entry.kind {
            case let .tab(url, title, pinned, index, history, scroll):
                if matches(Site.host(of: url)) { return nil }
                entry.kind = .tab(url: url, title: title, pinned: pinned, index: index,
                                  history: history?.without { matches(Site.host(of: $0.url)) }, scroll: scroll)
            case var .window(saved):
                saved.tabs.removeAll { matches(Site.host(of: $0.url)) }
                if saved.tabs.isEmpty { return nil }
                if !saved.tabs.contains(where: { $0.id == saved.activeTabID }) { saved.activeTabID = saved.tabs.first?.id }
                for index in saved.tabs.indices { saved.tabs[index].history = saved.tabs[index].history?.without { matches(Site.host(of: $0.url)) } }
                entry.kind = .window(saved)
            }
            return entry
        }
    }
}
