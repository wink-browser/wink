import AppKit
import NaturalLanguage
import Translation
import WinkEngine

/// Translate Page, as in Safari and Chrome: a page in a language you don't read is offered in the one you do (View ›
/// Translate to English, and the address bar's button), and its words change where they are. The Mac translates them
/// itself, with Apple's Translation framework and the languages downloaded to it: the page's words go nowhere else.
///
/// The page is read and written in a world of it that is Wink's own (`world`), which its scripts can't see. Its words
/// go a block at a time (a paragraph, a heading, a list item), each piece of text marked as its own: the framework
/// gives the translated words back with those marks, in the order the translation reads, and `distribute` hands them
/// back to the pieces, so a link or a bold word keeps its words and the sentence still reads in order. Only text
/// nodes change, so a page's own scripts keep the nodes they hold. What the page shows later (more of a feed, an answer
/// opened) is translated as it comes. Show Original puts every word back, but for those the page has changed since.
/// A tab goes on translating the pages that come in it from that language until then, as Chrome does.
///
/// Needs macOS 26.4, for translation with the pieces marked; the selection's "Translate “…”" (PageWords) needs less.
@MainActor
enum PageTranslator {
    /// What Translate Page can do for a tab's page. Languages are codes as the Translation framework takes them
    /// ("es", "zh-Hans", "en-US").
    enum State: Equatable {
        /// Nothing: the page is in a language you read, or one the Mac can't translate, or not known yet.
        case none
        /// It can be translated.
        case offered(source: String, target: String)
        /// Its words are being translated.
        case translating(source: String, target: String)
        /// They are (and what comes later on the page is, as it comes).
        case translated(source: String, target: String)

        var languages: (source: String, target: String)? {
            switch self {
            case .none: return nil
            case let .offered(source, target), let .translating(source, target), let .translated(source, target):
                return (source, target)
            }
        }

        /// The page shows translated words, or is about to.
        var isOn: Bool {
            switch self {
            case .translating, .translated: return true
            case .none, .offered: return false
            }
        }
    }

    /// Whether this Mac can translate pages (macOS 26.4 and later).
    static var isAvailable: Bool {
        if #available(macOS 26.4, *) { return true }
        return false
    }

    /// The page's own world for the translator, apart from the agents' and Hide Distracting Items'.
    static let world = "wink-translate"

    /// The languages you read, first first: the Mac's (System Settings › General › Language & Region). A test copy
    /// may set its own.
    static var preferredOverride: [String]?
    static var preferred: [String] { preferredOverride ?? Locale.preferredLanguages }

    /// A language's code without its region or script: "en" for "en-US".
    nonisolated static func code(_ identifier: String) -> String {
        Locale.Language(identifier: identifier).languageCode?.identifier ?? identifier.lowercased()
    }

    /// A language's name, as the Mac says it in yours ("English").
    static func name(_ identifier: String) -> String {
        Locale.current.localizedString(forLanguageCode: code(identifier)) ?? identifier
    }

    /// The View menu's item, and the bar button's help, for the tab's page.
    static func menuTitle(_ state: State) -> String {
        switch state {
        case .translating, .translated: return "Show Original"
        case let .offered(_, target): return "Translate to \(name(target))"
        case .none: return "Translate Page"
        }
    }

    /// For the driver: "none", or the state and the languages ("offered es>en-US").
    static func summary(_ state: State) -> String {
        switch state {
        case .none: return "none"
        case let .offered(source, target): return "offered \(source)>\(target)"
        case let .translating(source, target): return "translating \(source)>\(target)"
        case let .translated(source, target): return "translated \(source)>\(target)"
        }
    }

    // MARK: - The page's language

