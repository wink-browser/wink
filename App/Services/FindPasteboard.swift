import AppKit
import WinkEngine

/// The Mac's shared "what Find is looking for": ⌘E in one app, ⌘G in another.
/// Wink reads it when Find opens and writes it when you search, so the word
/// follows you between apps. A test's headless Wink keeps to a board of its own.
@MainActor
enum FindPasteboard {
    private static let board: NSPasteboard = DebugDriver.isHeadless
        ? NSPasteboard(name: NSPasteboard.Name("app.wink.browser.test.find-\(getpid())"))
        : NSPasteboard(name: .find)
    /// The board's change count when Wink last read or wrote it.
    private static var seen = -1

    /// What is on the board now.
    static var text: String { board.string(forType: .string) ?? "" }

    static func write(_ text: String) {
        guard !text.isEmpty, self.text != text else { return }
        board.clearContents()
        board.setString(text, forType: .string)
        seen = board.changeCount
    }

    /// What was put there since Wink last looked (by another app, as a rule):
    /// one line of reasonable length, or nil when there is nothing new.
    static func newText() -> String? {
        guard board.changeCount != seen else { return nil }
        seen = board.changeCount
        let found = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return found.isEmpty || found.count > 2000 || found.contains("\n") ? nil : found
    }
}

extension NSPasteboard {
    /// Where Wink's own Copy commands put an address (Copy Page Address, Copy
    /// Link, the downloads list): the Mac's clipboard, as the page menus'
    /// copies go there. A test's headless Wink keeps to a board of its own, the
    /// one the page menus write to there (DebugDriver), so a test never
    /// touches what the person at the Mac copied.
    @MainActor static var copies: NSPasteboard {
        WinkWebView.copyPasteboardName.map { NSPasteboard(name: NSPasteboard.Name($0)) } ?? .general
    }

    /// Puts `text` alone on the board.
    @MainActor static func copy(_ text: String) {
        let board = copies
        board.clearContents()
        board.setString(text, forType: .string)
    }
}
