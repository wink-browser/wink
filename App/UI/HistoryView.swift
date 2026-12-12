import AppKit
import SwiftUI

/// History › Show All History (⌘Y), as in Safari and Chrome: the pages of the history over the window's page, the
/// latest visited first, under the day each was last visited (Wink keeps one entry a page, with its last visit), and
/// a search for words of an address or a title. A double-click or Return opens a page in the tab, and puts the list
/// away; with ⌘, or Open in New Tab, it opens in a new tab behind, and the list stays for more. Delete, or the
/// right-click menu, takes pages out of the history, with their sites' icons where nothing else needs them; a site's
/// whole history can go the same way (its cookies and data stay: that's Forget This Site's). It's an everyday
/// window's: from a private window ⌘Y shows it in an everyday one, as Chrome's does, since private windows keep no
/// history. Another tab in front, or another page asked for in the window, puts it away.
@MainActor @Observable
final class HistoryBrowser {
    @ObservationIgnored weak var controller: BrowserWindowController?

    /// What the search field has: only the pages whose address or title has it.
    var query = "" {
        didSet { if query != oldValue { reload() } }
    }
    /// The pages chosen (their addresses): what Delete and the menu act on.
    var selection = Set<String>()
    private(set) var entries: [HistoryEntry] = []
    /// There are more pages than are loaded: the list loads them as its end comes into view.
    private(set) var hasMore = false
    /// The tab it was shown over: another one in front puts it away.
    @ObservationIgnored private(set) var shownOver: UUID?
    @ObservationIgnored private var reloadAsked = false

    static let pageSize = 200

    var isShown: Bool { controller?.state.historyShown ?? false }

    /// Shows it (anew: the search empty, nothing chosen), with the keys in its search field.
    func show() {
        guard let controller else { return }
        _ = Self.watch
        controller.bookmarks.hide()  // (one at a time)
        controller.state.historyShown = true
        shownOver = controller.state.activeTabID
        selection = []
        entries = []
        if query.isEmpty { reload() } else { query = "" }  // (a new query loads it)
        controller.root.content.focusLibrarySearch()
    }

    func hide() {
        guard isShown else { return }
        controller?.state.historyShown = false
        selection = []
        entries = []
        hasMore = false
    }

    func toggle() { isShown ? hide() : show() }

    /// The pages again, as many as were there (at least a page's worth): after a search or a deletion.
    func reload() {
        guard isShown else { return }
        let count = max(Self.pageSize, entries.count)
        let found = HistoryStore.shared.page(matching: query, offset: 0, limit: count + 1)
        hasMore = found.count > count
        entries = Array(found.prefix(count))
        selection.formIntersection(entries.map(\.url))
    }

    /// A shown History view follows the history as it changes (a page visited in a tab behind, a title come in,
    /// Clear Browsing Data), a moment after.
    private static let watch: Void = {
        NotificationCenter.default.addObserver(forName: HistoryStore.didChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                for window in AppDelegate.shared?.windows ?? [] where window.state.historyShown { window.history.historyChanged() }
            }
        }
    }()

    private func historyChanged() {
        guard isShown, !reloadAsked else { return }
        reloadAsked = true
        DispatchQueue.main.async { [weak self] in
            self?.reloadAsked = false
            self?.reload()
        }
    }

    /// The next pages, as the list's end comes into view.
    func loadMore() {
        guard isShown, hasMore else { return }
        let found = HistoryStore.shared.page(matching: query, offset: entries.count, limit: Self.pageSize + 1)
        hasMore = found.count > Self.pageSize
        let known = Set(entries.map(\.url))
        entries += found.prefix(Self.pageSize).filter { !known.contains($0.url) }
    }

    /// The pages of the list, by day: today's, yesterday's, then each earlier day's, named.
    struct Day: Identifiable {
        let id: Date
        let title: String
        var entries: [HistoryEntry]
    }

    var days: [Day] {
        let calendar = Calendar.current
        var days: [Day] = []
        for entry in entries {
            let start = calendar.startOfDay(for: entry.lastVisit)
            if days.last?.id == start {
                days[days.count - 1].entries.append(entry)
            } else {
                days.append(Day(id: start, title: Self.title(of: start), entries: [entry]))
            }
        }
        return days
    }

    static func title(of day: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDate(day, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        let style = Date.FormatStyle.dateTime.weekday(.wide).day().month(.wide)
        return day.formatted(calendar.isDate(day, equalTo: now, toGranularity: .year) ? style : style.year())
    }

    /// `urls` in the list's order.
    func ordered(_ urls: Set<String>) -> [String] {
        entries.map(\.url).filter { urls.contains($0) }
    }

    /// Opens pages: one in the tab (the list goes away), or each in a new tab behind (the list stays), or in a new
    /// window.
    func open(_ urls: [String], inNewTab: Bool, inNewWindow: Bool = false) {
        guard let controller, let first = urls.first else { return }
        if inNewWindow {
            let window = AppDelegate.shared?.makeWindow(isPrivate: false)
            urls.forEach { window?.newTab(url: $0, activate: true) }
            return
        }
        if inNewTab || urls.count > 1 {
            var after = controller.state.activeTab
            for url in urls { after = controller.newTab(url: url, activate: false, after: after) }
            return
        }
        hide()
        controller.show(first, inNewTab: false)
    }

    /// Takes pages out of the history (and out of the files), with what's kept of the sites no page is left of.
    func delete(_ urls: Set<String>) {
        guard !urls.isEmpty else { return }
        HistoryStore.shared.deleteVisits(urls: Array(urls))
        forgetSites(Set(urls.map { Site.host(of: $0) }))
        selection.subtract(urls)
        reload()
    }

    /// Takes every page of a page's site out of the history, its subdomains' too (only the history: a site's
    /// cookies and data are Forget This Site's).
    func deleteSite(of url: String) {
        let site = Site.registrableDomain(Site.host(of: url))
        guard !site.isEmpty else { return }
        let hosts = Set(HistoryStore.shared.origins(ofSite: site).map { Site.host(of: $0) })
        HistoryStore.shared.deleteSite(site)  // (on the store's queue, before what's asked of it next)
        forgetSites(hosts)
        reload()
    }

    /// Of the sites of pages deleted: Chromium's record of how much each was used goes with its last page (as
    /// Chromium's goes with its history), and its icon with the last thing of it kept (a page, a bookmark).
    private func forgetSites(_ hosts: Set<String>) {
        let hosts = hosts.filter { !$0.isEmpty }
        let unvisited = hosts.subtracting(HistoryStore.shared.visitedHosts(among: hosts))
        if !unvisited.isEmpty { SiteEngagement.forget { unvisited.contains($0) } }
        let gone = unvisited.subtracting(HistoryStore.shared.knownHosts(among: unvisited))
        if !gone.isEmpty { FaviconCache.shared.forget { gone.contains($0) } }
    }

    struct Item {
        let title: String
        let perform: () -> Void
    }

    /// The right-click menu for pages of the list (the one clicked, or the ones chosen with it), in order; nil where
    /// a line divides them.
    func menuItems(for urls: [String]) -> [Item?] {
        guard let first = urls.first else { return [] }
        if urls.count > 1 {
            return [Item(title: "Open \(urls.count) Pages in New Tabs") { [self] in open(urls, inNewTab: true) },
                    nil,
                    Item(title: "Delete \(urls.count) Pages") { [self] in delete(Set(urls)) }]
        }
        var items: [Item?] = [
            Item(title: "Open") { [self] in open([first], inNewTab: false) },
            Item(title: "Open in New Tab") { [self] in open([first], inNewTab: true) },
            Item(title: "Open in New Window") { [self] in open([first], inNewTab: false, inNewWindow: true) },
            nil,
            Item(title: "Copy Link") { NSPasteboard.copy(first) },
            nil,
            Item(title: "Delete") { [self] in delete([first]) },
        ]
        let site = Site.registrableDomain(Site.host(of: first))
        if !site.isEmpty {
            items.append(Item(title: "Delete History from \(site)") { [self] in deleteSite(of: first) })
        }
        return items
    }

    /// Development (DebugDriver): `history shown= query= count= more= selected=[…] days=[Today: title=url ; … |
    /// Yesterday: …]` (the days last: titles may hold anything).
    var debugSummary: String {
        let listed = days.map { day in
            day.title + ": " + day.entries.map { "\($0.title)=\($0.url)" }.joined(separator: " ; ")
        }.joined(separator: " | ")
        return "history shown=\(isShown) query=\(query) count=\(entries.count) more=\(hasMore) "
            + "selected=[\(ordered(selection).joined(separator: ","))] days=[\(listed)]"
    }
}