    /// The language a page is written in, from a sample of its words; what the page declares (`<html lang>`) when
    /// they're too few or too mixed to tell. Pages often declare their template's language, not their words'.
    nonisolated static func language(of text: String, declared: String) -> String? {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if words.count >= 40 {
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(String(words.prefix(4000)))
            if let (language, chance) = recognizer.languageHypotheses(withMaximum: 1).first,
               language != .undetermined, chance >= 0.6 {
                return language.rawValue
            }
        }
        let declared = declared.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "-")
        guard !declared.isEmpty, Locale.Language(identifier: declared).languageCode?.isISOLanguage == true else { return nil }
        return declared
    }

    /// A sample of the page's words and the language it declares, read in the translator's world.
    private static let sample = """
        (() => {
          const body = document.body;
          return { lang: document.documentElement.getAttribute('lang') || '', text: body ? body.innerText.slice(0, 4000) : '' };
        })()
        """

    /// Looks at the page that has loaded in `tab`: offered when it's in a language you don't read that the Mac can
    /// translate into one you do, and translated at once when the tab translates that language (see `translate`).
    /// Once soon after it loads, and once more a moment later for a page that builds itself.
    static func check(_ tab: Tab) {
        guard #available(macOS 26.4, *), tab.translation == .none, tab.translationCheck == nil,
              tab.webView != nil, tab.loadFailure == nil, !tab.hasCrashed, tab.agentOwnerID == nil,
              !DebugDriver.isAgentHeadless,
              ["http", "https"].contains(URLComponents(string: tab.url)?.scheme?.lowercased() ?? "") else { return }
        let generation = tab.translationGeneration
        tab.translationCheck = Task { [weak tab] in
            defer { if let tab, tab.translationGeneration == generation { tab.translationCheck = nil } }
            for delay in [0.3, 2.0] {
                try? await Task.sleep(for: .seconds(delay))
                guard let tab, !Task.isCancelled, still(tab, generation) else { return }
                let value = try? await tab.cdp.evaluate(sample, inWorld: world, timeout: 5) as? [String: Any]
                guard !Task.isCancelled, still(tab, generation), let value,
                      let source = language(of: value["text"] as? String ?? "", declared: value["lang"] as? String ?? "")
                else { continue }
                guard !preferred.map(code).contains(code(source)) else { return }  // (a language you read)
                guard let target = await target(for: source), !Task.isCancelled, still(tab, generation),
                      tab.translation == .none else { return }
                tab.translation = .offered(source: source, target: target)
                if let keep = tab.translatesFrom, code(keep) == code(source) { start(tab, source: source, target: target) }
                return
            }
        }
    }

    /// The first language you read that the Mac can translate `source` into (downloaded or not).
    @available(macOS 26.4, *)
    private static func target(for source: String) async -> String? {
        let availability = LanguageAvailability()
        for identifier in preferred {
            let status = await availability.status(from: Locale.Language(identifier: source),
                                                   to: Locale.Language(identifier: identifier))
            if status != .unsupported { return identifier }
        }
        return nil
    }

    /// For the driver: whether the Mac has the languages to translate `source` into `target` ("installed"), could
    /// download them ("supported"), or can't ("unsupported"; "unavailable" before macOS 26.4).
    static func status(from source: String, to target: String) async -> String {
        guard #available(macOS 26.4, *) else { return "unavailable" }
        switch await LanguageAvailability().status(from: Locale.Language(identifier: source),
                                                   to: Locale.Language(identifier: target)) {
        case .installed: return "installed"
        case .supported: return "supported"
        case .unsupported: return "unsupported"
        @unknown default: return "unknown"
        }
    }

    // MARK: - Translating

    /// Translate Page (the View menu, the bar's button): the tab's page, and the pages that come in it from that
    /// language after it, until Show Original.
    static func translate(_ tab: Tab) {
        guard case let .offered(source, target) = tab.translation else { return }
        tab.translatesFrom = source
        start(tab, source: source, target: target)
    }

    /// Show Original: the page's own words back (except those the page has changed since), and the pages after it
    /// as they come.
    static func showOriginal(_ tab: Tab) {
        guard tab.translation.isOn, let languages = tab.translation.languages else { return }
        tab.translatesFrom = nil
        tab.translationJob?.cancel()
        tab.translationJob = nil
        tab.translatedTitle = nil
        tab.translation = .offered(source: languages.source, target: languages.target)
        let generation = tab.translationGeneration
        Task { [weak tab] in
            guard let tab, still(tab, generation) else { return }
            _ = try? await tab.cdp.evaluate("globalThis.__winkTranslate ? __winkTranslate.restore() : 0", inWorld: world, timeout: 5)
        }
    }

    /// The tab's page is another document, or none (a load starting, sleep, a crash, the tab closing): what was
    /// known of the last, and its work, go. (`translatesFrom` stays: it's the tab's.)
    static func reset(_ tab: Tab) {
        tab.translationGeneration += 1
        tab.translationCheck?.cancel()
        tab.translationCheck = nil
        tab.translationJob?.cancel()
        tab.translationJob = nil
        tab.translatedTitle = nil
        if tab.translation != .none { tab.translation = .none }
    }

    /// The tab still shows the document `generation` was taken from.
    private static func still(_ tab: Tab, _ generation: Int) -> Bool {
        tab.translationGeneration == generation && tab.webView != nil && !tab.isClosing
    }

    private static func start(_ tab: Tab, source: String, target: String) {
        guard #available(macOS 26.4, *) else { return }
        tab.translationJob?.cancel()
        tab.translation = .translating(source: source, target: target)
        tab.translationRequests = 0
        let generation = tab.translationGeneration
        let owner = TabReference(tab)
        tab.translationJob = Task { await run(owner, source: source, target: target, generation: generation) }
    }

    /// The tab a translation works for, not kept by it: a tab closing ends the work.
    final class TabReference {
        weak var tab: Tab?
        init(_ tab: Tab) { self.tab = tab }
    }

    /// How many characters of the page `next` gives at a time (a block counting 50 more, for the framework's time
    /// per call): where the page is scrolled to is looked at again after each lot.
    private static let budget = 900

    /// Translates the page's words, what's on screen first, then whatever the page shows later, until the tab
    /// shows another document or Show Original. Two blocks are with the framework at a time (about a fifth faster
    /// than one; more is no faster), and each block's words go into the page as soon as they're there.
    @available(macOS 26.4, *)
    private static func run(_ owner: TabReference, source: String, target: String, generation: Int) async {
        let from = Locale.Language(identifier: source), to = Locale.Language(identifier: target)
        if await LanguageAvailability().status(from: from, to: to) != .installed {
            // Not on the Mac yet: the Mac asks to download the languages, in the tab's window.
            guard let window = (owner.tab?.host as? BrowserWindowController)?.state else { return }
            let downloaded = await download(in: window, from: source, to: target)
            guard !Task.isCancelled, let tab = owner.tab, still(tab, generation) else { return }
            guard downloaded else { return giveUp(tab, source: source, target: target) }
        }
        let session = TranslationSession(installedSource: from, target: to)
        // (The page's script leaves words the page says are in another language as they are.)
        let language = (try? JSONSerialization.data(withJSONObject: source, options: .fragmentsAllowed))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "''"
        func live() -> Tab? {
            guard !Task.isCancelled, let tab = owner.tab, still(tab, generation) else { return nil }
            return tab
        }
        await withTaskGroup(of: (block: Int, texts: [String?]?).self) { group in
            var queue: [Block] = [], running = 0, succeeded = 0, failed = 0
            // Words the page repeats go to the framework once: what came back, and the blocks waiting on the same.
            var known: [String: [String?]] = [:], asked: [Int: Block] = [:], waiting: [String: [Block]] = [:]
            @MainActor func write(_ tab: Tab, _ results: [(block: Block, texts: [String?])]) async {
                for (block, texts) in results {
                    for (piece, words) in zip(block.pieces, texts) where piece.title {
                        if let words { tab.translatedTitle = words.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
                    }
                }
                guard !results.isEmpty,
                      let data = try? JSONSerialization.data(withJSONObject: results.map { [$0.block.id, $0.texts.map { $0.map { $0 as Any } ?? NSNull() }] }),
                      let json = String(data: data, encoding: .utf8) else { return }
                _ = await page(tab, "__winkTranslate.apply(\(json))")
            }
            work: while let tab = live() {
                // Two blocks with the framework, the next ones asked of the page as they're needed; blocks with words
                // the framework has had already are written at once.
                var ready: [(block: Block, texts: [String?])] = []
                while running < 2 {
                    if queue.isEmpty {
                        if !ready.isEmpty {
                            await write(tab, ready)
                            ready = []
                            guard live() != nil else { break work }
                        }
                        let value = await page(tab, "__winkTranslate.next(\(budget), \(language))")
                        guard live() != nil else { break work }
                        if value == nil, succeeded == 0, running == 0, case .translating = tab.translation {
                            giveUp(tab, source: source, target: target)
                            break work
                        }
                        queue = (value as? [Any] ?? []).compactMap(Block.init)
                        if queue.isEmpty { break }  // (nothing more for now)
                    }
                    let block = queue.removeFirst(), key = block.key
                    if let texts = known[key] {
                        ready.append((block, texts))
                    } else if waiting[key] != nil {
                        waiting[key]?.append(block)
                    } else {
                        waiting[key] = []
                        asked[block.id] = block
                        running += 1
                        tab.translationRequests += 1
                        group.addTask { await translated(block, with: session, source: source, target: target) }
                    }
                }
                if !ready.isEmpty {
                    await write(tab, ready)
                    guard live() != nil else { break }
                }
                if running == 0 {
                    if case .translating = tab.translation {
                        if succeeded == 0, failed > 0 {  // (the framework refused all there was)
                            giveUp(tab, source: source, target: target)
                            break work
                        }
                        tab.translation = .translated(source: source, target: target)
                    }
                    try? await Task.sleep(for: .seconds(1))  // (then what the page has shown since)
                    continue
                }
                guard let done = await group.next() else { continue }
                running -= 1
                guard let block = asked.removeValue(forKey: done.block) else { continue }
                let key = block.key, followers = waiting.removeValue(forKey: key) ?? []
                guard let tab = live() else { break }
                guard let texts = done.texts else {
                    failed += 1
                    if succeeded == 0, failed >= 3, case .translating = tab.translation {  // (the very first words refused)
                        giveUp(tab, source: source, target: target)
                        break
                    }
                    queue.insert(contentsOf: followers, at: 0)  // (each tried on its own, as it would have been)
                    continue
                }
                succeeded += 1
                if known.count > 5000 { known.removeAll() }
                known[key] = texts
                await write(tab, [(block, texts)] + followers.map { ($0, texts) })
            }
            group.cancelAll()
        }
    }

    /// Translating failed (the languages weren't downloaded, the framework refused): the page stays as it is.
    private static func giveUp(_ tab: Tab, source: String, target: String) {
        tab.translatesFrom = nil
        tab.translationJob = nil
        tab.translation = .offered(source: source, target: target)
        NSSound.beep()
    }

    /// Runs `call` against the page's translator, put in Wink's world of the page first if it isn't there.
    private static func page(_ tab: Tab, _ call: String) async -> Any? {
        let value = try? await tab.cdp.evaluate("globalThis.__winkTranslate ? (\(call)) : '__missing'", inWorld: world, timeout: 10)
        guard value as? String == "__missing" else { return value }
        return try? await tab.cdp.evaluate(script + ";\n(\(call))", inWorld: world, timeout: 10)
    }

    /// A block of the page as `next` gives it: its number and its pieces of text, in order.
    struct Block {
        struct Piece {
            let id: Int
            let text: String
            /// Words that stay as they are (code, `translate="no"`, `.notranslate`), sent only for the sentence around
            /// them. (Text with no letters, a reference's "[1]", goes as words: kept, the framework pulls its brackets
            /// into the words beside it, and they'd show twice.)
            let keep: Bool
            /// In a link or a style of its own (bold, italic…): words that aren't its own are kept out of it.
            let styled: Bool
            /// The page's title (the tab's name).
            var title = false
        }

        let id: Int
        let pieces: [Piece]
        /// The same words in the same pieces translate the same: a label the page repeats, in a link, a button or
        /// a tooltip (a block of one piece, whatever its style).
        var key: String {
            if pieces.count == 1, let piece = pieces.first { return "\(piece.keep ? "k" : "")|\(piece.text)" }
            return pieces.map { "\($0.keep ? "k" : "")\($0.styled ? "s" : "")|\($0.text)" }.joined(separator: "\u{1E}")
        }

        init?(_ value: Any) {
            guard let parts = value as? [Any], parts.count == 2, let id = parts[0] as? Int,
                  let list = parts[1] as? [[Any]] else { return nil }
            let pieces = list.compactMap { item -> Piece? in
                guard item.count == 3, let piece = item[0] as? Int, let text = item[1] as? String,
                      let flags = item[2] as? Int else { return nil }
                return Piece(id: piece, text: text, keep: flags & 1 != 0, styled: flags & 2 != 0, title: flags & 4 != 0)
            }
            guard !pieces.isEmpty else { return nil }
            self.id = id
            self.pieces = pieces
        }
    }

    /// One block translated, with its pieces marked; nil words if the framework refused it.
    @available(macOS 26.4, *)
    nonisolated private static func translated(_ block: Block, with session: TranslationSession, source: String,
                                               target: String) async -> (block: Int, texts: [String?]?) {
        var text = AttributedString()
        for piece in block.pieces {
            var part = AttributedString(piece.text)
            part[TranslatedPieceKey.self] = piece.id
            if piece.keep { part.translation.skipsTranslation = true }
            text += part
        }
        guard let response = try? await session.translate(text) else { return (block.id, nil) }
        let runs: [Run]
        if let target = response.attributedTargetText {
            runs = target.runs.map { run in
                Run(piece: run[TranslatedPieceKey.self], text: String(target[run.range].characters),
                    keep: run.translation.skipsTranslation == true)
            }
        } else {
            runs = [Run(piece: nil, text: response.targetText, keep: false)]
        }
        return (block.id, repaired(runs, to: block.pieces.map { (id: $0.id, keep: $0.keep, styled: $0.styled) },
                                    originals: block.pieces.map(\.text), source: source, target: target))
    }

    // MARK: - Words back to their pieces

    /// A stretch of translated words, with the piece of the page they came from (nil: not said).
    struct Run: Equatable {
        var piece: Int?
        var text: String
        var keep: Bool
    }

    /// A translated block's words given back to its pieces of text, in the order the translation reads: each piece
    /// takes the next stretch of them, so the block reads as translated whatever pieces the words end up in. The
    /// stretches are chosen to keep a link's or a bold word's own words in it, and other pieces' words out of it
    /// (they go to the plain words around it); which plain words go where among plain words doesn't show. Words a
    /// translation moves across a piece kept as it is (code) can only go on one side of it. Returns each piece's
    /// words, nil for one kept as it is.
    nonisolated static func distribute(_ runs: [Run], to pieces: [(id: Int, keep: Bool, styled: Bool)]) -> [String?] {
        let m = pieces.count, k = runs.count
        guard m > 0 else { return [] }
        guard k > 0 else { return pieces.map { $0.keep ? nil : "" } }
        let never = -Double.infinity
        func gain(_ r: Int, _ p: Int) -> Double {
            let run = runs[r], piece = pieces[p]
            let size = Double(run.text.count)
            let own = run.piece == piece.id
            if piece.keep { return own ? size : never }  // (a kept piece takes only its own words, which it keeps)
            if run.keep { return 0 }  // (a kept piece's words, landed elsewhere: they show in their own place)
            if piece.styled { return own ? 4 * size + 8 : -3 * size }  // (a link's own words in it, others' out)
            return own ? size / 100 : 0  // (which plain words go where among plain words doesn't show)
        }
        // best[r][p]: the most words in their own piece with runs 0...r given out, run r to piece p.
        var best = Array(repeating: Array(repeating: never, count: m), count: k)
        var from = Array(repeating: Array(repeating: -1, count: m), count: k)
        for p in 0..<m { best[0][p] = gain(0, p) }
        if k > 1 {
            for r in 1..<k {
                var top = never, at = -1
                for p in 0..<m {
                    if best[r - 1][p] > top { top = best[r - 1][p]; at = p }
                    let g = gain(r, p)
                    if top > never, g > never { best[r][p] = top + g; from[r][p] = at }
                }
            }
        }
        var last = 0
        for p in 1..<m where best[k - 1][p] > best[k - 1][last] { last = p }
        var given = Array(repeating: 0, count: k)
        var p = last
        for r in stride(from: k - 1, through: 0, by: -1) {
            given[r] = p
            if r > 0 { p = max(from[r][p], 0) }
        }
        var texts = Array(repeating: "", count: m)
        for r in 0..<k {
            let piece = pieces[given[r]]
            if piece.keep || (runs[r].keep && runs[r].piece != piece.id) { continue }
            texts[given[r]] += runs[r].text
        }
        // A link's or a bold word's spaces at its ends belong to the words around it.
        for p in 0..<m where pieces[p].styled && !pieces[p].keep {
            if p + 1 < m, !pieces[p + 1].keep {
                let trimmed = texts[p].replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
                if trimmed.count < texts[p].count, !trimmed.isEmpty {
                    texts[p + 1] = String(texts[p].dropFirst(trimmed.count)) + texts[p + 1]
                    texts[p] = trimmed
                }
            }
            if p > 0, !pieces[p - 1].keep {
                let trimmed = texts[p].replacingOccurrences(of: "^\\s+", with: "", options: .regularExpression)
                if trimmed.count < texts[p].count, !trimmed.isEmpty {
                    texts[p - 1] += String(texts[p].prefix(texts[p].count - trimmed.count))
                    texts[p] = trimmed
                }
            }
        }
        return pieces.indices.map { pieces[$0].keep ? nil : texts[$0] }
    }

    /// `distribute`, then put right what the framework is known to do to a block's pieces (and, given the
    /// languages, to a label: `dressed`).
    nonisolated static func repaired(_ runs: [Run], to pieces: [(id: Int, keep: Bool, styled: Bool)], originals: [String],
                                     source: String? = nil, target: String? = nil) -> [String?] {
        var texts = distribute(runs, to: pieces)
        peel(&texts, pieces: pieces, originals: originals)
        edges(&texts, pieces: pieces, originals: originals)
        // The space between two pieces (two links side by side), given nothing: it stays.
        for p in pieces.indices where !originals[p].isEmpty && originals[p].allSatisfy(\.isWhitespace) && texts[p] == "" {
            texts[p] = nil
        }
        if let target { dressed(&texts, originals: originals, source: source ?? "", target: target) }
        return texts
    }

    /// A label the framework gives back in lower case (a menu's "Wirtschaft" comes back "economy"): a block that
    /// starts with a capital letter, or in a language without them, starts with one translated too, unless its first
    /// word has capitals of its own ("iPhone") or starts an address. And in English a one-word label in the infinitive ("Editar", "Lire", "Buscar") isn't "to edit" or
    /// "to look for" but "Edit", "Look for".
    nonisolated static func dressed(_ texts: inout [String?], originals: [String], source: String, target: String) {
        let wordy = originals.indices.filter { originals[$0].contains(where: \.isLetter) }
        let endings = ["es": ["r", "rse"], "pt": ["r"], "ca": ["r"], "gl": ["r"], "fr": ["r", "re"], "it": ["re"], "de": ["n"],
                       "nl": ["n"]][code(source)] ?? []
        if code(target) == "en", wordy.count == 1, let p = wordy.first, let words = texts[p] {
            let own = originals[p].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let said = words.trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = said.dropFirst(3)  // ("to look for", "to log in": a verb and its words, up to three)
            if !own.contains(where: \.isWhitespace), endings.contains(where: { own.hasSuffix($0) }), said.count > 3,
               said.lowercased().hasPrefix("to "), rest.first?.isLetter == true, rest.allSatisfy({ $0.isLetter || $0 == " " }),
               rest.split(separator: " ").count <= 3 {
                let lead = words.prefix(while: \.isWhitespace), trail = words.reversed().prefix(while: \.isWhitespace)
                texts[p] = String(lead) + rest + String(trail.reversed())
            }
        }
        // (A language without capitals, Japanese, Arabic…, can't say: a label it starts is taken to start with one.)
        let wordlike: (Character) -> Bool = { $0.isLetter || $0.isNumber }
        guard let first = originals.joined().first(where: wordlike), first.isUppercase || (first.isLetter && !first.isLowercase)
        else { return }
        for p in texts.indices {
            guard let words = texts[p] else {
                if originals[p].contains(where: wordlike) { return }  // (it starts with words kept as they are)
                continue
            }
            guard let at = words.firstIndex(where: wordlike) else { continue }
            let word = words[at...].prefix(while: \.isLetter), after = words[at...].dropFirst(word.count).first
            // (Not a word with capitals of its own, nor the start of an address: www.example.com, name@example.com.)
            if words[at].isLowercase, !word.dropFirst().contains(where: \.isUppercase), !".@/:_".contains(after ?? " ") {
                texts[p] = words.replacingCharacters(in: at...at, with: String(words[at]).capitalized)
            }
            return
        }
    }


    /// Punctuation a translation put at the end (or the start) of a link or a bold word, beyond what its own words
    /// end (start) with (the comma after a link), taken out of it: to a bracket of its own after (before) it that
    /// got nothing, then to the words after (before) it.
    nonisolated static func edges(_ texts: inout [String?], pieces: [(id: Int, keep: Bool, styled: Bool)], originals: [String]) {
        func blank(_ s: String?) -> Bool { (s ?? "").allSatisfy(\.isWhitespace) }
        func letterless(_ s: String) -> Bool { !s.unicodeScalars.contains { CharacterSet.letters.contains($0) } }
        for p in pieces.indices where pieces[p].styled && !pieces[p].keep && !blank(texts[p]) {
            let own = originals[p].trimmingCharacters(in: .whitespacesAndNewlines)
            // After it.
            if let words = texts[p] {
                let space = words.reversed().prefix { $0.isWhitespace }.count
                let body = words.dropLast(space)
                let extra = body.reversed().prefix { $0.isPunctuation }.count - own.reversed().prefix { $0.isPunctuation }.count
                if extra > 0, body.count > extra {
                    var rest = Substring(String(body.suffix(extra)) + String(words.suffix(space)))
                    texts[p] = String(body.dropLast(extra))
                    var q = p + 1
                    while q < pieces.count, !pieces[q].keep, blank(texts[q]) {
                        let theirs = originals[q].trimmingCharacters(in: .whitespacesAndNewlines)
                        if !theirs.isEmpty, letterless(theirs), rest.hasPrefix(theirs) {
                            texts[q] = theirs
                            rest = rest.dropFirst(theirs.count)
                        }
                        q += 1
                    }
                    if !rest.isEmpty {
                        if q < pieces.count, !pieces[q].keep, let after = texts[q] { texts[q] = String(rest) + after }
                        else { texts[p]! += rest }  // (nowhere else for it)
                    }
                }
            }
            // Before it.
            if let words = texts[p] {
                let space = words.prefix { $0.isWhitespace }.count
                let body = words.dropFirst(space)
                let extra = body.prefix { $0.isPunctuation }.count - own.prefix { $0.isPunctuation }.count
                if extra > 0, body.count > extra {
                    var rest = Substring(String(words.prefix(space)) + String(body.prefix(extra)))
                    texts[p] = String(body.dropFirst(extra))
                    var q = p - 1
                    while q >= 0, !pieces[q].keep, blank(texts[q]) {
                        let theirs = originals[q].trimmingCharacters(in: .whitespacesAndNewlines)
                        if !theirs.isEmpty, letterless(theirs), rest.hasSuffix(theirs) {
                            texts[q] = theirs
                            rest = rest.dropLast(theirs.count)
                        }
                        q -= 1
                    }
                    if !rest.isEmpty {
                        if q >= 0, !pieces[q].keep, let before = texts[q] { texts[q] = before + String(rest) }
                        else { texts[p] = String(rest) + texts[p]! }
                    }
                }
            }
        }
    }

    /// Text with no letters that the framework glued onto the words beside it (a reference's "[", the "),"
    /// after a word in italics) taken off them again and given back to its own piece, which got nothing: a bracket
    /// isn't drawn in bold, or in another link. The words before it first, then the words after it.
    nonisolated static func peel(_ texts: inout [String?], pieces: [(id: Int, keep: Bool, styled: Bool)], originals: [String]) {
        func blank(_ s: String?) -> Bool { (s ?? "").allSatisfy(\.isWhitespace) }
        let lost = pieces.indices.filter { p in
            !pieces[p].keep && blank(texts[p]) && !blank(originals[p])
                && !originals[p].unicodeScalars.contains { CharacterSet.letters.contains($0) }
        }
        for p in lost.reversed() {
            let own = originals[p].trimmingCharacters(in: .whitespacesAndNewlines)
            var q = p - 1
            while q >= 0, !pieces[q].keep, blank(texts[q]) { q -= 1 }
            guard q >= 0, !pieces[q].keep, let words = texts[q] else { continue }
            let space = words.reversed().prefix { $0.isWhitespace }.count
            let body = words.dropLast(space)
            guard body.hasSuffix(own), body.count > own.count else { continue }
            texts[q] = String(body.dropLast(own.count))
            texts[p] = own + String(words.suffix(space))
        }
        for p in lost where blank(texts[p]) {
            let own = originals[p].trimmingCharacters(in: .whitespacesAndNewlines)
            var q = p + 1
            while q < pieces.count, !pieces[q].keep, blank(texts[q]) { q += 1 }
            guard q < pieces.count, !pieces[q].keep, let words = texts[q] else { continue }
            let space = words.prefix { $0.isWhitespace }.count
            let body = words.dropFirst(space)
            guard body.hasPrefix(own), body.count > own.count else { continue }
            texts[q] = String(body.dropFirst(own.count))
            texts[p] = String(words.prefix(space)) + own
        }
    }

    // MARK: - Languages not downloaded yet

    /// Asks the Mac to download the languages for translating `source` into `target`, in `window` (its own question,
    /// from the window's TranslationAnchorView). True once they're there.
    @available(macOS 26.4, *)
    private static func download(in window: BrowserWindowState, from source: String, to target: String) async -> Bool {
        let key = ObjectIdentifier(window)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                downloadWaiters.removeValue(forKey: key)?.resume(returning: false)  // (one question at a time)
                downloadWaiters[key] = done
                window.languageDownload = LanguageDownload(source: source, target: target)
            }
        } onCancel: {
            Task { @MainActor in finishDownload(in: window, downloaded: false) }
        }
    }

    private static var downloadWaiters: [ObjectIdentifier: CheckedContinuation<Bool, Never>] = [:]

    static func finishDownload(in window: BrowserWindowState, downloaded: Bool) {
        window.languageDownload = nil
        downloadWaiters.removeValue(forKey: ObjectIdentifier(window))?.resume(returning: downloaded)
    }

    // MARK: - The page's side

    /// The translator in the page's world (`__winkTranslate`): `next(budget, source)` gives the blocks still to translate,
    /// on screen first (where the page is scrolled to now, its text before its menus and sidebars), as
    /// [block, [[piece, words, flags]]] (flags: 1 kept as it is, 2 styled, 4 the page's title); `apply` writes their
    /// words, [[block, [words or null]]]; `restore` puts the page's own back. A piece is a text node, or the words of
    /// an attribute that shows or is read out (a block of its own): only its words change. A watcher notes what the
    /// page adds or changes, for the next `next`.
    static let script = """
        (() => {
          if (globalThis.__winkTranslate) return;
          // Never read: what isn't text to read, and what the person is typing.
          const unread = new Set(['script', 'style', 'noscript', 'template', 'textarea', 'input', 'select', 'option', 'svg',
            'math', 'canvas', 'iframe', 'object', 'embed', 'audio', 'video', 'head', 'title']);
          // Inside a block's lines, unless styled otherwise.
          const inline = new Set(['a', 'abbr', 'acronym', 'b', 'bdi', 'bdo', 'big', 'cite', 'data', 'dfn', 'em', 'font', 'i',
            'ins', 'del', 'label', 'mark', 'q', 'ruby', 'rb', 'rp', 'rt', 's', 'small', 'span', 'strike', 'strong', 'sub',
            'sup', 'time', 'tt', 'u', 'nobr', 'img']);
          // Words with a look of their own, which other words stay out of.
          const styledTags = new Set(['a', 'abbr', 'b', 'big', 'cite', 'dfn', 'em', 'i', 'ins', 'del', 'label', 'mark', 'q',
            's', 'small', 'strike', 'strong', 'sub', 'sup', 'u']);
          // Words that stay as they are.
          const kept = '[translate="no"], .notranslate, code, kbd, samp, var, pre';
          // Attributes whose words show (a search box's placeholder, a button's label) or are read out (a picture's
          // description, a label for VoiceOver, a tooltip): the HTML standard's translatable attributes, and ARIA's
          // label. Those that don't show go after what's on screen, and after all the text for what isn't.
          const labels = ['placeholder', 'value', 'alt', 'title', 'aria-label'];
          const shown = new Set(['placeholder', 'value']);
          // Elements whose attributes aren't words to read (a style's title names its set of styles).
          const silent = new Set(['script', 'style', 'link', 'meta', 'base', 'noscript', 'template', 'head', 'title']);
          const letters = /\\p{L}/u;
          let on = false, observer = null, nodes = [], original = [], written = [], flags = [], known = new WeakMap(), from = '';
          let labelled = new WeakMap(), groups = new Map(), todo = [], pending = new Set(), relabel = new Set(), nextGroup = 0;
          const inlineSeen = new WeakMap();

          const isInline = el => {
            if (!inline.has(el.localName)) return false;
            let seen = inlineSeen.get(el);
            if (seen === undefined) {
              const display = getComputedStyle(el).display;
              seen = display.startsWith('inline') || display === 'contents' || display.startsWith('ruby');
              inlineSeen.set(el, seen);
            }
            return seen;
          };
          const up = el => el.parentElement || (el.parentNode && el.parentNode.host) || null;
          // The page's title: the first title element that isn't a drawing's.
          const titleElement = () => {
            for (const t of document.getElementsByTagName('title')) if (!t.closest('svg')) return t;
            return null;
          };
          // In what isn't read (a style, a script, a field…), or where the person types: a node the page adds there
          // later is left alone too. The page's title is read.
          const outside = node => {
            let el = node.nodeType === 1 ? node : node.nodeType === 11 ? node.host
              : node.parentElement || (node.parentNode && node.parentNode.host) || null;
            if (!el) return false;
            if (el.localName === 'title' && el === titleElement()) return false;
            if (el.isContentEditable) return true;
            for (; el; el = up(el)) if (unread.has(el.localName)) return true;
            return false;
          };
          // An element whose attributes aren't read: in what isn't read, or being typed in.
          const hidden = el => el.isContentEditable || !!(up(el) && outside(up(el)));
          // Words the page says are in another language (a link to the page in German, "Deutsch"; a Latin name): as
          // they are. (What the whole page says it's in is often wrong, so only what an element in it says counts.)
          const foreign = el => {
            const marked = el && el.closest('[lang]');
            if (!marked || marked === document.documentElement || marked === document.body || !from) return false;
            const lang = (marked.getAttribute('lang') || '').toLowerCase().split(/[-_]/)[0];
            return !!lang && lang !== from;
          };
          // Codes, which a translation garbles (a language switcher's "EN | DE": "in | of"): words of two capitals at most.
          const codes = text => { const words = text.match(/[\\p{L}\\p{N}]+/gu); return !!words && words.every(w => /^[\\p{Lu}\\p{N}]{1,2}$/u.test(w)); };
          const remember = (text, styled) => {
            const id = nodes.length;
            nodes.push(text);
            original.push(text.data);
            written.push(undefined);
            const parent = text.parentElement;
            const keep = !!(parent && (parent.closest(kept) || foreign(parent)));
            const heading = !!parent && parent.localName === 'title';
            flags.push((keep ? 1 : 0) | (styled ? 2 : 0) | (heading ? 4 : 0));
            known.set(text, id);
            return id;
          };
          // A piece's words now, whether it's still there and as the page had it, and its words written.
          const valueOf = n => { const x = nodes[n]; return x.nodeType === 3 ? x.data : x.el.getAttribute(x.name); };
          const alive = n => {
            const x = nodes[n];
            return !!x && (x.nodeType === 3 ? x.isConnected : x.el.isConnected) && valueOf(n) === original[n];
          };
          const put = (n, value) => { const x = nodes[n]; if (x.nodeType === 3) x.data = value; else x.el.setAttribute(x.name, value); };
          // Words of a piece to translate: not kept as they are, and with letters.
          const wordy = id => !(flags[id] & 1) && letters.test(original[id]);
          // The page's own furniture (its menus, sidebars, banner and footer): after its text, where both show.
          const furniture = 'nav, aside, [role=navigation], [role=banner], [role=contentinfo], [role=complementary], ' +
            '[role=search], [role=menu], [role=menubar], [role=toolbar]';
          const isFurniture = block => {
            if (!block || !block.closest) return false;
            if (block.closest(furniture)) return true;
            const edge = block.closest('header, footer');
            return !!edge && !(edge.parentElement && edge.parentElement.closest('article, main, section, [role=main], [role=article]'));
          };
          // An element's attributes with words, each a block of its own (a field's placeholder, a picture's alt…).
          const translatable = (el, name) => {
            switch (name) {
              case 'placeholder': return el.localName === 'input' || el.localName === 'textarea';
              // (A button's label; a submit button's only without a name, when the form doesn't send it.)
              case 'value': return el.localName === 'input' && (el.type === 'button' || el.type === 'reset'
                || (el.type === 'submit' && !el.name));
              case 'alt': return el.localName === 'img' || el.localName === 'area' || (el.localName === 'input' && el.type === 'image');
              default: return true;
            }
          };
          const label = el => {
            if (silent.has(el.localName)) return;
            let mine = labelled.get(el), keep;
            for (const name of labels) {
              if (!el.hasAttribute(name) || (mine && mine.has(name))) continue;
              const value = el.getAttribute(name);
              if (!letters.test(value) || codes(value) || !translatable(el, name)) continue;
              if (keep === undefined) keep = !!el.closest(kept) || foreign(el);
              if (keep) return;
              if (!mine) { mine = new Map(); labelled.set(el, mine); }
              const id = nodes.length;
              nodes.push({ el, name });
              original.push(value);
              written.push(undefined);
              flags.push(0);
              mine.set(name, id);
              const group = nextGroup++;
              groups.set(group, [id]);
              todo.push({ id: group, block: el, furniture: isFurniture(el), quiet: !shown.has(name), title: false, rank: 7, top: 0 });
            }
          };
          const queue = (block, ids) => {
            while (ids.length && !original[ids[0]].trim()) ids.shift();  // (a space at a block's ends isn't read)
            while (ids.length && !original[ids[ids.length - 1]].trim()) ids.pop();
            if (!ids.some(wordy)) return;  // (nothing in it to translate)
            if (codes(ids.filter(wordy).map(n => original[n]).join(' '))) return;
            // A long block goes in parts.
            const title = !!block && block.localName === 'title';
            let part = [], size = 0;
            const close = () => {
              if (!part.length) return;
              const id = nextGroup++;
              groups.set(id, part);
              todo.push({ id, block, furniture: isFurniture(block), quiet: false, title, rank: 7, top: 0 });
              part = [];
              size = 0;
            };
            for (const id of ids) {
              if (size && size + original[id].length > 3000) close();
              part.push(id);
              size += original[id].length;
            }
            close();
          };
          const scan = root => {
            if (outside(root)) return;
            if (root.nodeType === 1) label(root);
            let group = null;
            const close = () => { if (group) queue(group.block, group.ids); group = null; };
            const consider = text => {
              if (known.has(text)) { close(); return; }
              if (!text.data.trim()) {
                // The space between two pieces of a line (two links side by side) is read with them.
                if (!group) return;
                const place = placeOf(text);
                if (place.block === group.block) group.ids.push(remember(text, place.styled));
                return;
              }
              const place = placeOf(text);
              if (group && group.block !== place.block) close();
              if (!group) group = { block: place.block, ids: [] };
              group.ids.push(remember(text, place.styled));
            };
            if (root.nodeType === 3) { consider(root); close(); return; }
            const shadows = [];
            const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
              acceptNode: n => {
                if (n.nodeType !== 1) return NodeFilter.FILTER_ACCEPT;
                if (n.isContentEditable) return NodeFilter.FILTER_REJECT;
                label(n);  // (even where its contents aren't read: a field's placeholder)
                return unread.has(n.localName) ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT;
              },
            });
            for (let n = walker.nextNode(); n; n = walker.nextNode()) {
              if (n.nodeType === 3) { consider(n); continue; }
              if (n.localName === 'br' || !isInline(n)) close();
              if (n.shadowRoot) shadows.push(n.shadowRoot);
            }
            close();
            for (const shadow of shadows) {
              if (observer) observer.observe(shadow, watched);
              scan(shadow);
            }
          };
          // The block a text node's line is in, and whether a style of its own is between them.
          const placeOf = text => {
            let el = text.parentElement || (text.parentNode && text.parentNode.host) || null, styled = false;
            while (el && isInline(el)) {
              if (styledTags.has(el.localName)) styled = true;
              el = up(el);
            }
            return { block: el, styled };
          };
          const watched = { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: labels };
          const watch = records => {
            for (const record of records) {
              if (record.type === 'characterData') {
                const text = record.target, id = known.get(text);
                if (id === undefined) { pending.add(text); continue; }
                if (text.data === written[id] || text.data === original[id]) continue;
                nodes[id] = null;  // (the page wrote its own words: they're new words)
                known.delete(text);
                pending.add(text);
              } else if (record.type === 'attributes') {
                const el = record.target, name = record.attributeName, mine = labelled.get(el), id = mine && mine.get(name);
                if (id !== undefined) {
                  const value = el.getAttribute(name);
                  if (value === written[id] || value === original[id]) continue;
                  nodes[id] = null;
                  mine.delete(name);
                }
                relabel.add(el);
              } else {
                for (const added of record.addedNodes) pending.add(added);
              }
            }
          };
          const begin = () => {
            on = true;
            observer = new MutationObserver(watch);
            observer.observe(document.documentElement, watched);
            const title = titleElement();
            if (title) scan(title);
            if (document.body) scan(document.body);
          };

          globalThis.__winkTranslate = {
            next(budget, language) {
              if (!on) { from = String(language || '').toLowerCase().split(/[-_]/)[0]; begin(); }
              if (pending.size) {
                const roots = [...pending];
                pending.clear();
                for (const root of roots) {
                  if (!root.isConnected) continue;
                  if (root.nodeType === 3) {
                    if (!outside(root)) scan(placeOf(root).block || root);
                  } else if (root.nodeType === 1) {
                    if (!outside(root)) scan(root);
                    else if (!hidden(root)) label(root);  // (a field the page adds: its placeholder)
                  }
                }
              }
              if (relabel.size) {
                for (const el of relabel) if (el.isConnected && !hidden(el)) label(el);
                relabel.clear();
              }
              // On screen first, then below it, then above it, then what isn't shown: where the page is now. In each,
              // the page's text before its furniture, and from the top down (from the bottom up, above the screen).
              // The title (the tab's name) after the text on screen; words that don't show (a tooltip, what VoiceOver
              // reads) after the screen's menus, and those of what isn't on screen after all the text.
              for (const entry of todo) {
                if (entry.title) { entry.rank = 1; entry.top = -1e9; continue; }
                const block = entry.block;
                let where = 3;
                if (block && block.getBoundingClientRect && block.isConnected) {
                  const r = block.getBoundingClientRect();
                  entry.top = r.top;
                  where = r.width === 0 && r.height === 0 ? 3 : r.bottom > 0 && r.top < innerHeight ? 0 : r.top >= innerHeight ? 1 : 2;
                }
                entry.rank = entry.quiet ? (where === 0 ? 1.5 : 8 + where) : where * 2 + (entry.furniture ? 1 : 0);
              }
              todo.sort((a, b) => a.rank - b.rank || (a.rank >> 1 === 2 ? b.top - a.top : a.top - b.top));
              const out = [];
              let size = 0;
              while (todo.length && (size === 0 || size < budget)) {
                const { id } = todo.shift();
                const ids = (groups.get(id) || []).filter(alive);
                if (!ids.some(wordy)) { groups.delete(id); continue; }
                groups.set(id, ids);
                size += 50;  // (the framework's time for a block of its own)
                const pieces = ids.map((n, i) => {
                  let words = original[n].replace(/\\s+/g, ' ');
                  if (i === 0) words = words.trimStart();
                  if (i === ids.length - 1) words = words.trimEnd();
                  size += words.length;
                  return [n, words, flags[n]];
                });
                out.push([id, pieces]);
              }
              return out;
            },
            apply(list) {
              if (!on) return 0;
              let changed = 0;
              for (const [id, texts] of list) {
                const ids = groups.get(id);
                groups.delete(id);
                if (!ids) continue;
                ids.forEach((n, i) => {
                  const words = texts[i];
                  if (words === null || words === undefined || !alive(n)) return;
                  const x = nodes[n];
                  if (x.nodeType === 3 ? outside(x) : hidden(x.el)) return;  // (being typed in by now)
                  const lead = i === 0 ? original[n].match(/^\\s*/)[0] : '';
                  const trail = i === ids.length - 1 ? original[n].match(/\\s*$/)[0] : '';
                  const value = lead + words + trail;
                  if (value === valueOf(n)) return;
                  put(n, value);
                  written[n] = value;
                  changed++;
                });
              }
              if (observer) observer.takeRecords();  // (Wink's own writing)
              return changed;
            },
            restore() {
              on = false;
              if (observer) { observer.disconnect(); observer = null; }
              let restored = 0;
              nodes.forEach((x, n) => {
                if (x && written[n] !== undefined && (x.nodeType === 3 ? x.isConnected : x.el.isConnected) && valueOf(n) === written[n]) {
                  put(n, original[n]);
                  restored++;
                }
              });
              nodes = []; original = []; written = []; flags = []; known = new WeakMap(); labelled = new WeakMap();
              groups = new Map(); todo = []; pending = new Set(); relabel = new Set();
              return restored;
            },
          };
        })()
        """
}

/// Marks a piece of a page's text in what goes to the Translation framework, so its words come back marked
/// (PageTranslator).
enum TranslatedPieceKey: CodableAttributedStringKey {
    typealias Value = Int
    static let name = "WinkPiece"
}

/// A language download the Mac is asked for in a window (see PageTranslator.download), for its TranslationAnchorView.
struct LanguageDownload: Equatable {
    let source: String
    let target: String
}
