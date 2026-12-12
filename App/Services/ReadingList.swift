import AppKit

/// Bookmarks › Reading List: pages kept to read later, as in Safari. Each is unread until it is opened from
/// the list (the menu, or the address bar's suggestion), then read; the list keeps both, the unread first.
/// The pages are in the history database (HistoryStore's reading_list table), beside the bookmarks.
///
/// A copy of each page is kept too, so it can be read without the network: one web archive (MHTML) file
/// per page in the `reading-list` folder of Wink's state, as Save Page As writes it. It's taken from an
/// everyday window's page, as it was on screen when it was added (a link added from its menu, or a page added
/// from a private window, gets its copy the next time it has loaded in an everyday window: a private
/// window's page is never kept). Choosing a page from the list while the Mac is offline opens its copy.
/// Taking a page off the list deletes its copy.
@MainActor
final class ReadingList {
    static let shared = ReadingList()

    /// Where the copies are, one file each, readable by this user only.
    let folder = WinkPaths.shared.state.appendingPathComponent("reading-list", isDirectory: true)

    /// The pages on the list (the database has the rest of what's known of them): for the menus, which ask as
    /// they're drawn.
    private var listed = Set<String>()
    /// The pages on the list with no copy yet: one is kept the next time such a page has loaded in an everyday tab.
    private var waitingForCopy = Set<String>()
    /// The pages whose copy is being taken now (one at a time each).
    private var copying = Set<String>()