/// The History view itself, over the page (ContentContainerView).
struct HistoryListView: View {
    @Bindable var browser: HistoryBrowser
    /// The list has the keys (from the search, with ↓ or Return).
    @FocusState private var listHasKeys: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("History").font(.system(size: 20, weight: .semibold))
                Spacer(minLength: 16)
                TextField("Search History", text: $browser.query)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
                    // ↓ or Return goes on to the pages found, the first chosen, as in Safari: Return again opens it,
                    // Delete takes it out.
                    .onKeyPress(.downArrow) { toList() ? .handled : .ignored }
                    .onKeyPress(.return) { toList() ? .handled : .ignored }
                Button("Clear History…") { AppDelegate.shared?.clearBrowsingDataAction(nil) }
                Button("Done") { browser.hide() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 14)
            Divider()
            if browser.entries.isEmpty {
                Text(browser.query.isEmpty ? "No pages in your history" : "No pages match “\(browser.query)”")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $browser.selection) {
                    ForEach(browser.days) { day in
                        Section(day.title) {
                            ForEach(day.entries, id: \.url) { entry in
                                HistoryRow(entry: entry)
                                    .tag(entry.url)
                                    .onAppear { if entry.url == browser.entries.last?.url { browser.loadMore() } }
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .focused($listHasKeys)
                .contextMenu(forSelectionType: String.self) { urls in
                    let items = browser.menuItems(for: browser.ordered(urls))
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        if let item { Button(item.title, action: item.perform) } else { Divider() }
                    }
                } primaryAction: { urls in
                    let command = NSApp.currentEvent?.modifierFlags.contains(.command) ?? false
                    browser.open(browser.ordered(urls), inNewTab: command)
                }
                .onDeleteCommand { browser.delete(browser.selection) }
            }
        }
        .frame(maxWidth: 900)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }

    /// The keys to the list, its first page chosen if none is. False when it lists nothing.
    @discardableResult
    private func toList() -> Bool {
        guard let first = browser.entries.first else { return false }
        if browser.selection.isEmpty { browser.selection = [first.url] }
        listHasKeys = true
        return true
    }
}

private struct HistoryRow: View {
    let entry: HistoryEntry

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let icon = FaviconCache.shared.image(for: Site.host(of: entry.url)) {
                    Image(nsImage: icon).resizable().interpolation(.high)
                } else {
                    Image(systemName: "globe").foregroundStyle(.secondary)
                }
            }
            .frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.title.isEmpty ? URLInput.display(entry.url) : entry.title)
                    .font(.system(size: 13))
                    .lineLimit(1)
                Text(URLInput.display(entry.url))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 12)
            Text(entry.lastVisit.formatted(date: .omitted, time: .shortened))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 3)
        .help(entry.url)
    }
}
