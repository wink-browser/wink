import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// What a window's tab list and address bar take besides its own tabs: a link
/// or an address (dragged from a page or another app), words (taken as if
/// typed in the address bar), and files from the Mac. Dropped on a tab, one of
/// them goes there, in that tab; on the address bar, in the tab in front;
/// anywhere else on the list, they open in new tabs at the end.
///
/// Only what leads to a web page, or to a file of the Mac's dropped as a file,
/// is taken. A link to `data:`, `javascript:`, `file:` or one of Chromium's own
/// pages is refused: the drop is the user's doing, but the link was a page's,
/// and Chromium doesn't let a page go to those by itself either. A drag a page
/// started is read for links and words only, never files: Chromium gives a
/// page's link to a file that exists the file's kind too.
enum LinkDrop {
    /// The kinds the list takes, besides Wink's tabs (files first: a file's
    /// address is a link too).
    static let kinds: [UTType] = [.fileURL, .url, .plainText]

    /// At most this many tabs open from one drop (a folder's worth of files is many).
    static let most = 20

    /// Chromium's mark on a drag that a page started (its link, picture or words,
    /// in Wink or in another Chromium browser; declared in Info.plist). SwiftUI
    /// hands a drop only the kinds asked for, so it is looked for on the drag.
    static let pageMark = UTType(importedAs: "org.chromium.chromium-renderer-initiated-drag")

    /// One thing dropped, as it opens.
    struct Item: Equatable {
        let address: String
        /// Its "https" is Wink's, for a bare name typed or dropped (URLInput.Resolved).
        var schemeAssumed = false
    }

    /// Whether a drag carries something the list takes, and isn't one of Wink's tabs.
    static func carries(_ info: DropInfo) -> Bool {
        !info.hasItemsConforming(to: [.winkTab]) && info.hasItemsConforming(to: kinds)
    }

    /// What a drag's items come to, in their order: those the list takes.
    @MainActor
    static func items(of info: DropInfo, then done: @escaping @MainActor ([Item]) -> Void) {
        let providers = Array(info.itemProviders(for: kinds).prefix(most))
        let fromPage = info.hasItemsConforming(to: [pageMark])
        let found = Found(count: providers.count)
        let group = DispatchGroup()
        for (index, provider) in providers.enumerated() {
            group.enter()
            read(provider, filesToo: !fromPage) { raw in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { found.raws[index] = raw }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            MainActor.assumeIsolated { done(found.raws.compactMap { $0.flatMap(item) }) }
        }
    }

    // MARK: From AppKit (the address bar)

    /// The pasteboard kinds the address bar signs up for.
    static let pasteboardKinds: [NSPasteboard.PasteboardType] = [.fileURL, .URL, .string]

    /// Whether a drag's pasteboard carries something the bar takes, and isn't one of Wink's tabs.
    static func carries(_ board: NSPasteboard) -> Bool {
        let types = board.types ?? []
        return !types.contains(NSPasteboard.PasteboardType(UTType.winkTab.identifier)) && types.contains(where: pasteboardKinds.contains)
    }

    /// What a drag's pasteboard comes to, read at once, in its order: those the bar takes.
    @MainActor
    static func items(from board: NSPasteboard) -> [Item] {
        let fromPage = board.types?.contains(NSPasteboard.PasteboardType(pageMark.identifier)) == true
        let raws: [Raw] = (board.pasteboardItems ?? []).prefix(most).compactMap { entry in
            if !fromPage, let data = entry.data(forType: .fileURL), let url = URL(dataRepresentation: data, relativeTo: nil) {
                return .file(url)
            }
            if let data = entry.data(forType: .URL), let url = URL(dataRepresentation: data, relativeTo: nil) { return .link(url) }
            return entry.string(forType: .string).map(Raw.words)
        }
        return raws.compactMap(item)
    }

    /// What one item of a drag says, as read.
    private enum Raw {
        case file(URL), link(URL), words(String)
    }

    @MainActor
    private final class Found {
        var raws: [Raw?]
        init(count: Int) { raws = Array(repeating: nil, count: count) }
    }

    /// Reads one item of a drag: a file of the Mac's (unless a page started the
    /// drag), else a link, else words.
    private static func read(_ provider: NSItemProvider, filesToo: Bool, then done: @escaping (Raw?) -> Void) {
        let types = provider.registeredTypeIdentifiers
        func first(_ kind: UTType) -> String? { types.first { UTType($0)?.conforms(to: kind) == true } }
        if filesToo, let type = first(.fileURL) {
            _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                done(data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }.map(Raw.file))
            }
        } else if let type = first(.url) {
            _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                done(data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }.map(Raw.link))
            }
        } else if let type = types.first(where: { $0 == UTType.utf8PlainText.identifier }) ?? first(.plainText) {
            _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                done(data.flatMap { String(data: $0, encoding: .utf8) ?? String(data: $0, encoding: .utf16) }.map(Raw.words))
            }
        } else {
            done(nil)
        }
    }

    /// What an item opens, if it opens anything: a file as itself; a link only
    /// to a web page; words as the address bar takes them (an address, or a
    /// search), when that is a web page.
    @MainActor
    private static func item(_ raw: Raw) -> Item? {
        switch raw {
        case .file(let url):
            return url.isFileURL ? Item(address: url.absoluteString) : nil
        case .link(let url):
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else { return nil }
            return Item(address: url.absoluteString)
        case .words(let text):
            let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !words.isEmpty, words.count <= 2000 else { return nil }
            let resolved = URLInput.resolution(words, searchEngine: WinkSettings.shared.searchEngine)
            guard let scheme = URL(string: resolved.url)?.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                return nil
            }
            return Item(address: resolved.url, schemeAssumed: resolved.schemeAssumed)
        }
    }
}

/// The rest of a window's tab list (between and after its tabs, the New Tab
/// row or button): links, words and files dropped there open in new tabs at
/// the end.
struct NewTabDropDelegate: DropDelegate {
    let controller: BrowserWindowController
    @Binding var linkOver: Bool

    func validateDrop(info: DropInfo) -> Bool { LinkDrop.carries(info) && controller.canTakeDrops }
    func dropEntered(info: DropInfo) { linkOver = true }
    func dropExited(info: DropInfo) { linkOver = false }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }

    func performDrop(info: DropInfo) -> Bool {
        linkOver = false
        let controller = controller
        LinkDrop.items(of: info) { items in controller.openDropped(items, on: nil) }
        return true
    }
}

/// A thin ring around a tab's row, or the New Tab row, while what is over it
/// would go there if let go of.
struct DropRing: ViewModifier {
    let shown: Bool

    func body(content: Content) -> some View {
        content.overlay {
            if shown {
                RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous)
                    .strokeBorder(Theme.accent.opacity(0.75), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
    }
}
