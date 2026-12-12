import AppKit
import Compression
import Foundation
import UniformTypeIdentifiers

/// Bookmarks to and from a file (File › Import Bookmarks from File…, File › Export Bookmarks…), in the bookmark file
/// every browser writes and reads: Netscape's, an HTML page of links in nested lists. Firefox, Chrome and Edge export
/// one, and Safari too, alone or inside the .zip its File › Export Browsing Data to File… makes, so bookmarks come over
/// from a browser Wink can't read on this Mac.
///
/// A file's bookmarks keep the folders they had in it ("Bookmarks bar › Work"), as an import from another browser's
/// do; those in none of its folders are Wink's own, so a file Wink wrote comes back as it was. Safari's Reading List,
/// a folder of its file, goes to Wink's Reading List. Only web addresses are kept: a bookmarklet (`javascript:`), a
/// Firefox query (`place:`) or a file's address is left out, and counted. Nothing is fetched, and nothing leaves the Mac.
enum BookmarksFile {
    /// What a bookmark file holds.
    struct Contents: Sendable {
        var bookmarks: [BookmarkEntry] = []
        var readingList: [BookmarkEntry] = []
        /// Its links Wink doesn't keep, not being web addresses.
        var skipped = 0
    }

    enum Failure: Error, Equatable, Sendable {
        /// Not there, or not readable.
        case unreadable
        /// Read, but no bookmark file: another page, or a .zip with no Bookmarks.html.
        case notBookmarks
        case tooLarge
    }

    /// What an import brought in: bookmarks (distinct addresses), pages for the Reading List, links left out.
    struct Report: Sendable, Equatable {
        var bookmarks = 0
        var readingList = 0
        var skipped = 0
    }

    /// No bookmark file is this big (thousands of bookmarks, with Firefox's icons, are a few megabytes).
    static let largest = 64 << 20

    // MARK: - Reading

    /// The bookmarks of a bookmark file, or of the Bookmarks.html in a .zip (Safari's export).
    static func read(_ file: URL) throws -> Contents {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= largest else { throw Failure.tooLarge }
        guard let data = try? Data(contentsOf: file) else { throw Failure.unreadable }
        var page = data
        if data.starts(with: [0x50, 0x4B, 0x03, 0x04]) {  // ("PK": a .zip)
            guard let found = try bookmarksPage(inZip: data) else { throw Failure.notBookmarks }
            page = found
        }
        let text = decode(page)
        guard isBookmarkFile(text) else { throw Failure.notBookmarks }
        return parse(text)
    }

    /// The file's text: UTF-8 as browsers write it (a UTF-16 one has its byte-order mark), else Windows' Latin
    /// (an old Internet Explorer's, say).
    static func decode(_ data: Data) -> String {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let text = String(data: data, encoding: .utf16) {
            return text
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252)
            ?? String(decoding: data, as: UTF8.self)
    }

    /// Netscape's bookmark file says so at its top; one without it is still one if its links are in its lists.
    static func isBookmarkFile(_ text: String) -> Bool {
        let head = text.prefix(4096).lowercased()
        if head.contains("netscape-bookmark-file") { return true }
        let lowered = text.lowercased()
        return lowered.contains("<dl") && lowered.contains("<dt><a ")
    }

