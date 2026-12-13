import AppKit

/// The menu bar. Key equivalents are delivered even while web content has
/// focus (CEF forwards unhandled key events to the main menu). Items without
/// an explicit target travel the responder chain, ending at the app delegate.
@MainActor
enum MainMenu {
    /// The items whose keys belong to the browser before any page (see `performBrowserShortcut`).
    private static var browserOwned: [NSMenuItem] = []

    static func build() -> NSMenu {
        browserOwned = []
        let main = NSMenu()
        main.addItem(submenu("Wink", [
            item("About Wink", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApp),
            item("Check for Updates…", #selector(AppDelegate.checkForUpdates(_:))),
            item("Welcome to Wink…", #selector(AppDelegate.showWelcome(_:))),
            .separator(),
            item("Settings…", #selector(AppDelegate.showSettings(_:)), ","),
            item("Privacy Report", #selector(AppDelegate.privacyReportAction(_:))),
            .separator(),
            servicesItem(),
            .separator(),
            item("Hide Wink", #selector(NSApplication.hide(_:)), "h", target: NSApp),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option], target: NSApp),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:)), target: NSApp),
            .separator(),
            browserOwns(item("Quit Wink", #selector(NSApplication.terminate(_:)), "q", target: NSApp)),
        ]))
        main.addItem(submenu("File", [
            browserOwns(item("New Tab", #selector(AppDelegate.newTabAction(_:)), "t")),
            browserOwns(item("New Window", #selector(AppDelegate.newWindowAction(_:)), "n")),
            browserOwns(item("New Private Window", #selector(AppDelegate.newPrivateWindowAction(_:)), "n", [.command, .shift])),
            item("Open File…", #selector(AppDelegate.openFileAction(_:)), "o"),
            item("Open Location…", #selector(AppDelegate.openLocationAction(_:)), "l"),
            .separator(),
            browserOwns(item("Reopen Closed Tab", #selector(AppDelegate.reopenClosedTabAction(_:)), "t", [.command, .shift])),
            browserOwns(item("Close Tab", #selector(AppDelegate.closeTabAction(_:)), "w")),
            browserOwns(item("Close Window", #selector(AppDelegate.closeWindowAction(_:)), "w", [.command, .shift])),
            .separator(),
            item("Import from Another Browser…", #selector(AppDelegate.showImport(_:))),
            // (From Safari or Firefox, whose files Wink can't read: their export, as Safari's File › Import From reads one.)
            item("Import Bookmarks from File…", #selector(AppDelegate.importBookmarksFileAction(_:))),
            item("Export Bookmarks…", #selector(AppDelegate.exportBookmarksAction(_:))),
            .separator(),
            // (⌘S is the sidebar's, as in Arc; Save As is ⇧⌘S on the Mac anyway.)
            item("Save Page As…", #selector(AppDelegate.savePageAction(_:)), "s", [.command, .shift]),
            item("Export as PDF…", #selector(AppDelegate.exportPDFAction(_:))),
            item("Share…", #selector(AppDelegate.shareAction(_:))),
            item("Print…", #selector(AppDelegate.printAction(_:)), "p"),
        ]))
        main.addItem(submenu("Edit", [
            item("Undo", Selector(("undo:")), "z", target: nil),
            item("Redo", Selector(("redo:")), "z", [.command, .shift], target: nil),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x", target: nil),
            item("Copy", #selector(NSText.copy(_:)), "c", target: nil),
            item("Paste", #selector(NSText.paste(_:)), "v", target: nil),
            // Chrome's action, the one Chromium's page view answers (AppKit's text views learn it below).
            item("Paste and Match Style", #selector(NSTextView.pasteAndMatchStyle(_:)), "v", [.command, .option, .shift], target: nil),
            item("Delete", #selector(NSText.delete(_:)), target: nil),
            item("Select All", #selector(NSText.selectAll(_:)), "a", target: nil),
            .separator(),
            item("Find…", #selector(AppDelegate.findAction(_:)), "f"),
            item("Find Next", #selector(AppDelegate.findNextAction(_:)), "g"),
            item("Find Previous", #selector(AppDelegate.findPreviousAction(_:)), "g", [.command, .shift]),
            item("Use Selection for Find", #selector(AppDelegate.useSelectionForFindAction(_:)), "e"),
            .separator(),
            // Safari's and Chrome's typing commands: Chromium's page view answers each of them, and so do
            // AppKit's text views (Wink's own fields).
            submenu("Spelling and Grammar", [
                item("Show Spelling and Grammar", #selector(NSText.showGuessPanel(_:)), ":", target: nil),
                item("Check Document Now", #selector(NSText.checkSpelling(_:)), ";", target: nil),
                .separator(),
                item("Check Spelling While Typing", #selector(AppDelegate.toggleSpellingAction(_:))),
            ]),
            submenu("Substitutions", [
                item("Show Substitutions", #selector(NSTextView.orderFrontSubstitutionsPanel(_:)), target: nil),
                .separator(),
                item("Smart Quotes", #selector(NSTextView.toggleAutomaticQuoteSubstitution(_:)), target: nil),
                item("Smart Dashes", #selector(NSTextView.toggleAutomaticDashSubstitution(_:)), target: nil),
                item("Text Replacement", #selector(NSTextView.toggleAutomaticTextReplacement(_:)), target: nil),
            ]),
            submenu("Transformations", [
                item("Make Upper Case", #selector(NSResponder.uppercaseWord(_:)), target: nil),
                item("Make Lower Case", #selector(NSResponder.lowercaseWord(_:)), target: nil),
                item("Capitalize", #selector(NSResponder.capitalizeWord(_:)), target: nil),
            ]),
            // The selection read aloud by the Mac's voice, as in Safari and Chrome (pages and text fields answer it).
            submenu("Speech", [
                item("Start Speaking", #selector(NSTextView.startSpeaking(_:)), target: nil),
                item("Stop Speaking", #selector(NSTextView.stopSpeaking(_:)), target: nil),
            ]),
            .separator(),
            item("Copy Page Address", #selector(AppDelegate.copyURLAction(_:)), "c", [.command, .shift]),
        ]))
        main.addItem(submenu("View", [
            item("Toggle Sidebar", #selector(AppDelegate.toggleSidebarAction(_:)), "s"),
            item("Tabs on Top", #selector(AppDelegate.toggleTabPlacementAction(_:))),
            item("Winky Sidebar", #selector(AppDelegate.toggleAgentPanelAction(_:)), "j", [.command, .option]),
            item("Downloads", #selector(AppDelegate.toggleDownloadsAction(_:)), "l", [.command, .option]),
            // ⇧⌘J as well, Chrome's key for it.
            alsoBy(item("Downloads (⇧⌘J)", #selector(AppDelegate.toggleDownloadsAction(_:)), "j", [.command, .shift])),
            .separator(),
            item("Show Reader", #selector(AppDelegate.toggleReaderAction(_:)), "r", [.command, .option]),
            item("Translate Page", #selector(AppDelegate.translatePageAction(_:))),
            item("Listen to Page", #selector(AppDelegate.listenAction(_:)), "u", [.command, .shift]),
            item("Pause Listening", #selector(AppDelegate.pauseListeningAction(_:))),
            item("Hide Distracting Items…", #selector(AppDelegate.hideDistractingItemsAction(_:))),
            item("Show Hidden Items", #selector(AppDelegate.showHiddenItemsAction(_:))),
            .separator(),
            item("Reload Page", #selector(AppDelegate.reloadAction(_:)), "r"),
            item("Reload Ignoring Cache", #selector(AppDelegate.hardReloadAction(_:)), "r", [.command, .shift]),
            item("Stop", #selector(AppDelegate.stopAction(_:)), "."),
            .separator(),
            item("Actual Size", #selector(AppDelegate.actualSizeAction(_:)), "0"),
            item("Zoom In", #selector(AppDelegate.zoomInAction(_:)), "+"),
            // ⌘= does the same, with no Shift to hold where "+" is over "=".
            alsoBy(item("Zoom In (⌘=)", #selector(AppDelegate.zoomInAction(_:)), "=")),
            item("Zoom Out", #selector(AppDelegate.zoomOutAction(_:)), "-"),
            .separator(),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control], target: nil),
            item("Enter Picture in Picture", #selector(AppDelegate.pictureInPictureAction(_:))),
            .separator(),
            item("View Page Source", #selector(AppDelegate.viewSourceAction(_:)), "u", [.command, .option]),
            item("Developer Tools", #selector(AppDelegate.devToolsAction(_:)), "i", [.command, .option]),
        ]))
        let history = submenu("History", [
            item("Back", #selector(AppDelegate.backAction(_:)), "["),
            item("Forward", #selector(AppDelegate.forwardAction(_:)), "]"),
            // ⌘← and ⌘→ do the same, as in Safari and Chrome, unless something is being typed: the page has them
            // first (a field in it moves its caret with them), and a text field of Wink's own keeps them
            // (AppDelegate.validateMenuItem). Named apart, so that a shortcut set for "Back" in System Settings
            // isn't set for them too.
            alsoBy(item("Back by Arrow Key", #selector(AppDelegate.backByArrowAction(_:)), arrow(NSLeftArrowFunctionKey))),
            alsoBy(item("Forward by Arrow Key", #selector(AppDelegate.forwardByArrowAction(_:)),
                        arrow(NSRightArrowFunctionKey))),
            .separator(),
            // The History view, as Safari's and Chrome's ⌘Y show theirs (a search of it is in the command bar too).
            item("Show All History", #selector(AppDelegate.showAllHistoryAction(_:)), "y"),
            item("Clear Browsing Data…", #selector(AppDelegate.clearBrowsingDataAction(_:)), "\u{8}", [.command, .shift]),
        ])
        // Below those: what was closed and what was visited lately.
        history.submenu?.delegate = HistoryMenu.shared
        main.addItem(history)
        // Pages kept to read later, as in Safari (whose ⇧⌘D for it is Wink's Pin Tab): drawn up as it opens.
        let readingList = submenu("Reading List", [])
        readingList.submenu?.delegate = ReadingListMenu.shared
        let bookmarks = submenu("Bookmarks", [
            item("Bookmark This Page", #selector(AppDelegate.bookmarkAction(_:)), "d"),
            // (Chrome's ⇧⌘D for it is Wink's Pin Tab, as Safari's ⇧⌘D is its Reading List.)
            item("Bookmark All Tabs…", #selector(AppDelegate.bookmarkAllTabsAction(_:))),
            // The Bookmarks view, as Safari's and Chrome's ⌥⌘B show theirs (a search of them is in the address bar too).
            item("Show All Bookmarks", #selector(AppDelegate.showAllBookmarksAction(_:)), "b", [.command, .option]),
            .separator(),
            item("Add to Reading List", #selector(AppDelegate.readingListAction(_:))),
            readingList,
        ])
        // Below those: Wink's own bookmarks, the latest first, then each folder as a menu of its own.
        bookmarks.submenu?.delegate = BookmarksMenu.shared
        main.addItem(bookmarks)
        main.addItem(submenu("Agents", [
            item("Ask Winky", #selector(AppDelegate.toggleWinkyBarAction(_:)), "j"),
            item("Share This Tab with Agents", #selector(AppDelegate.shareTabWithAgentsAction(_:)), "e", [.command, .shift]),
            item("Stop All Agents", #selector(AppDelegate.stopAgentsAction(_:)), ".", [.command, .shift]),
            .separator(),
            item("Connect Claude Code…", #selector(AppDelegate.connectClaudeCodeAction(_:))),
            item("Agent Settings…", #selector(AppDelegate.showSettings(_:))),
        ]))
        var windowItems: [NSMenuItem] = [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m", target: nil),
            item("Zoom", #selector(NSWindow.performZoom(_:)), target: nil),
            .separator(),
            browserOwns(item("Select Next Tab", #selector(AppDelegate.nextTabAction(_:)), "]", [.command, .shift])),
            browserOwns(item("Select Previous Tab", #selector(AppDelegate.previousTabAction(_:)), "[", [.command, .shift])),
            // ⌃⇥ does the same; the menu lists the pair once.
            browserOwns(alsoBy(item("Next Tab", #selector(AppDelegate.nextTabAction(_:)), "\t", [.control]))),
            // (With Shift held the Tab key sends "back tab", not a tab: that is the character to name.)
            browserOwns(alsoBy(item("Previous Tab", #selector(AppDelegate.previousTabAction(_:)), "\u{19}", [.control, .shift]))),
            // ⌥⌘→ and ⌥⌘← as well, Chrome's keys for them.
            browserOwns(alsoBy(item("Next Tab by Arrow Key", #selector(AppDelegate.nextTabAction(_:)),
                                    arrow(NSRightArrowFunctionKey), [.command, .option]))),
            browserOwns(alsoBy(item("Previous Tab by Arrow Key", #selector(AppDelegate.previousTabAction(_:)),
                                    arrow(NSLeftArrowFunctionKey), [.command, .option]))),
            item("Pin Tab", #selector(AppDelegate.pinTabAction(_:)), "d", [.command, .shift]),
            item("Move Tab to New Window", #selector(AppDelegate.moveTabToNewWindowAction(_:))),
            item("Merge All Windows", #selector(AppDelegate.mergeAllWindowsAction(_:))),
            .separator(),
            // What each tab takes of memory and the processor, as in Chrome's Window menu.
            item("Task Manager", #selector(AppDelegate.taskManagerAction(_:))),
            .separator(),
        ]
        for index in 0..<9 {
            let menuItem = item(index == 8 ? "Last Tab" : "Tab \(index + 1)", #selector(AppDelegate.selectTabAction(_:)),
                                "\(index + 1)")
            menuItem.tag = index
            windowItems.append(menuItem)
        }
        windowItems.append(.separator())
        windowItems.append(item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:)), target: NSApp))
        let windowMenu = submenu("Window", windowItems)
        NSApp.windowsMenu = windowMenu.submenu
        main.addItem(windowMenu)

        // Help: macOS puts its search field on top, which finds any command in these menus.
        let helpItems = HelpPage.allCases.map { page -> NSMenuItem in
            let menuItem = item(page.title, #selector(AppDelegate.helpAction(_:)), page == .guide ? "?" : "")
            menuItem.tag = page.rawValue
            return menuItem
        }
        let help = submenu("Help", Array(helpItems.prefix(3)) + [.separator()] + Array(helpItems.dropFirst(3)))
        NSApp.helpMenu = help.submenu
        main.addItem(help)
        return main
    }

    private static func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        items.forEach { menu.addItem($0) }
        menu.delegate = MenuTidier.shared
        item.submenu = menu
        return item
    }

    /// A second shortcut for a command the menu already lists: it works, and isn't shown.
    /// A key press that belongs to the browser, as in Chrome: the keys that open, close and switch tabs and
    /// windows, and Quit. They go to the menu bar before the page sees them. Every other key goes to the page
    /// first (⌘S, ⌘P or ⌘F in a web app that has its own) and reaches the menus only if the page lets it
    /// through. So no page can keep you in it by swallowing ⌘W, and a page that stopped answering can't
    /// hold up ⌘T or ⌘Q. In page fullscreen (a video, a game) only Quit is kept back, as in Chrome (Esc leaves
    /// fullscreen whatever the page does). Whether the menu bar took the press.
    static func performBrowserShortcut(_ event: NSEvent, inPageFullscreen: Bool) -> Bool {
        guard event.type == .keyDown,
              let item = browserOwned.first(where: { pressed(event, is: $0) }),
              !inPageFullscreen || item.action == #selector(NSApplication.terminate(_:)) else { return false }
        return NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
    }

    /// Whether a key press is an item's key equivalent, its modifiers exactly.
    private static func pressed(_ event: NSEvent, is item: NSMenuItem) -> Bool {
        let relevant: NSEvent.ModifierFlags = [.command, .shift, .option, .control]
        var key = item.keyEquivalent
        guard !key.isEmpty else { return false }
        var wanted = item.keyEquivalentModifierMask.intersection(relevant)
        if key != key.lowercased() { wanted.insert(.shift); key = key.lowercased() }  // "T" stands for ⇧T
        guard event.modifierFlags.intersection(relevant) == wanted else { return false }
        // What the key types with its modifiers (a layout that isn't Latin types Latin letters with ⌘ held),
        // with Shift alone (⇧⇥ is "back tab"), and with none.
        return [event.characters, event.charactersIgnoringModifiers, event.characters(byApplyingModifiers: [])]
            .contains { $0?.lowercased() == key }
    }

    private static func browserOwns(_ item: NSMenuItem) -> NSMenuItem {
        browserOwned.append(item)
        return item
    }

    /// An arrow key as a key equivalent (NSLeftArrowFunctionKey…).
    private static func arrow(_ key: Int) -> String {
        UnicodeScalar(UInt32(key)).map { String(Character($0)) } ?? ""
    }

    private static func alsoBy(_ item: NSMenuItem) -> NSMenuItem {
        item.isHidden = true
        item.allowsKeyEquivalentWhenHidden = true
        return item
    }

    private static func item(_ title: String, _ action: Selector, _ key: String = "",
                             _ modifiers: NSEvent.ModifierFlags = [.command], target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        item.target = target
        return item
    }

    private static func servicesItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "Services")
        item.submenu = menu
        NSApp.servicesMenu = menu
        return item
    }
}

/// macOS adds commands of its own to menus named Edit and View (dictation,
/// emoji, full screen), and has been seen to add one twice, or next to
/// Wink's own. Just before a menu opens, each command is in it once.
@MainActor
final class MenuTidier: NSObject, NSMenuDelegate {
    static let shared = MenuTidier()

    func menuNeedsUpdate(_ menu: NSMenu) { Self.tidy(menu) }

    static func tidy(_ menu: NSMenu) {
        var seen = Set<String>()
        for item in menu.items where !item.isSeparatorItem && !item.hasSubmenu {
            guard let action = item.action else { continue }
            // The same title, doing the same thing to the same receiver. (Two
            // windows of one name in the Window menu are two receivers: both stay.)
            let receiver = (item.target as AnyObject?).map { "\(ObjectIdentifier($0).hashValue)" } ?? "-"
            if !seen.insert("\(item.title)\n\(NSStringFromSelector(action))\n\(receiver)").inserted { menu.removeItem(item) }
        }
    }
}

/// Where the Help menu's items lead: Wink's own pages, opened in a tab.
enum HelpPage: Int, CaseIterable {
    case guide, shortcuts, privacy, report

    var title: String {
        switch self {
        case .guide: return "Wink Help"
        case .shortcuts: return "Keyboard Shortcuts"
        case .privacy: return "What Wink Keeps Private"
        case .report: return "Report a Problem…"
        }
    }

    var url: String {
        let project = "https://github.com/wink-browser/wink"
        switch self {
        case .guide: return project + "#readme"
        case .shortcuts: return project + "#and-its-a-good-browser"
        case .privacy: return project + "/blob/main/docs/PRIVACY.md"
        case .report: return project + "/issues/new/choose"
        }
    }
}

/// The lists at the foot of the History menu, drawn up each time it opens:
/// the tabs and windows closed lately (choosing one brings it back) and the
/// pages visited lately (choosing one opens it; with ⌘ held, in a new tab).
@MainActor
final class HistoryMenu: NSObject, NSMenuDelegate {
    static let shared = HistoryMenu()

    /// Marks the items of the lists: everything from the first one on is redrawn.
    private static let listTag = 7001
    private static let closedShown = 8
    private static let visitedShown = 12

    func menuNeedsUpdate(_ menu: NSMenu) {
        // A ⌘ key looking for its menu item asks too. The lists have no keys,
        // so there is nothing in them for it.
        if let event = NSApp.currentEvent, event.type == .keyDown, event.modifierFlags.contains(.command) { return }
        rebuild(menu)
    }

    func rebuild(_ menu: NSMenu) {
        if let first = menu.items.firstIndex(where: { $0.tag == Self.listTag }) {
            while menu.items.count > first { menu.removeItem(at: first) }
        }
        var items: [NSMenuItem] = []
        let closed = RecentlyClosed.shared.entries.suffix(Self.closedShown).reversed()
        if !closed.isEmpty {
            items += [.separator(), .sectionHeader(title: "Recently Closed")]
            for entry in closed {
                let row = row(entry.menuTitle, url: entry.page.url, action: #selector(reopen(_:)))
                row.representedObject = entry.id
                if entry.isWindow {
                    row.image = NSImage(systemSymbolName: "macwindow", accessibilityDescription: "Window")
                }
                items.append(row)
            }
        }
        let visited = HistoryStore.shared.recent(limit: Self.visitedShown)
        if !visited.isEmpty {
            items += [.separator(), .sectionHeader(title: "Recently Visited")]
            for page in visited {
                var title = page.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if title.isEmpty { title = URLInput.display(page.url) }
                if title.count > 64 { title = title.prefix(63) + "…" }
                let row = row(title, url: page.url, action: #selector(visit(_:)))
                row.representedObject = page.url
                items.append(row)
            }
        }
        for item in items {
            item.tag = Self.listTag
            menu.addItem(item)
        }
    }

    func row(_ title: String, url: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.toolTip = url
        if let icon = FaviconCache.shared.image(for: Site.host(of: url))?.copy() as? NSImage {
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
        }
        return item
    }

    @objc private func reopen(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { RecentlyClosed.shared.reopen(id) }
    }

    @objc func visit(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? String, let app = AppDelegate.shared else { return }
        let inNewTab = NSEvent.choosingWithCommand
        (app.activeWindow ?? app.makeWindow(isPrivate: false)).show(url, inNewTab: inNewTab)
    }
}

/// The bookmarks, at the foot of the Bookmarks menu, drawn up each time it
/// opens, as Safari's and Chrome's list theirs: Wink's own (those in no
/// folder), the latest first, then each folder (brought from another browser
/// or a file, or made by Bookmark All Tabs) as a menu of its own, drawn up as
/// it opens: its folders, its bookmarks, and Open in New Tabs. Choosing a
/// bookmark opens it (with ⌘ held, in a new tab). The rest are a search away,
/// in the command bar, and all of them in the Bookmarks view.
@MainActor
final class BookmarksMenu: NSObject, NSMenuDelegate {
    static let shared = BookmarksMenu()

    /// Marks the list's items: everything from the first one on is redrawn.
    private static let listTag = 7002
    /// How many of Wink's own the menu lists, and of a folder's in its menu.
    private static let shown = 20
    static let shownInFolder = 200

    /// The folders' menus while the menu bar has them (a menu holds its delegate weakly).
    private var folderMenus: [BookmarkFolderMenu] = []

    func menuNeedsUpdate(_ menu: NSMenu) {
        // (A ⌘ key looking for its item asks too: the list has no keys.)
        if let event = NSApp.currentEvent, event.type == .keyDown, event.modifierFlags.contains(.command) { return }
        rebuild(menu)
    }

    func rebuild(_ menu: NSMenu) {
        if let first = menu.items.firstIndex(where: { $0.tag == Self.listTag }) {
            while menu.items.count > first { menu.removeItem(at: first) }
        }
        folderMenus.removeAll()
        let own = HistoryStore.shared.bookmarks(directlyIn: "", limit: Self.shown)
        let folders = Self.folders(in: "", among: HistoryStore.shared.bookmarkFolders())
        guard !own.isEmpty || !folders.isEmpty else { return }
        let items: [NSMenuItem] = [.separator()] + own.map(Self.row) + folders.map(folderItem)
        for item in items {
            item.tag = Self.listTag
            menu.addItem(item)
        }
    }

    /// A bookmark's item: its title (or address), its site's icon.
    static func row(_ bookmark: BookmarkEntry) -> NSMenuItem {
        var title = bookmark.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { title = URLInput.display(bookmark.url) }
        if title.count > 64 { title = title.prefix(63) + "…" }
        let row = HistoryMenu.shared.row(title, url: bookmark.url, action: #selector(HistoryMenu.visit(_:)))
        row.representedObject = bookmark.url
        return row
    }

    /// A folder's item (`path` names it with the folders above it): its own name, opening its menu.
    func folderItem(_ path: String) -> NSMenuItem {
        let name = path.components(separatedBy: " › ").last ?? path
        let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        let submenu = NSMenu(title: name)
        let filler = BookmarkFolderMenu(path: path)
        folderMenus.append(filler)
        submenu.delegate = filler
        item.submenu = submenu
        return item
    }

    /// The folders right inside `parent` ("" for those in none), named with the folders above them, by name:
    /// from every folder that has bookmarks (one whose folders alone have some is there too).
    static func folders(in parent: String, among paths: [String]) -> [String] {
        let prefix = parent.isEmpty ? "" : parent + " › "
        var found: [String] = []
        var seen = Set<String>()
        for path in paths where path.count > prefix.count && path.hasPrefix(prefix) {
            let name = String(path.dropFirst(prefix.count)).components(separatedBy: " › ")[0]
            if seen.insert(name).inserted { found.append(prefix + name) }
        }
        return found.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }
}

/// A folder's menu in the Bookmarks menu, drawn up as it opens: the folders in it, its bookmarks (the latest
/// first, so many of them as `BookmarksMenu.shownInFolder`, the rest in the Bookmarks view), then Open in New Tabs,
/// for its bookmarks and its folders', the first in front.
@MainActor
final class BookmarkFolderMenu: NSObject, NSMenuDelegate {
    let path: String

    init(path: String) { self.path = path }

    // (It has no keys: a ⌘ key looking for its item never draws it up.)
    func menuHasKeyEquivalent(_ menu: NSMenu, for event: NSEvent, target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
                              action: UnsafeMutablePointer<Selector?>) -> Bool { false }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let shown = BookmarksMenu.shownInFolder
        for folder in BookmarksMenu.folders(in: path, among: HistoryStore.shared.bookmarkFolders()) {
            menu.addItem(BookmarksMenu.shared.folderItem(folder))
        }
        let kept = HistoryStore.shared.bookmarks(directlyIn: path, limit: shown + 1)
        kept.prefix(shown).forEach { menu.addItem(BookmarksMenu.row($0)) }
        if kept.count > shown {
            let more = NSMenuItem(title: "More in the Bookmarks View…", action: #selector(showAll(_:)), keyEquivalent: "")
            more.target = self
            menu.addItem(more)
        }
        menu.addItem(.separator())
        let open = NSMenuItem(title: "Open in New Tabs", action: #selector(openAll(_:)), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
    }

    @objc func showAll(_ sender: NSMenuItem) {
        guard let app = AppDelegate.shared else { return }
        (app.activeWindow ?? app.makeWindow(isPrivate: false)).bookmarks.show()
    }

    @objc func openAll(_ sender: NSMenuItem) {
        guard let app = AppDelegate.shared else { return }
        (app.activeWindow ?? app.makeWindow(isPrivate: false))
            .openFolderInTabs(HistoryStore.shared.bookmarks(inFolder: path), showFirst: true)
    }
}

extension NSTextView {
    /// Edit › Paste and Match Style in Wink's own text fields (the address bar, find, settings): the menu
    /// sends Chrome's action, which a page answers, and AppKit's text views know it as "paste as plain text".
    @objc func pasteAndMatchStyle(_ sender: Any?) { pasteAsPlainText(sender) }
}
