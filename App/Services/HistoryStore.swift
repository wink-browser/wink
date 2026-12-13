import Foundation
import SQLite3

struct HistoryEntry: Hashable {
    let url: String
    let title: String
    let visitCount: Int
    let lastVisit: Date
}

/// A bookmark: one of Wink's own (⌘D, with no folder), or one brought in from
/// another browser (in its folder there). Wink has no bookmarks bar: the
/// Bookmarks menu lists the latest, and the command bar (⌘T) finds them all.
struct BookmarkEntry: Hashable {
    let url: String
    let title: String
    let folder: String
    let added: Date
}

/// A page kept to read later (Bookmarks › Add to Reading List, or a link's menu): when it was added, when it
/// was read (opened from the Reading List), and the file name of the copy kept of it to read without the
/// network ("" while there is none; ReadingList keeps the files).
struct ReadingListEntry: Hashable {
    let url: String
    let title: String
    let added: Date
    let read: Date?
    let saved: String
}

/// Local-only browsing history (SQLite). Private windows never write here;
/// entries older than the retention window are pruned at launch. The same
/// database keeps imported bookmarks, which pruning and clearing history
/// leave alone. What is deleted is gone from the files too: overwritten where
/// it was (secure_delete), and out of the write-ahead log, which would
/// otherwise keep the pages as they were before.
final class HistoryStore: @unchecked Sendable {
    static let shared = HistoryStore()

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "app.wink.history", qos: .utility)
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    func open(at url: URL) {
        queue.sync {
            guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
                db = nil
                return
            }
            exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA secure_delete=ON;")
            exec("""
                CREATE TABLE IF NOT EXISTS visits(
                  url TEXT PRIMARY KEY, title TEXT NOT NULL DEFAULT '', host TEXT NOT NULL DEFAULT '',
                  visit_count INTEGER NOT NULL DEFAULT 0, last_visit REAL NOT NULL DEFAULT 0);
                CREATE INDEX IF NOT EXISTS visits_host ON visits(host);
                CREATE INDEX IF NOT EXISTS visits_last ON visits(last_visit);
                CREATE TABLE IF NOT EXISTS bookmarks(
                  url TEXT PRIMARY KEY, title TEXT NOT NULL DEFAULT '', host TEXT NOT NULL DEFAULT '',
                  folder TEXT NOT NULL DEFAULT '', added REAL NOT NULL DEFAULT 0);
                CREATE INDEX IF NOT EXISTS bookmarks_host ON bookmarks(host);
                CREATE TABLE IF NOT EXISTS reading_list(
                  url TEXT PRIMARY KEY, title TEXT NOT NULL DEFAULT '', host TEXT NOT NULL DEFAULT '',
                  added REAL NOT NULL DEFAULT 0, read REAL, saved TEXT NOT NULL DEFAULT '');
                """)
            // Once: free pages that deletions left as they were, before deleted
            // entries were overwritten, are taken out of the file.
            if scalar("PRAGMA user_version") < 1 {
                exec("VACUUM; PRAGMA user_version=1;")
                emptyLog()
            }
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func isRecordable(_ url: String) -> Bool {
        (url.hasPrefix("https://") || url.hasPrefix("http://")) && url.count < 2048
    }

    /// Posted on the main thread once the history has changed (a visit, a title, pages deleted): a shown History
    /// view loads its pages again.
    static let didChange = Notification.Name("app.wink.historyChanged")

    /// (Call on `queue`, once the change is in.)
    private func changed() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }

    func recordVisit(url: String, title: String) {
        guard Self.isRecordable(url) else { return }
        let host = Site.host(of: url)
        queue.async { [self] in
            run("""
                INSERT INTO visits(url, title, host, visit_count, last_visit) VALUES(?1, ?2, ?3, 1, ?4)
                ON CONFLICT(url) DO UPDATE SET visit_count = visit_count + 1, last_visit = ?4,
                  title = CASE WHEN ?2 = '' THEN title ELSE ?2 END
                """, [url, title, host, Date().timeIntervalSince1970])
            changed()
        }
    }

    func updateTitle(_ title: String, for url: String) {
        guard Self.isRecordable(url), !title.isEmpty else { return }
        queue.async { [self] in
            run("UPDATE visits SET title = ?1 WHERE url = ?2", [title, url])
            changed()
        }
    }

    func search(_ text: String, limit: Int = 8) -> [HistoryEntry] {
        let needle = text.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "%", with: "").replacingOccurrences(of: "_", with: "")
        guard !needle.isEmpty else { return [] }
        return queue.sync {
            query("""
                SELECT url, title, visit_count, last_visit FROM visits
                WHERE host LIKE ?1 || '%' OR host LIKE 'www.' || ?1 || '%'
                   OR url LIKE '%' || ?1 || '%' OR title LIKE '%' || ?1 || '%'
                ORDER BY (host LIKE ?1 || '%' OR host LIKE 'www.' || ?1 || '%') DESC,
                         visit_count / (1.0 + (?3 - last_visit) / 86400.0) DESC
                LIMIT ?2
                """, [needle, limit, Date().timeIntervalSince1970])
        }
    }

    /// The sites visited most, one page each, for the new tab bar (⌘T) and the address bar before anything is
    /// typed, as Safari's Frequently Visited and Chrome's shortcuts offer them. A page's visits weigh less the
    /// longer ago the last one was (as `search` ranks them), a site weighs what its pages do, and it counts once
    /// it has been visited twice; it's offered by its page visited most. Never a page starting with one of
    /// `prefixes` (a search engine's results: they'd say what was searched), nor a site in `hosts` (open in a tab).
    func frequentSites(limit: Int, excludingHosts hosts: Set<String>, excludingPrefixes prefixes: [String]) -> [HistoryEntry] {
        guard limit > 0 else { return [] }
        let skipped = prefixes.indices.map { "url LIKE ?\($0 + 3) || '%'" }.joined(separator: " OR ")
        let rows: [HistoryEntry] = queue.sync {
            query("""
                SELECT url, title, visit_count, last_visit FROM (
                  SELECT url, title, visit_count, last_visit, host,
                         ROW_NUMBER() OVER (PARTITION BY host
                           ORDER BY visit_count / (1.0 + (?2 - last_visit) / 86400.0) DESC, url) AS place,
                         SUM(visit_count / (1.0 + (?2 - last_visit) / 86400.0)) OVER (PARTITION BY host) AS weight,
                         SUM(visit_count) OVER (PARTITION BY host) AS visits
                  FROM visits WHERE host != ''\(skipped.isEmpty ? "" : " AND NOT (\(skipped))")
                ) WHERE place = 1 AND visits >= 2 ORDER BY weight DESC, host LIMIT ?1
                """, [limit + hosts.count, Date().timeIntervalSince1970] + prefixes)
        }
        return Array(rows.filter { !hosts.contains(Site.host(of: $0.url)) }.prefix(limit))
    }

    /// Visits brought in from another browser. A page Wink already knows
    /// keeps the higher count and the later visit. Returns how many were stored.
    func importVisits(_ entries: [HistoryEntry]) -> Int {
        let rows: [[Any]] = entries.filter { Self.isRecordable($0.url) }.map {
            [$0.url, $0.title, Site.host(of: $0.url), max(1, $0.visitCount), $0.lastVisit.timeIntervalSince1970]
        }
        return queue.sync {
            defer { changed() }
            return bulk("""
                INSERT INTO visits(url, title, host, visit_count, last_visit) VALUES(?1, ?2, ?3, ?4, ?5)
                ON CONFLICT(url) DO UPDATE SET visit_count = max(visit_count, ?4), last_visit = max(last_visit, ?5),
                  title = CASE WHEN title = '' THEN ?2 ELSE title END
                """, rows)
        }
    }

    /// Bookmarks brought in from another browser; importing again updates them.
    func importBookmarks(_ entries: [BookmarkEntry]) -> Int {
        let rows: [[Any]] = entries.filter { Self.isRecordable($0.url) }.map {
            [$0.url, $0.title, Site.host(of: $0.url), $0.folder, $0.added.timeIntervalSince1970]
        }
        return queue.sync {
            defer { bookmarksChanged() }
            return bulk("""
                INSERT INTO bookmarks(url, title, host, folder, added) VALUES(?1, ?2, ?3, ?4, ?5)
                ON CONFLICT(url) DO UPDATE SET title = ?2, folder = ?4
                """, rows)
        }
    }

    func searchBookmarks(_ text: String, limit: Int = 3) -> [BookmarkEntry] {
        let needle = text.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "%", with: "").replacingOccurrences(of: "_", with: "")
        guard !needle.isEmpty else { return [] }
        return queue.sync {
            guard let statement = prepare("""
                SELECT url, title, folder, added FROM bookmarks
                WHERE host LIKE ?1 || '%' OR host LIKE 'www.' || ?1 || '%'
                   OR url LIKE '%' || ?1 || '%' OR title LIKE '%' || ?1 || '%'
                ORDER BY (host LIKE ?1 || '%' OR host LIKE 'www.' || ?1 || '%') DESC,
                         (title LIKE ?1 || '%') DESC, added DESC
                LIMIT ?2
                """, [needle, limit]) else { return [] }
            defer { sqlite3_finalize(statement) }
            return bookmarks(from: statement)
        }
    }

    /// Posted on the main thread once the bookmarks have changed (one kept, renamed or deleted, some imported): a
    /// shown Bookmarks view loads them again.
    static let bookmarksDidChange = Notification.Name("app.wink.bookmarksChanged")

    /// (Call on `queue`, once the change is in.)
    private func bookmarksChanged() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.bookmarksDidChange, object: nil) }
    }

    /// Keeps a page as one of Wink's own bookmarks (⌘D), with no folder. A
    /// page kept already stays where it was, with the title it has now.
    func addBookmark(url: String, title: String) {
        guard Self.isRecordable(url) else { return }
        queue.sync {
            run("""
                INSERT INTO bookmarks(url, title, host, folder, added) VALUES(?1, ?2, ?3, '', ?4)
                ON CONFLICT(url) DO UPDATE SET title = ?2
                """, [url, title, Site.host(of: url), Date().timeIntervalSince1970])
            bookmarksChanged()
        }
    }

    /// Takes a bookmark away, out of the files too, as deleted history is.
    func removeBookmark(url: String) {
        queue.sync {
            run("DELETE FROM bookmarks WHERE url = ?1", [url])
            emptyLog()
            bookmarksChanged()
        }
    }

    // MARK: - The Bookmarks view (Bookmarks › Show All Bookmarks)

    /// Every bookmark, Wink's own (no folder) first, then each folder brought from another browser or a file by its
    /// name, the latest added first in each; with `text`, only those whose address or title has it (as typed).
    func allBookmarks(matching text: String) -> [BookmarkEntry] {
        let needle = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        return queue.sync {
            guard let statement = prepare("""
                SELECT url, title, folder, added FROM bookmarks
                WHERE ?1 = '' OR url LIKE '%' || ?1 || '%' ESCAPE '\\' OR title LIKE '%' || ?1 || '%' ESCAPE '\\'
                ORDER BY folder <> '', folder COLLATE NOCASE, added DESC, url
                """, [needle]) else { return [] }
            defer { sqlite3_finalize(statement) }
            return bookmarks(from: statement)
        }
    }

    /// A folder's bookmarks and its folders' ("A" holds "A › B"'s), whatever a search shows.
    func bookmarks(inFolder folder: String) -> [BookmarkEntry] {
        guard !folder.isEmpty else { return [] }
        return queue.sync {
            guard let statement = prepare("""
                SELECT url, title, folder, added FROM bookmarks
                WHERE folder = ?1 OR substr(folder, 1, length(?1) + 3) = ?1 || ' › '
                ORDER BY folder COLLATE NOCASE, added DESC, url
                """, [folder]) else { return [] }
            defer { sqlite3_finalize(statement) }
            return bookmarks(from: statement)
        }
    }

    func renameBookmark(url: String, title: String) {
        queue.sync {
            run("UPDATE bookmarks SET title = ?1 WHERE url = ?2", [title, url])
            bookmarksChanged()
        }
    }

    /// Takes bookmarks away, out of the files too. Returns them as they were (to put back with Undo).
    func deleteBookmarks(urls: [String]) -> [BookmarkEntry] {
        guard !urls.isEmpty else { return [] }
        return queue.sync {
            var gone: [BookmarkEntry] = []
            exec("BEGIN")
            for url in urls {
                if let statement = prepare("SELECT url, title, folder, added FROM bookmarks WHERE url = ?1", [url]) {
                    gone += bookmarks(from: statement)
                    sqlite3_finalize(statement)
                }
                run("DELETE FROM bookmarks WHERE url = ?1", [url])
            }
            exec("COMMIT")
            emptyLog()
            bookmarksChanged()
            return gone
        }
    }

    /// Keeps these bookmarks just as given: each in its folder, with its title and when it was added (Undo puts
    /// deleted ones back so; Bookmark All Tabs keeps a window's tabs so, in their order).
    func setBookmarks(_ entries: [BookmarkEntry]) {
        queue.sync {
            exec("BEGIN")
            for entry in entries where Self.isRecordable(entry.url) {
                run("""
                    INSERT INTO bookmarks(url, title, host, folder, added) VALUES(?1, ?2, ?3, ?4, ?5)
                    ON CONFLICT(url) DO UPDATE SET title = ?2, folder = ?4, added = ?5
                    """, [entry.url, entry.title, Site.host(of: entry.url), entry.folder, entry.added.timeIntervalSince1970])
            }
            exec("COMMIT")
            bookmarksChanged()
        }
    }

    func isBookmarked(_ url: String) -> Bool {
        queue.sync {
            guard let statement = prepare("SELECT 1 FROM bookmarks WHERE url = ?1", [url]) else { return false }
            defer { sqlite3_finalize(statement) }
            return sqlite3_step(statement) == SQLITE_ROW
        }
    }

    /// The bookmarks in this folder itself, not in its folders ("" for Wink's own, in none), the latest added first:
    /// `limit` of them, or all (the Bookmarks menu, and Wink's own as tabs).
    func bookmarks(directlyIn folder: String, limit: Int = -1) -> [BookmarkEntry] {
        queue.sync {
            guard let statement = prepare(
                "SELECT url, title, folder, added FROM bookmarks WHERE folder = ?1 ORDER BY added DESC, url LIMIT ?2",
                [folder, limit]) else { return [] }
            defer { sqlite3_finalize(statement) }
            return bookmarks(from: statement)
        }
    }

    /// Every folder that has bookmarks of its own (named with the folders above it, `A › B`), by name.
    func bookmarkFolders() -> [String] {
        queue.sync {
            guard let statement = prepare("SELECT DISTINCT folder FROM bookmarks WHERE folder <> '' ORDER BY folder COLLATE NOCASE",
                                          []) else { return [] }
            defer { sqlite3_finalize(statement) }
            var names: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW { names.append(String(cString: sqlite3_column_text(statement, 0))) }
            return names
        }
    }

    /// The bookmarks kept for these addresses, of those that are.
    func bookmarks(for urls: [String]) -> [BookmarkEntry] {
        queue.sync {
            var kept: [BookmarkEntry] = []
            for url in urls {
                guard let statement = prepare("SELECT url, title, folder, added FROM bookmarks WHERE url = ?1", [url]) else { continue }
                kept += bookmarks(from: statement)
                sqlite3_finalize(statement)
            }
            return kept
        }
    }

    private func bookmarks(from statement: OpaquePointer?) -> [BookmarkEntry] {
        var rows: [BookmarkEntry] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(BookmarkEntry(url: String(cString: sqlite3_column_text(statement, 0)),
                                      title: sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? "",
                                      folder: sqlite3_column_text(statement, 2).map { String(cString: $0) } ?? "",
                                      added: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3))))
        }
        return rows
    }

    // MARK: - The History view (History › Show All History)

    /// Pages of the history, the latest visited first, `limit` of them from `offset` on; with `text`, only those
    /// whose address or title has it (as typed: "%" and "_" are just themselves).
    func page(matching text: String, offset: Int, limit: Int) -> [HistoryEntry] {
        let needle = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        return queue.sync {
            if needle.isEmpty {
                return query("SELECT url, title, visit_count, last_visit FROM visits ORDER BY last_visit DESC, url LIMIT ?1 OFFSET ?2",
                             [limit, offset])
            }
            return query("""
                SELECT url, title, visit_count, last_visit FROM visits
                WHERE url LIKE '%' || ?1 || '%' ESCAPE '\\' OR title LIKE '%' || ?1 || '%' ESCAPE '\\'
                ORDER BY last_visit DESC, url LIMIT ?2 OFFSET ?3
                """, [needle, limit, offset])
        }
    }

    /// Takes pages out of the history, out of the files too, as Clear Browsing Data does.
    func deleteVisits(urls: [String]) {
        guard !urls.isEmpty else { return }
        queue.sync {
            exec("BEGIN")
            for url in urls { run("DELETE FROM visits WHERE url = ?1", [url]) }
            exec("COMMIT")
            emptyLog()
            changed()
        }
    }

    /// Of `hosts`, those with a page in the history.
    func visitedHosts(among hosts: Set<String>) -> Set<String> {
        queue.sync {
            hosts.filter { host in
                guard let statement = prepare("SELECT 1 FROM visits WHERE host = ?1 LIMIT 1", [host]) else { return false }
                defer { sqlite3_finalize(statement) }
                return sqlite3_step(statement) == SQLITE_ROW
            }
        }
    }

    /// Development (DebugDriver): a page's last visit, moved to `date`.
    func setLastVisit(_ url: String, to date: Date) {
        queue.sync {
            run("UPDATE visits SET last_visit = ?1 WHERE url = ?2", [date.timeIntervalSince1970, url])
            changed()
        }
    }

    // MARK: - Reading List

    /// Keeps a page to read later, unread, as the latest added (a page there already moves up, unread again,
    /// with the copy it has until another is kept).
    func addToReadingList(url: String, title: String) {
        guard Self.isRecordable(url) else { return }
        queue.sync {
            run("""
                INSERT INTO reading_list(url, title, host, added, read, saved) VALUES(?1, ?2, ?3, ?4, NULL, '')
                ON CONFLICT(url) DO UPDATE SET added = ?4, read = NULL, title = CASE WHEN ?2 = '' THEN title ELSE ?2 END
                """, [url, title, Site.host(of: url), Date().timeIntervalSince1970])
        }
    }

    /// The Reading List: the unread pages first, the latest added first, then the read ones, the latest read first.
    func readingList(limit: Int = 100_000) -> [ReadingListEntry] {
        queue.sync {
            guard let statement = prepare("""
                SELECT url, title, added, read, saved FROM reading_list
                ORDER BY read IS NOT NULL, coalesce(read, added) DESC LIMIT ?1
                """, [limit]) else { return [] }
            defer { sqlite3_finalize(statement) }
            return readingListEntries(from: statement)
        }
    }

    func readingListEntry(_ url: String) -> ReadingListEntry? {
        queue.sync { readingListEntry(at: url) }
    }

    /// Pages of the Reading List whose address, site or title has `text` in it, the unread first.
    func searchReadingList(_ text: String, limit: Int = 3) -> [ReadingListEntry] {
        let needle = text.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "%", with: "").replacingOccurrences(of: "_", with: "")
        guard !needle.isEmpty else { return [] }
        return queue.sync {
            guard let statement = prepare("""
                SELECT url, title, added, read, saved FROM reading_list
                WHERE host LIKE ?1 || '%' OR host LIKE 'www.' || ?1 || '%'
                   OR url LIKE '%' || ?1 || '%' OR title LIKE '%' || ?1 || '%'
                ORDER BY read IS NOT NULL, (title LIKE ?1 || '%') DESC, coalesce(read, added) DESC
                LIMIT ?2
                """, [needle, limit]) else { return [] }
            defer { sqlite3_finalize(statement) }
            return readingListEntries(from: statement)
        }
    }

    /// Marks a page of the Reading List read (now), or unread again.
    func markReadingListEntry(_ url: String, read: Bool) {
        queue.sync {
            if read {
                run("UPDATE reading_list SET read = ?1 WHERE url = ?2", [Date().timeIntervalSince1970, url])
            } else {
                run("UPDATE reading_list SET read = NULL WHERE url = ?1", [url])
            }
        }
    }

    func markAllReadingListRead() {
        queue.sync { run("UPDATE reading_list SET read = ?1 WHERE read IS NULL", [Date().timeIntervalSince1970]) }
    }

    /// The page as it came, for a page added from a link: a better title, once it is known.
    func setReadingListTitle(_ url: String, title: String) {
        guard !title.isEmpty else { return }
        queue.sync { run("UPDATE reading_list SET title = ?1 WHERE url = ?2", [title, url]) }
    }

    /// A copy of a page of the Reading List, just kept. Returns the name of one it had before, for its file
    /// to go ("" for none); "" too when the page is no longer on the list, and the new copy isn't wanted.
    func setReadingListCopy(_ url: String, saved: String) -> (before: String, kept: Bool) {
        queue.sync {
            guard let entry = readingListEntry(at: url) else { return ("", false) }
            run("UPDATE reading_list SET saved = ?1 WHERE url = ?2", [saved, url])
            return (entry.saved == saved ? "" : entry.saved, true)
        }
    }

    /// Takes pages off the Reading List, out of the files too, as deleted history is: one, or (`url` nil)
    /// every page read. Returns the names of their copies, for the files to go.
    func removeFromReadingList(_ url: String?) -> [String] {
        queue.sync {
            let which = url == nil ? "read IS NOT NULL" : "url = ?1"
            var copies: [String] = []
            if let statement = prepare("SELECT saved FROM reading_list WHERE \(which)", url.map { [$0] } ?? []) {
                while sqlite3_step(statement) == SQLITE_ROW {
                    if let text = sqlite3_column_text(statement, 0), text.pointee != 0 { copies.append(String(cString: text)) }
                }
                sqlite3_finalize(statement)
            }
            run("DELETE FROM reading_list WHERE \(which)", url.map { [$0] } ?? [])
            emptyLog()
            return copies
        }
    }

    /// The names of every copy the Reading List has, for those left in the folder by no page to go.
    func readingListCopies() -> Set<String> {
        queue.sync {
            var names = Set<String>()
            if let statement = prepare("SELECT saved FROM reading_list WHERE saved != ''", []) {
                while sqlite3_step(statement) == SQLITE_ROW {
                    if let text = sqlite3_column_text(statement, 0) { names.insert(String(cString: text)) }
                }
                sqlite3_finalize(statement)
            }
            return names
        }
    }

    private func readingListEntry(at url: String) -> ReadingListEntry? {
        guard let statement = prepare("SELECT url, title, added, read, saved FROM reading_list WHERE url = ?1", [url]) else { return nil }
        defer { sqlite3_finalize(statement) }
        return readingListEntries(from: statement).first
    }

    private func readingListEntries(from statement: OpaquePointer?) -> [ReadingListEntry] {
        var rows: [ReadingListEntry] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(ReadingListEntry(
                url: String(cString: sqlite3_column_text(statement, 0)),
                title: sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? "",
                added: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)),
                read: sqlite3_column_type(statement, 3) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, 3)),
                saved: sqlite3_column_text(statement, 4).map { String(cString: $0) } ?? ""))
        }
        return rows
    }

    /// The origins of a site's pages in the history (scheme, host and port,
    /// its subdomains' too): where Forget This Site looks for what the engine
    /// keeps per origin. Asked before deleteSite, which takes them away.
    func origins(ofSite site: String) -> [String] {
        queue.sync {
            var found = Set<String>()
            guard let statement = prepare("SELECT DISTINCT url FROM visits WHERE host = ?1 OR host LIKE '%.' || ?1",
                                          [site]) else { return [] }
            defer { sqlite3_finalize(statement) }
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let text = sqlite3_column_text(statement, 0),
                      let parts = URLComponents(string: String(cString: text)),
                      let scheme = parts.scheme, let host = parts.host else { continue }
                found.insert(parts.port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)")
            }
            return found.sorted()
        }
    }

    /// Every web origin history knows (scheme, host and port): where Manage Website Data looks for what sites keep.
    func allOrigins() -> [String] {
        queue.sync {
            var found = Set<String>()
            guard let statement = prepare("SELECT DISTINCT url FROM visits WHERE url LIKE 'http%'", []) else { return [] }
            defer { sqlite3_finalize(statement) }
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let text = sqlite3_column_text(statement, 0),
                      let parts = URLComponents(string: String(cString: text)),
                      let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
                      let host = parts.host?.lowercased() else { continue }
                found.insert(parts.port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)")
            }
            return found.sorted()
        }
    }

    func recent(limit: Int = 50) -> [HistoryEntry] {
        queue.sync { query("SELECT url, title, visit_count, last_visit FROM visits ORDER BY last_visit DESC LIMIT ?1", [limit]) }
    }

    func prune(olderThanDays days: Int) {
        guard days > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86400).timeIntervalSince1970
        queue.async { [self] in
            run("DELETE FROM visits WHERE last_visit < ?1", [cutoff])
            emptyLog()
            changed()
        }
    }

    func clearAll() {
        queue.async { [self] in
            exec("DELETE FROM visits; VACUUM;")
            emptyLog()
            changed()
        }
    }

    /// With Clear Browsing Data for a time: the pages last visited at `date`
    /// or later leave the history. Returns their addresses, read first. (A
    /// page keeps one entry, with its last visit, so one visited before that
    /// time too goes all the same.)
    func deleteVisits(since date: Date) -> [String] {
        queue.sync {
            let cutoff = date.timeIntervalSince1970
            var urls: [String] = []
            if let statement = prepare("SELECT url FROM visits WHERE last_visit >= ?1", [cutoff]) {
                while sqlite3_step(statement) == SQLITE_ROW {
                    if let text = sqlite3_column_text(statement, 0) { urls.append(String(cString: text)) }
                }
                sqlite3_finalize(statement)
            }
            run("DELETE FROM visits WHERE last_visit >= ?1", [cutoff])
            emptyLog()
            changed()
            return urls
        }
    }

    /// Of `hosts`, the ones the history, the bookmarks or the Reading List still have a page of.
    func knownHosts(among hosts: Set<String>) -> Set<String> {
        queue.sync {
            hosts.filter { host in
                ["SELECT 1 FROM visits WHERE host = ?1 LIMIT 1", "SELECT 1 FROM bookmarks WHERE host = ?1 LIMIT 1",
                 "SELECT 1 FROM reading_list WHERE host = ?1 LIMIT 1"].contains { sql in
                    guard let statement = prepare(sql, [host]) else { return false }
                    defer { sqlite3_finalize(statement) }
                    return sqlite3_step(statement) == SQLITE_ROW
                }
            }
        }
    }

    func deleteSite(_ site: String) {
        queue.async { [self] in
            run("DELETE FROM visits WHERE host = ?1 OR host LIKE '%.' || ?1", [site])
            emptyLog()
            changed()
        }
    }

    // MARK: - SQLite plumbing (call on `queue`)

    private func exec(_ sql: String) {
        guard let db else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func prepare(_ sql: String, _ args: [Any]) -> OpaquePointer? {
        guard let db else { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        bind(statement, args)
        return statement
    }

    /// One statement, many rows, one transaction. Returns the rows stored.
    private func bulk(_ sql: String, _ rows: [[Any]]) -> Int {
        guard let db, !rows.isEmpty else { return 0 }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(statement) }
        exec("BEGIN")
        var stored = 0
        for row in rows {
            bind(statement, row)
            if sqlite3_step(statement) == SQLITE_DONE { stored += 1 }
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        exec("COMMIT")
        return stored
    }

    private func bind(_ statement: OpaquePointer?, _ args: [Any]) {
        for (index, arg) in args.enumerated() {
            let position = Int32(index + 1)
            switch arg {
            case let s as String: sqlite3_bind_text(statement, position, s, -1, transient)
            case let i as Int: sqlite3_bind_int64(statement, position, Int64(i))
            case let d as Double: sqlite3_bind_double(statement, position, d)
            default: sqlite3_bind_null(statement, position)
            }
        }
    }

    /// Moves the write-ahead log into the database and cuts it to nothing: until
    /// then it still holds pages from before a deletion, deleted entries and all.
    private func emptyLog() {
        exec("PRAGMA wal_checkpoint(TRUNCATE);")
    }

    private func scalar(_ sql: String) -> Int {
        guard let statement = prepare(sql, []) else { return 0 }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : 0
    }

    private func run(_ sql: String, _ args: [Any]) {
        guard let statement = prepare(sql, args) else { return }
        sqlite3_step(statement)
        sqlite3_finalize(statement)
    }

    private func query(_ sql: String, _ args: [Any]) -> [HistoryEntry] {
        guard let statement = prepare(sql, args) else { return [] }
        defer { sqlite3_finalize(statement) }
        var rows: [HistoryEntry] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let url = String(cString: sqlite3_column_text(statement, 0))
            let title = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            rows.append(HistoryEntry(url: url, title: title,
                                     visitCount: Int(sqlite3_column_int64(statement, 2)),
                                     lastVisit: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3))))
        }
        return rows
    }
}