    /// A bookmark file's bookmarks, in its order. A link counts when it is an item of one of its lists
    /// (`<DT><A HREF=…>`), so that a page's other links never do.
    static func parse(_ text: String) -> Contents {
        enum Level { case unnamed, folder(String), readingList }
        var contents = Contents()
        var levels: [Level] = []
        var pending: Level?  // (a folder's name, before its list)
        var lastTag = ""
        let bytes = Array(text.utf8)
        let now = Date()
        var order = 0
        var at = 0
        while at < bytes.count {
            guard bytes[at] == UInt8(ascii: "<") else { at += 1; continue }
            if matches(bytes, at, "<!--") {
                at = find(bytes, "-->", from: at + 4).map { $0 + 3 } ?? bytes.count
                continue
            }
            guard let tag = readTag(bytes, at) else { at += 1; continue }
            at = tag.end
            switch (tag.name, tag.closing) {
            case ("h3", false):
                let (words, after) = content(bytes, from: at, until: "h3")
                at = after
                let isReadingList = words == "com.apple.ReadingList"
                    || tag.attributes.values.contains { $0.caseInsensitiveCompare("com.apple.ReadingList") == .orderedSame }
                pending = isReadingList ? .readingList : .folder(words)
            case ("dl", false):
                levels.append(pending ?? .unnamed)
                pending = nil
            case ("dl", true):
                if !levels.isEmpty { levels.removeLast() }
                pending = nil
            case ("a", false):
                let (words, after) = content(bytes, from: at, until: "a")
                at = after
                guard lastTag == "dt" else { break }
                pending = nil
                let url = decodeEntities(tag.attributes["href"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard HistoryStore.isRecordable(url) else {
                    contents.skipped += 1
                    break
                }
                let fallback = now.addingTimeInterval(-Double(order) / 1000)  // (undated: the file's order, its first first)
                order += 1
                let title = String(words.prefix(500))
                if levels.contains(where: { if case .readingList = $0 { return true } else { return false } }) {
                    contents.readingList.append(BookmarkEntry(url: url, title: title, folder: "", added: fallback))
                } else {
                    let folder = levels.compactMap { level -> String? in
                        if case .folder(let name) = level, !name.isEmpty { return name } else { return nil }
                    }.joined(separator: " › ")
                    contents.bookmarks.append(BookmarkEntry(url: url, title: title, folder: folder,
                                                            added: date(tag.attributes["add_date"], before: fallback)))
                }
            default:
                break
            }
            lastTag = tag.name
        }
        return contents
    }

    /// When a bookmark was added, from its ADD_DATE (seconds since 1970, as browsers write it; some write
    /// milliseconds or microseconds); never later than `latest`, which also stands for no date.
    static func date(_ value: String?, before latest: Date) -> Date {
        guard let value, var seconds = Double(value.trimmingCharacters(in: .whitespaces)), seconds.isFinite, seconds > 0 else {
            return latest
        }
        if seconds > 1e14 { seconds /= 1_000_000 } else if seconds > 1e11 { seconds /= 1000 }
        return min(Date(timeIntervalSince1970: seconds), latest)
    }

    private struct Tag {
        let name: String
        let closing: Bool
        let attributes: [String: String]
        let end: Int
    }

    /// The tag starting at `start` ("<…>", quotes kept together), its name and attributes in lowercase names.
    private static func readTag(_ bytes: [UInt8], _ start: Int) -> Tag? {
        var at = start + 1
        let closing = at < bytes.count && bytes[at] == UInt8(ascii: "/")
        if closing { at += 1 }
        let nameStart = at
        while at < bytes.count, isNameByte(bytes[at]) { at += 1 }
        guard at > nameStart else { return nil }
        let name = String(decoding: bytes[nameStart..<at], as: UTF8.self).lowercased()
        var attributes: [String: String] = [:]
        while at < bytes.count {
            while at < bytes.count, isSpace(bytes[at]) || bytes[at] == UInt8(ascii: "/") { at += 1 }
            guard at < bytes.count else { return nil }
            if bytes[at] == UInt8(ascii: ">") { return Tag(name: name, closing: closing, attributes: attributes, end: at + 1) }
            let keyStart = at
            while at < bytes.count, !isSpace(bytes[at]), bytes[at] != UInt8(ascii: "="), bytes[at] != UInt8(ascii: ">") { at += 1 }
            let key = String(decoding: bytes[keyStart..<at], as: UTF8.self).lowercased()
            while at < bytes.count, isSpace(bytes[at]) { at += 1 }
            guard at < bytes.count, bytes[at] == UInt8(ascii: "=") else {
                if !key.isEmpty { attributes[key] = "" }
                if at == keyStart { at += 1 }  // (a stray byte)
                continue
            }
            at += 1
            while at < bytes.count, isSpace(bytes[at]) { at += 1 }
            guard at < bytes.count else { return nil }
            let value: String
            if bytes[at] == UInt8(ascii: "\"") || bytes[at] == UInt8(ascii: "'") {
                let quote = bytes[at]
                guard let close = bytes[(at + 1)...].firstIndex(of: quote) else { return nil }
                value = String(decoding: bytes[(at + 1)..<close], as: UTF8.self)
                at = close + 1
            } else {
                let valueStart = at
                while at < bytes.count, !isSpace(bytes[at]), bytes[at] != UInt8(ascii: ">") { at += 1 }
                value = String(decoding: bytes[valueStart..<at], as: UTF8.self)
            }
            if !key.isEmpty, attributes[key] == nil { attributes[key] = value }
        }
        return nil
    }

    /// An element's words up to its end tag (`</name>`, within 64 KB), tags inside left out, entities read, spaces
    /// made one; and where reading goes on. With no end tag, up to the next tag.
    private static func content(_ bytes: [UInt8], from start: Int, until name: String) -> (String, Int) {
        var end = bytes.count
        var after = bytes.count
        var at = start
        let limit = min(bytes.count, start + 65_536)
        while let open = find(bytes, "</", from: at, before: limit) {
            let nameStart = open + 2
            var nameEnd = nameStart
            while nameEnd < bytes.count, isNameByte(bytes[nameEnd]) { nameEnd += 1 }
            if String(decoding: bytes[nameStart..<nameEnd], as: UTF8.self).lowercased() == name {
                end = open
                after = (bytes[nameEnd...].firstIndex(of: UInt8(ascii: ">")) ?? bytes.count - 1) + 1
                break
            }
            at = nameStart
        }
        if end == bytes.count, let next = bytes[start...].firstIndex(of: UInt8(ascii: "<")) {
            end = next
            after = next
        }
        var words = String(decoding: bytes[start..<end], as: UTF8.self)
        if words.contains("<") { words = words.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression) }
        let decoded = decodeEntities(words).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (decoded, after)
    }

    /// HTML's character references: the named ones bookmark files use, and numbered ones.
    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = ""
        var at = text.startIndex
        while at < text.endIndex {
            if text[at] == "&", let semicolon = text[at...].prefix(12).firstIndex(of: ";"),
               let character = entity(String(text[text.index(after: at)..<semicolon])) {
                out.append(character)
                at = text.index(after: semicolon)
            } else {
                out.append(text[at])
                at = text.index(after: at)
            }
        }
        return out
    }

