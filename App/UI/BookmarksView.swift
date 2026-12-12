import AppKit
import SwiftUI

/// Bookmarks › Show All Bookmarks (⌥⌘B), as Safari's and Chrome's bookmark managers: every bookmark over the
/// window's page, Wink's own (⌘D) first, then each folder brought from another browser or a file, the latest added
/// first in each, with a search for words of an address or a title. A double-click or Return opens one in the tab
/// (and puts the view away); with ⌘, or Open in New Tab, it opens in a new tab behind, and the view stays. Rename…
/// names a bookmark in the view's field (its search while nothing is being renamed); Delete, or the right-click
/// menu, takes bookmarks away (a folder heading's: the folder, an import's say), and Edit › Undo (⌘Z) puts them
/// back, as in Safari. Shown in any window, a private one too: bookmarks are no window's own. Another tab in front,
/// or another page asked for in the window, puts it away, as does the History view coming up (one at a time).
@MainActor @Observable
final class BookmarksBrowser {
    @ObservationIgnored weak var controller: BrowserWindowController?

    /// What the search field has: only the bookmarks whose address or title has it.
    var query = "" {
        didSet { if query != oldValue { reload() } }
    }
    /// The bookmarks chosen (their addresses): what Delete and the menu act on.
    var selection = Set<String>()
    private(set) var entries: [BookmarkEntry] = []
    /// The bookmark being renamed (its address), if one is: the view's field has its name then, not the search.
    private(set) var renaming: String?
    /// The name in the field while renaming.
    var draft = ""
    /// Counts the times a renaming ended: the list takes the keys back each time.
    private(set) var renamingEnded = 0
    /// The tab it was shown over: another one in front puts it away.
    @ObservationIgnored private(set) var shownOver: UUID?
    @ObservationIgnored private var reloadAsked = false

    var isShown: Bool { controller?.state.bookmarksShown ?? false }

    /// Shows it (anew: the search empty, nothing chosen), with the keys in its search field.
    func show() {
        guard let controller else { return }
        _ = Self.watch
        controller.history.hide()  // (one at a time)
        controller.state.bookmarksShown = true
        shownOver = controller.state.activeTabID
        selection = []
        renaming = nil
        if query.isEmpty { reload() } else { query = "" }  // (a new query loads them)
        controller.root.content.focusLibrarySearch()
    }

    func hide() {
        guard isShown else { return }
        // (A name being given: its editing ends as the name's, the keys going to the page now. Once the field is the
        // search's again, its text would be the search's.)
        if renaming != nil { controller?.root.content.giveLibraryKeysToPage() }
        controller?.state.bookmarksShown = false
        selection = []
        renaming = nil
        entries = []
    }

    func toggle() { isShown ? hide() : show() }

    func reload() {
        guard isShown else { return }
        entries = HistoryStore.shared.allBookmarks(matching: query)
        selection.formIntersection(entries.map(\.url))
        if let renaming, !entries.contains(where: { $0.url == renaming }) { endRenaming() }  // (gone meanwhile)
    }