    /// At launch: the folder, made private, the pages still waiting for a copy, and the files no page has
    /// (one written as Wink quit, before the list was told of it).
    func start() {
        let files = FileManager.default
        try? files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let entries = HistoryStore.shared.readingList()
        listed = Set(entries.map(\.url))
        waitingForCopy = Set(entries.filter { $0.saved.isEmpty }.map(\.url))
        let kept = HistoryStore.shared.readingListCopies()
        for name in (try? files.contentsOfDirectory(atPath: folder.path)) ?? [] where !kept.contains(name) {
            try? files.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    func contains(_ url: String) -> Bool { listed.contains(url) }

    /// The page in front of a tab, to read later (the latest added, unread), with a copy of it as it is now,
    /// if it's an everyday window's.
    func add(_ tab: Tab) {
        guard tab.hasPage, HistoryStore.isRecordable(tab.url) else { return }
        let url = tab.url
        HistoryStore.shared.addToReadingList(url: url, title: tab.displayTitle)
        listed.insert(url)
        waitingForCopy.insert(url)
        // (A page still loading gets its copy once it has: pageLoaded.)
        if Self.mayCopy(tab), !tab.isLoading { keepCopy(of: tab, url: url, after: .zero) }
    }

    /// A link, from its menu: kept with its words as its title until the page itself has been seen.
    func add(link: String, title: String) {
        guard HistoryStore.isRecordable(link) else { return }
        let words = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        HistoryStore.shared.addToReadingList(url: link, title: String(words.prefix(200)))
        listed.insert(link)
        waitingForCopy.insert(link)
    }

    /// Takes a page off the list, its copy with it.
    func remove(_ url: String) {
        listed.remove(url)
        waitingForCopy.remove(url)
        deleteCopies(HistoryStore.shared.removeFromReadingList(url))
    }

    /// Bookmarks › Reading List › Clear Read Items: every page read goes, with its copy.
    func clearRead() {
        let read = Set(HistoryStore.shared.readingList().filter { $0.read != nil }.map(\.url))
        listed.subtract(read)
        waitingForCopy.subtract(read)
        deleteCopies(HistoryStore.shared.removeFromReadingList(nil))
    }

    func markAllRead() { HistoryStore.shared.markAllReadingListRead() }

    /// A page chosen from the list (the menu, or the address bar): it's read now, and opens in `window` (with
    /// none, the window in front), in a new tab if asked. With the Mac offline, its copy opens instead, if
    /// it has one.
    func open(_ url: String, in window: BrowserWindowController?, inNewTab: Bool) {
        guard let app = AppDelegate.shared else { return }
        let entry = HistoryStore.shared.readingListEntry(url)
        if entry != nil { HistoryStore.shared.markReadingListEntry(url, read: true) }
        let window = window ?? app.activeWindow ?? app.makeWindow(isPrivate: false)
        if !Connectivity.shared.isOnline, let copy = entry.flatMap(copyFile) {
            window.show(copy.absoluteString, inNewTab: inNewTab)
            window.flash("Offline: the copy kept with your Reading List")
        } else {
            window.show(url, inNewTab: inNewTab)
        }
    }

    /// The copy kept of a page of the list, by its address, if there is one.
    func copy(of url: String) -> URL? {
        guard HistoryStore.isRecordable(url) else { return nil }
        return HistoryStore.shared.readingListEntry(url).flatMap(copyFile)
    }

    /// The copy kept of a page of the list, if it has one and it's there.
    func copyFile(_ entry: ReadingListEntry) -> URL? {
        guard Self.isCopyName(entry.saved) else { return nil }
        let file = folder.appendingPathComponent(entry.saved)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// A page has loaded in a tab: if it's a page of the list with no copy yet, and an everyday window's,
    /// a copy is kept now (a moment on, for what the page's scripts put in), and its title is the page's.
    func pageLoaded(in tab: Tab) {
        guard waitingForCopy.contains(tab.url), Self.mayCopy(tab) else { return }
        HistoryStore.shared.setReadingListTitle(tab.url, title: tab.title)
        keepCopy(of: tab, url: tab.url, after: .seconds(1))
    }

    /// Whether a tab's page may be kept as a copy: an everyday window's own page, the user's (no private or
    /// agent's tab: their pages are kept nowhere), one that came (no error page), and a web page. (As the
    /// engine says a page has loaded, the tab may still say it's loading: that's for its parts.)
    private static func mayCopy(_ tab: Tab) -> Bool {
        !tab.isPrivate && tab.profileKind == .standard && tab.agentOwnerID == nil && tab.loadFailure == nil
            && tab.hasPage && tab.webView != nil
    }

    private func keepCopy(of tab: Tab, url: String, after delay: Duration) {
        guard !copying.contains(url) else { return }
        copying.insert(url)
        Task { @MainActor [self, weak tab] in
            defer { copying.remove(url) }
            if delay > .zero { try? await Task.sleep(for: delay) }
            // Still that page, still loaded, and a document a web archive can hold (not a PDF or a picture).
            guard let tab, tab.url == url, Self.mayCopy(tab),
                  let type = try? await tab.cdp.evaluateInPage("document.contentType") as? String,
                  ["text/html", "application/xhtml+xml"].contains(type), tab.url == url,
                  let archive = await BrowserWindowController.webArchive(of: tab) else { return }
            let name = UUID().uuidString + ".mhtml"
            let file = folder.appendingPathComponent(name)
            guard (try? archive.write(to: file, options: .atomic)) != nil else { return }
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let (before, kept) = HistoryStore.shared.setReadingListCopy(url, saved: name)
            deleteCopies([before])
            if kept {
                waitingForCopy.remove(url)
            } else {
                deleteCopies([name])  // (taken off the list meanwhile)
            }
        }
    }

    /// A name of a copy as Wink gives them: a file in the folder, and nothing else.
    private static func isCopyName(_ name: String) -> Bool {
        name.hasSuffix(".mhtml") && !name.contains("/") && !name.hasPrefix(".")
    }

    private func deleteCopies(_ names: [String]) {
        for name in names where Self.isCopyName(name) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// Development (DebugDriver): `reading-list unread=[title=url+copy ; …] read=[…] waiting=N files=N`
    /// ("+copy" when its copy is there, "-copy" when there's none).
    var debugSummary: String {
        let entries = HistoryStore.shared.readingList()
        func describe(_ entry: ReadingListEntry) -> String {
            "\(entry.title)=\(entry.url)\(copyFile(entry) == nil ? "-copy" : "+copy")"
        }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.count ?? 0
        return "reading-list unread=[" + entries.filter { $0.read == nil }.map(describe).joined(separator: " ; ")
            + "] read=[" + entries.filter { $0.read != nil }.map(describe).joined(separator: " ; ")
            + "] waiting=\(waitingForCopy.count) files=\(files)"
    }
}

/// Bookmarks › Reading List, drawn up each time it opens: the pages not read yet, the latest added first, then
/// the ones read, the latest read first. Choosing one opens it (with ⌘ held, in a new tab) and marks it read.
@MainActor
final class ReadingListMenu: NSObject, NSMenuDelegate {
    static let shared = ReadingListMenu()

    private static let unreadShown = 25
    private static let readShown = 10

    func menuNeedsUpdate(_ menu: NSMenu) {
        // (A ⌘ key looking for its item asks too: the list has no keys.)
        if let event = NSApp.currentEvent, event.type == .keyDown, event.modifierFlags.contains(.command) { return }
        rebuild(menu)
    }

    func rebuild(_ menu: NSMenu) {
        menu.removeAllItems()
        let entries = HistoryStore.shared.readingList()
        let unread = entries.filter { $0.read == nil }
        let read = entries.filter { $0.read != nil }
        if entries.isEmpty {
            let none = NSMenuItem(title: "No Pages to Read", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        for (header, pages, shown) in [("Unread", unread, Self.unreadShown), ("Read", read, Self.readShown)] where !pages.isEmpty {
            menu.addItem(.sectionHeader(title: header))
            for page in pages.prefix(shown) {
                var title = page.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if title.isEmpty { title = URLInput.display(page.url) }
                if title.count > 64 { title = title.prefix(63) + "…" }
                let row = HistoryMenu.shared.row(title, url: page.url, action: #selector(open(_:)))
                row.target = self
                row.representedObject = page.url
                menu.addItem(row)
            }
        }
        menu.addItem(.separator())
        let markAll = NSMenuItem(title: "Mark All as Read", action: unread.isEmpty ? nil : #selector(markAllRead(_:)), keyEquivalent: "")
        markAll.target = self
        menu.addItem(markAll)
        let clear = NSMenuItem(title: "Clear Read Items", action: read.isEmpty ? nil : #selector(clearRead(_:)), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)
    }

    @objc func open(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? String else { return }
        let inNewTab = NSApp.currentEvent?.modifierFlags.contains(.command) ?? false
        ReadingList.shared.open(url, in: nil, inNewTab: inNewTab)
    }

    @objc private func markAllRead(_ sender: NSMenuItem) { ReadingList.shared.markAllRead() }
    @objc private func clearRead(_ sender: NSMenuItem) { ReadingList.shared.clearRead() }
}