    private static func entity(_ name: String) -> Character? {
        switch name.lowercased() {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return " "
        default: break
        }
        guard name.hasPrefix("#") else { return nil }
        let digits = name.dropFirst()
        let value = digits.first == "x" || digits.first == "X" ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
        guard let value, value > 0, let scalar = Unicode.Scalar(value) else { return nil }
        return Character(scalar)
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || byte == 0x21
    }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0C }

    private static func matches(_ bytes: [UInt8], _ at: Int, _ text: String) -> Bool {
        let wanted = Array(text.utf8)
        return at + wanted.count <= bytes.count && Array(bytes[at..<(at + wanted.count)]) == wanted
    }

    private static func find(_ bytes: [UInt8], _ text: String, from start: Int, before limit: Int? = nil) -> Int? {
        let wanted = Array(text.utf8)
        let limit = min(limit ?? bytes.count, bytes.count)
        guard !wanted.isEmpty, start >= 0 else { return nil }
        var at = start
        while at + wanted.count <= limit {
            if bytes[at] == wanted[0], Array(bytes[at..<(at + wanted.count)]) == wanted { return at }
            at += 1
        }
        return nil
    }

    // MARK: - Safari's .zip

    /// The Bookmarks.html of a .zip, as Safari's Export Browsing Data to File… writes it (at its top or in a folder
    /// of it); nil if it has none. Only what a .zip of that size can be is read: stored or deflated, not split,
    /// not locked, and no bigger than `largest`.
    static func bookmarksPage(inZip data: Data) throws -> Data? {
        let bytes = [UInt8](data)
        func u16(_ at: Int) -> Int? { at >= 0 && at + 2 <= bytes.count ? Int(bytes[at]) | Int(bytes[at + 1]) << 8 : nil }
        func u32(_ at: Int) -> Int? {
            guard at >= 0, at + 4 <= bytes.count else { return nil }
            return Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24
        }
        // The end of its directory: the last record of all, a comment of up to 64 KB after it.
        var end: Int?
        var at = bytes.count - 22
        while at >= max(0, bytes.count - 22 - 65_535) {
            if u32(at) == 0x0605_4B50 { end = at; break }
            at -= 1
        }
        guard let end, let entries = u16(end + 10), var record = u32(end + 16) else { throw Failure.unreadable }
        for _ in 0..<entries {
            guard u32(record) == 0x0201_4B50, let flags = u16(record + 8), let method = u16(record + 10),
                  let packed = u32(record + 20), let size = u32(record + 24), let nameLength = u16(record + 28),
                  let extraLength = u16(record + 30), let commentLength = u16(record + 32), let local = u32(record + 42),
                  record + 46 + nameLength <= bytes.count else { throw Failure.unreadable }
            let name = String(decoding: bytes[(record + 46)..<(record + 46 + nameLength)], as: UTF8.self)
            record += 46 + nameLength + extraLength + commentLength
            let file = (name as NSString).lastPathComponent
            guard file.caseInsensitiveCompare("Bookmarks.html") == .orderedSame, !name.hasPrefix("__MACOSX/") else { continue }
            guard flags & 1 == 0, size <= largest, packed != 0xFFFF_FFFF,
                  u32(local) == 0x0403_4B50, let localName = u16(local + 26), let localExtra = u16(local + 28) else {
                throw Failure.unreadable
            }
            let start = local + 30 + localName + localExtra
            guard start + packed <= bytes.count else { throw Failure.unreadable }
            switch method {
            case 0:
                return Data(bytes[start..<(start + packed)])
            case 8:
                guard size > 0 else { return Data() }
                var page = [UInt8](repeating: 0, count: size)
                let written = bytes.withUnsafeBufferPointer { source in
                    page.withUnsafeMutableBufferPointer { target in
                        compression_decode_buffer(target.baseAddress!, size, source.baseAddress! + start, packed, nil, COMPRESSION_ZLIB)
                    }
                }
                guard written > 0 else { throw Failure.unreadable }
                return Data(page[0..<written])
            default:
                throw Failure.unreadable
            }
        }
        return nil
    }

    // MARK: - Importing

    /// Brings a file's bookmarks in (Safari's Reading List to Wink's), then says how it went.
    @MainActor
    static func importFile(_ file: URL, completion: @escaping @MainActor (Result<Report, Failure>) -> Void) {
        Task { @MainActor in
            let outcome = await Task.detached { () -> Result<Contents, Failure> in
                do { return .success(try Self.read(file)) } catch { return .failure(error as? Failure ?? .unreadable) }
            }.value
            switch outcome {
            case .failure(let failure):
                completion(.failure(failure))
            case .success(let contents):
                let bookmarks = contents.bookmarks
                _ = await Task.detached { HistoryStore.shared.importBookmarks(bookmarks) }.value
                for entry in contents.readingList { ReadingList.shared.add(link: entry.url, title: entry.title) }
                completion(.success(Report(bookmarks: Set(bookmarks.map(\.url)).count,
                                           readingList: Set(contents.readingList.map(\.url)).count,
                                           skipped: contents.skipped)))
            }
        }
    }

    /// File › Import Bookmarks from File…: asks for the file, then brings it in.
    @MainActor
    static func chooseAndImport() {
        guard !DebugDriver.isHeadless else { return }  // (a hidden test copy shows no panel: the driver stands in)
        let window = AppDelegate.shared?.activeWindow
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.html, .zip]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Import"
        panel.message = "Choose a bookmarks file: Safari's export (.zip), or one from Firefox, Chrome or another browser (.html)."
        let chosen: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let file = panel.url else { return }
            importFile(file) { finish($0, in: window) }
        }
        if let sheet = window?.window { panel.beginSheetModal(for: sheet, completionHandler: chosen) } else { panel.begin(completionHandler: chosen) }
    }

    /// After an import: the bookmarks shown, and a word of how many came; or why none did.
    @MainActor
    static func finish(_ result: Result<Report, Failure>, in window: BrowserWindowController?) {
        let app = AppDelegate.shared
        let target = window.flatMap { app?.windows.contains($0) == true ? $0 : nil } ?? app?.activeWindow
        switch result {
        case .success(let report) where report.bookmarks + report.readingList > 0:
            let shown = target ?? app?.makeWindow(isPrivate: false)
            if report.bookmarks > 0, shown?.state.bookmarksShown == false { shown?.bookmarks.show() }
            shown?.flash(summary(report))
        case .success(let report):
            explain("That file has no bookmarks to import",
                    report.skipped == 0 ? "It has no links." : "Wink keeps only web addresses, and "
                        + (report.skipped == 1 ? "its one link isn't one." : "none of its \(report.skipped.formatted()) links is one."),
                    in: target)
        case .failure(.notBookmarks):
            explain("That isn't a bookmarks file",
                    "Export bookmarks to a file in the other browser, then choose that file: in Safari, File › Export Browsing Data to "
                        + "File…; in Firefox, Bookmarks › Manage Bookmarks › Import and Backup › Export Bookmarks to HTML….", in: target)
        case .failure(.tooLarge):
            explain("That file is too large to be a bookmarks file", nil, in: target)
        case .failure(.unreadable):
            explain("That file couldn't be read", nil, in: target)
        }
    }

    /// The word after an import: "42 bookmarks imported", "and 3 to Reading List".
    static func summary(_ report: Report) -> String {
        var words: [String] = []
        if report.bookmarks > 0 { words.append("\(counted(report.bookmarks, "bookmark", "bookmarks")) imported") }
        if report.readingList > 0 { words.append("\(report.readingList.formatted()) to Reading List") }
        return words.joined(separator: ", ")
    }

    /// Development (DebugDriver): how an import went.
    static func describe(_ result: Result<Report, Failure>) -> String {
        switch result {
        case .success(let report): return "imported=\(report.bookmarks) reading-list=\(report.readingList) skipped=\(report.skipped)"
        case .failure(let failure):
            return "failed=" + (failure == .notBookmarks ? "not-bookmarks" : failure == .tooLarge ? "too-large" : "unreadable")
        }
    }

    // MARK: - Exporting

    /// Every bookmark as a bookmark file: Wink's own at its top, each other folder as it was ("A › B" is B in A).
    static func page(for entries: [BookmarkEntry]) -> String {
        final class Folder {
            let name: String
            var entries: [BookmarkEntry] = []
            var folders: [Folder] = []
            init(_ name: String) { self.name = name }
            func folder(_ name: String) -> Folder {
                if let found = folders.first(where: { $0.name == name }) { return found }
                let made = Folder(name)
                folders.append(made)
                return made
            }
        }
        let top = Folder("")
        for entry in entries {
            var folder = top
            for name in entry.folder.components(separatedBy: " › ") where !name.isEmpty { folder = folder.folder(name) }
            folder.entries.append(entry)
        }
        // (A browser's import puts its bar's folder in its bar: the first one named as browsers name theirs.)
        let barNames: Set<String> = ["bookmarks bar", "bookmarks toolbar", "favorites", "favourites", "favorites bar"]
        let bar = top.folders.first { barNames.contains($0.name.lowercased()) }
        var lines = [
            "<!DOCTYPE NETSCAPE-Bookmark-file-1>",
            "<!-- This is an automatically generated file.",
            "     It will be read and overwritten.",
            "     DO NOT EDIT! -->",
            "<META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; charset=UTF-8\">",
            "<TITLE>Bookmarks</TITLE>",
            "<H1>Bookmarks</H1>",
        ]
        func write(_ folder: Folder, depth: Int) {
            let indent = String(repeating: "    ", count: depth)
            lines.append(indent + "<DL><p>")
            for entry in folder.entries {
                let added = Int(max(0, entry.added.timeIntervalSince1970))
                lines.append(indent + "    <DT><A HREF=\"\(escape(entry.url))\" ADD_DATE=\"\(added)\">\(escape(entry.title))</A>")
            }
            for child in folder.folders {
                let toolbar = child === bar ? " PERSONAL_TOOLBAR_FOLDER=\"true\"" : ""
                lines.append(indent + "    <DT><H3\(toolbar)>\(escape(child.name))</H3>")
                write(child, depth: depth + 1)
            }
            lines.append(indent + "</DL><p>")
        }
        write(top, depth: 0)
        return lines.joined(separator: "\n") + "\n"
    }

    /// Text as HTML shows it, and an attribute's value as it reads it.
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Writes every bookmark to `file` (Wink's order: its own, then each folder, the latest added first); how many,
    /// or nil if it couldn't be written.
    static func export(to file: URL) -> Int? {
        let entries = HistoryStore.shared.allBookmarks(matching: "")
        guard (try? Data(page(for: entries).utf8).write(to: file, options: .atomic)) != nil else { return nil }
        return entries.count
    }

    /// File › Export Bookmarks…: asks where, then writes them all there.
    @MainActor
    static func chooseAndExport() {
        guard !DebugDriver.isHeadless else { return }
        let window = AppDelegate.shared?.activeWindow
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.html]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "Wink Bookmarks.html"
        panel.directoryURL = DownloadManager.folder
        let chosen: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let file = panel.url else { return }
            if let count = export(to: file) {
                window?.flash("\(counted(count, "bookmark", "bookmarks")) exported")
            } else {
                explain("The bookmarks couldn't be saved", "Nothing was written to “\(file.lastPathComponent)”.", in: window)
            }
        }
        if let sheet = window?.window { panel.beginSheetModal(for: sheet, completionHandler: chosen) } else { panel.begin(completionHandler: chosen) }
    }

    // MARK: -

    @MainActor
    private static func explain(_ message: String, _ detail: String?, in window: BrowserWindowController?) {
        guard !DebugDriver.isHeadless else { return }  // (a hidden test copy shows no alert: the driver says how it went)
        let alert = NSAlert()
        alert.messageText = message
        if let detail { alert.informativeText = detail }
        if let sheet = window?.window { alert.beginSheetModal(for: sheet) } else { alert.runModal() }
    }

    private static func counted(_ count: Int, _ one: String, _ many: String) -> String {
        "\(count.formatted()) \(count == 1 ? one : many)"
    }
}