    /// A shown Bookmarks view follows the bookmarks as they change (⌘D in another window, an import), a moment after.
    private static let watch: Void = {
        NotificationCenter.default.addObserver(forName: HistoryStore.bookmarksDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                for window in AppDelegate.shared?.windows ?? [] where window.state.bookmarksShown { window.bookmarks.bookmarksChanged() }
            }
        }
    }()

    private func bookmarksChanged() {
        guard isShown, !reloadAsked else { return }
        reloadAsked = true
        DispatchQueue.main.async { [weak self] in
            self?.reloadAsked = false
            self?.reload()
        }
    }

    /// The bookmarks by folder: Wink's own, then each folder brought from another browser.
    struct Folder: Identifiable {
        let id: String  // (the folder's name, "" for Wink's own)
        var title: String { id.isEmpty ? "Bookmarks" : id }
        var entries: [BookmarkEntry]
    }

    var folders: [Folder] {
        var folders: [Folder] = []
        for entry in entries {
            if folders.last?.id == entry.folder {
                folders[folders.count - 1].entries.append(entry)
            } else {
                folders.append(Folder(id: entry.folder, entries: [entry]))
            }
        }
        return folders
    }

    /// `urls` in the list's order.
    func ordered(_ urls: Set<String>) -> [String] {
        entries.map(\.url).filter { urls.contains($0) }
    }

    /// Opens bookmarks: one in the tab (the view goes away), or each in a new tab behind (the view stays), or in a
    /// new window (of the window's kind: a private window's bookmark opens privately).
    func open(_ urls: [String], inNewTab: Bool, inNewWindow: Bool = false) {
        guard let controller, let first = urls.first else { return }
        if inNewWindow {
            let window = AppDelegate.shared?.makeWindow(isPrivate: controller.state.isPrivate)
            urls.forEach { window?.newTab(url: $0, activate: true) }
            return
        }
        if inNewTab || urls.count > 1 {
            let listed = Dictionary(entries.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
            controller.openInTabs(urls.map { listed[$0] ?? BookmarkEntry(url: $0, title: "", folder: "", added: Date()) },
                                  showFirst: false)
            return
        }
        hide()
        controller.show(first, inNewTab: false)
    }

    /// Takes bookmarks away (and out of the files), with the icons of the sites nothing else needs. Undo puts them
    /// back (named `undoName`, or for how many went).
    func delete(_ urls: Set<String>, undoName: String? = nil) {
        guard !urls.isEmpty else { return }
        let gone = HistoryStore.shared.deleteBookmarks(urls: ordered(urls) + urls.subtracting(entries.map(\.url)))
        guard !gone.isEmpty else { return }
        let hosts = Set(gone.map { Site.host(of: $0.url) }.filter { !$0.isEmpty })
        let forgotten = hosts.subtracting(HistoryStore.shared.knownHosts(among: hosts))
        if !forgotten.isEmpty { FaviconCache.shared.forget { forgotten.contains($0) } }
        selection.subtract(urls)
        reload()
        registerUndo(undoName ?? (gone.count == 1 ? "Delete Bookmark" : "Delete \(gone.count) Bookmarks")) {
            $0.restore(gone, undoName: undoName)
        }
    }

    private func restore(_ entries: [BookmarkEntry], undoName: String?) {
        HistoryStore.shared.setBookmarks(entries)
        reload()
        selection = Set(entries.map(\.url)).intersection(self.entries.map(\.url))
        registerUndo(undoName ?? (entries.count == 1 ? "Delete Bookmark" : "Delete \(entries.count) Bookmarks")) {
            $0.delete(Set(entries.map(\.url)), undoName: undoName)
        }
    }

    /// Takes away a folder's every bookmark and its folders' (an import's, say), whatever the search shows; Undo
    /// puts them back.
    func deleteFolder(_ folder: String) {
        delete(Set(HistoryStore.shared.bookmarks(inFolder: folder).map(\.url)), undoName: "Delete Folder")
    }

    /// Names a bookmark anew (Undo gives it its name back). A name of nothing but spaces leaves it as it was.
    func rename(_ url: String, to title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let entry = entries.first(where: { $0.url == url }) ?? HistoryStore.shared.allBookmarks(matching: url)
            .first(where: { $0.url == url }), entry.title != title else { return }
        HistoryStore.shared.renameBookmark(url: url, title: title)
        reload()
        registerUndo("Rename Bookmark") { $0.rename(url, to: entry.title) }
    }

    /// Rename…: the view's field has the bookmark's name, and the keys: Return (or Save) keeps what's written
    /// there, Escape (or Cancel) the name it had.
    func startRenaming(_ url: String) {
        guard let entry = entries.first(where: { $0.url == url }) else { return }
        controller?.window?.makeFirstResponder(nil)  // (a search being typed ends as the search's)
        selection = [url]
        draft = entry.title
        renaming = url
        DispatchQueue.main.async { [weak self] in self?.controller?.root.content.focusLibrarySearch() }  // (once it's the name's)
    }

    /// The name written kept (Return, Save), if a bookmark is being renamed.
    func finishRenaming() {
        guard let url = renaming else { return }
        let title = draft
        endRenaming()
        rename(url, to: title)
    }

    /// The renaming over, the name as it was (Escape, Cancel); the list takes the keys.
    func endRenaming() {
        guard renaming != nil else { return }
        controller?.window?.makeFirstResponder(nil)  // (the field's editing ends while it's still the name's)
        renaming = nil
        renamingEnded += 1
    }

    private func registerUndo(_ name: String, _ action: @escaping @MainActor (BookmarksBrowser) -> Void) {
        guard let undo = controller?.window?.undoManager else { return }
        undo.registerUndo(withTarget: self) { browser in MainActor.assumeIsolated { action(browser) } }
        undo.setActionName(name)
    }

    struct Item {
        let title: String
        let perform: () -> Void
    }

    /// The right-click menu for bookmarks of the list (the one clicked, or the ones chosen with it), in order; nil
    /// where a line divides them.
    func menuItems(for urls: [String]) -> [Item?] {
        guard let first = urls.first else { return [] }
        if urls.count > 1 {
            return [Item(title: "Open \(urls.count) Bookmarks in New Tabs") { [self] in open(urls, inNewTab: true) },
                    nil,
                    Item(title: "Delete \(urls.count) Bookmarks") { [self] in delete(Set(urls)) }]
        }
        return [
            Item(title: "Open") { [self] in open([first], inNewTab: false) },
            Item(title: "Open in New Tab") { [self] in open([first], inNewTab: true) },
            Item(title: "Open in New Window") { [self] in open([first], inNewTab: false, inNewWindow: true) },
            nil,
            Item(title: "Copy Link") { NSPasteboard.copy(first) },
            nil,
            Item(title: "Rename…") { [self] in startRenaming(first) },
            Item(title: "Delete") { [self] in delete([first]) },
        ]
    }

    /// The right-click menu of a folder's heading (none for Wink's own, which is no folder).
    func folderMenuItems(for folder: String) -> [Item?] {
        let open = Item(title: "Open in New Tabs") { [self] in openFolder(folder) }
        guard !folder.isEmpty else { return [open] }
        return [open, nil, Item(title: "Delete Folder") { [self] in deleteFolder(folder) }]
    }

    /// A heading's Open in New Tabs: the folder's bookmarks, and its folders', in tabs behind the one in front, as
    /// bookmarks chosen open (the view stays); Wink's own heading, the bookmarks in no folder.
    func openFolder(_ folder: String) {
        let kept = folder.isEmpty ? HistoryStore.shared.bookmarks(directlyIn: "") : HistoryStore.shared.bookmarks(inFolder: folder)
        controller?.openFolderInTabs(kept, showFirst: false)
    }

    /// Development (DebugDriver): `bookmarks shown= query= count= renaming= draft= selected=[…] folders=[Bookmarks:
    /// title=url ; … | Other: …]` (the folders last: titles may hold anything).
    var debugSummary: String {
        let listed = folders.map { folder in
            folder.title + ": " + folder.entries.map { "\($0.title)=\($0.url)" }.joined(separator: " ; ")
        }.joined(separator: " | ")
        return "bookmarks shown=\(isShown) query=\(query) count=\(entries.count) renaming=\(renaming ?? "-") draft=\(draft) "
            + "selected=[\(ordered(selection).joined(separator: ","))] folders=[\(listed)]"
    }
}

/// The Bookmarks view itself, over the page (ContentContainerView).
struct BookmarksListView: View {
    @Bindable var browser: BookmarksBrowser
    /// The list has the keys (from the search, with ↓ or Return; after a renaming).
    @FocusState private var listHasKeys: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(browser.renaming == nil ? "Bookmarks" : "Rename Bookmark").font(.system(size: 20, weight: .semibold))
                Spacer(minLength: 16)
                // (One field, the same one, so that it keeps the keys: the search, or the name being given.)
                TextField(browser.renaming == nil ? "Search Bookmarks" : "Name",
                          text: browser.renaming == nil ? $browser.query : $browser.draft)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
                    // ↓ or Return goes on to the bookmarks found, the first chosen: Return again opens it. While
                    // renaming, Return keeps the name and Escape the one it had.
                    .onKeyPress(.downArrow) { browser.renaming == nil && toList() ? .handled : .ignored }
                    .onKeyPress(.return) {
                        if browser.renaming != nil {
                            browser.finishRenaming()
                            return .handled
                        }
                        return toList() ? .handled : .ignored
                    }
                    .onKeyPress(.escape) {
                        guard browser.renaming != nil else { return .ignored }
                        browser.endRenaming()
                        return .handled
                    }
                if browser.renaming != nil {
                    Button("Cancel") { browser.endRenaming() }
                    Button("Save") { browser.finishRenaming() }
                } else {
                    Button("Done") { browser.hide() }
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 14)
            Divider()
            if browser.entries.isEmpty {
                Text(browser.query.isEmpty ? "No bookmarks yet: ⌘D keeps the page in front, and the File menu brings them from another browser"
                     : "No bookmarks match “\(browser.query)”")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $browser.selection) {
                    ForEach(browser.folders) { folder in
                        Section {
                            ForEach(folder.entries, id: \.url) { entry in
                                BookmarkRow(entry: entry)
                                    .tag(entry.url)
                            }
                        } header: {
                            Text(folder.title)
                                .contextMenu {
                                    let items = browser.folderMenuItems(for: folder.id)
                                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                                        if let item { Button(item.title, action: item.perform) } else { Divider() }
                                    }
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
                .onChange(of: browser.renamingEnded) { listHasKeys = true }
            }
        }
        .frame(maxWidth: 900)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }

    /// The keys to the list, its first bookmark chosen if none is. False when it lists nothing.
    private func toList() -> Bool {
        guard let first = browser.entries.first else { return false }
        if browser.selection.isEmpty { browser.selection = [first.url] }
        listHasKeys = true
        return true
    }
}

private struct BookmarkRow: View {
    let entry: BookmarkEntry

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let icon = FaviconCache.shared.image(for: Site.host(of: entry.url)) {
                    Image(nsImage: icon).resizable().interpolation(.high)
                } else {
                    Image(systemName: "bookmark").foregroundStyle(.secondary)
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
            Text(entry.added.formatted(date: .abbreviated, time: .omitted))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 3)
        .help(entry.url)
    }
}
