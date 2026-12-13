import AVFoundation
import AppKit
import NaturalLanguage

/// The page side of Listen to Page, in a world of the page that is Wink's own (Listening.world):
/// `__winkListenCollect(roots, skip, heading, lang)` gathers the words to read under those elements (the heading
/// first, when it comes before them), sentence by sentence, each with where it is in the page; it answers with the
/// sentences, the paragraph each is in, and the one to start at: the first that starts at or after where a
/// selection starts, or else the first in sight (a page scrolled past its start is read from there).
/// `__winkListen.show(index, from, length, force)` marks a sentence (and a word in it) with the page's own custom
/// highlights, bringing it into sight if the one before was in sight (someone following along; not someone who
/// scrolled away), and `clear()` takes the marks away.
@MainActor
enum ListenScripts {
    static let library = #"""
    globalThis.__winkListenCollect = (roots, skip, heading, lang) => {
      if (globalThis.__winkListen) globalThis.__winkListen.clear();
      const LIMIT = 6000;  // sentences: a long chapter, not a library
      const BLOCK = new Set(['address', 'article', 'aside', 'blockquote', 'caption', 'center', 'dd', 'details', 'dialog', 'div', 'dl',
        'dt', 'fieldset', 'figcaption', 'figure', 'footer', 'form', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'header', 'hgroup', 'hr', 'li',
        'main', 'nav', 'ol', 'p', 'section', 'summary', 'table', 'tbody', 'td', 'tfoot', 'th', 'thead', 'tr', 'ul']);
      // Nothing to say aloud: code, pictures, what a script or a form holds, a word's reading above it (ruby).
      const SKIP = new Set(['pre', 'script', 'style', 'noscript', 'template', 'rt', 'rp', 'img', 'picture', 'svg', 'math', 'canvas',
        'video', 'audio', 'iframe', 'object', 'embed', 'input', 'textarea', 'select', 'button']);
      // A footnote's mark: [12], [citation needed], 3, *.
      const mark = (element) => element.localName === 'sup' && /^\s*(\[[^\]]{0,40}\]|[\d*†‡]{1,3})\s*$/.test(element.textContent);
      const paragraphs = [];
      let paragraph = null;
      const flush = () => {
        if (paragraph && /[\p{L}\p{N}]/u.test(paragraph.text)) paragraphs.push(paragraph);
        paragraph = null;
      };
      const read = new Set();
      // A paragraph's text, with where each of its text nodes starts in it. Spaces, tabs and line ends are all one
      // space, as the page shows them (one for one, so the places stay right); a line break is the end of a line.
      const walk = (node) => {
        for (const child of node.childNodes) {
          if (paragraphs.length > LIMIT) return;
          if (child.nodeType === 3) {
            if (!paragraph) paragraph = { text: '', pieces: [] };
            paragraph.pieces.push([child, paragraph.text.length]);
            paragraph.text += child.data.replace(/\s/g, ' ');
            continue;
          }
          if (child.nodeType !== 1 || read.has(child)) continue;
          const name = child.localName;
          if (SKIP.has(name) || mark(child) || skip(child)) continue;
          if (name === 'br') { if (paragraph) paragraph.text += '\n'; continue; }
          if (BLOCK.has(name)) { flush(); walk(child); flush(); } else walk(child);
        }
      };
      const ahead = (element) => !roots.length || roots[0].contains(element)
        || Boolean(element.compareDocumentPosition(roots[0]) & Node.DOCUMENT_POSITION_FOLLOWING);
      if (heading && ahead(heading)) { flush(); walk(heading); flush(); read.add(heading); }
      for (const root of roots) { flush(); walk(root); flush(); }

      let segmenter;
      try { segmenter = new Intl.Segmenter(lang || undefined, { granularity: 'sentence' }); }
      catch (error) { segmenter = new Intl.Segmenter(undefined, { granularity: 'sentence' }); }
      const sentences = [];
      paragraphs.forEach((p, index) => {
        for (const { segment, index: at } of segmenter.segment(p.text)) {
          let start = at, end = at + segment.length;
          while (start < end && /\s/.test(p.text[start])) start++;
          while (end > start && /\s/.test(p.text[end - 1])) end--;
          if (end > start && sentences.length < LIMIT && /[\p{L}\p{N}]/u.test(p.text.slice(start, end))) sentences.push({ p, index, start, end });
        }
      });

      // Where a place in a paragraph's text is in the page: the last text node that starts at or before it.
      const point = (p, offset, isEnd) => {
        const pieces = p.pieces;
        let low = 0, high = pieces.length - 1;
        while (low < high) {
          const middle = (low + high + 1) >> 1;
          if (pieces[middle][1] <= offset) low = middle; else high = middle - 1;
        }
        let [node, at] = pieces[low];
        let inside = offset - at;
        if (isEnd && inside === 0 && low > 0) { node = pieces[low - 1][0]; inside = node.data.length; }
        else if (inside > node.data.length && !isEnd && low + 1 < pieces.length) { node = pieces[low + 1][0]; inside = 0; }
        return [node, Math.min(inside, node.data.length)];
      };
      const rangeOf = (s, from, to) => {
        try {
          const range = document.createRange();
          const [a, aAt] = point(s.p, from, false), [b, bAt] = point(s.p, to, true);
          range.setStart(a, aAt);
          range.setEnd(b, bAt);
          return range;
        } catch (error) { return null; }
      };

      let first = 0;
      const selection = getSelection();
      if (selection && selection.rangeCount && !selection.isCollapsed) {
        const chosen = selection.getRangeAt(0);
        const found = sentences.findIndex((s) => {
          const range = rangeOf(s, s.start, s.end);
          try { return range && range.comparePoint(chosen.startContainer, chosen.startOffset) <= 0; } catch (error) { return false; }
        });
        if (found >= 0) first = found;
      } else {
        const found = sentences.findIndex((s) => { const range = rangeOf(s, s.start, s.end); return range && range.getBoundingClientRect().bottom > 0; });
        if (found > 0) first = found;
      }

      // The marks: the page's own custom highlights, in a sheet the document adopts (a page's style policy, CSP,
      // governs style elements, not this). Put back if the page takes them away.
      const sheet = new CSSStyleSheet();
      sheet.replaceSync('::highlight(wink-listen){background-color:rgba(252,154,124,.24)}'
        + '::highlight(wink-listen-word){background-color:rgba(252,154,124,.6)}');
      const sentenceMark = new Highlight(), wordMark = new Highlight();
      wordMark.priority = 1;
      const keep = () => {
        if (!document.adoptedStyleSheets.includes(sheet)) document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
        if (CSS.highlights.get('wink-listen') !== sentenceMark) CSS.highlights.set('wink-listen', sentenceMark);
        if (CSS.highlights.get('wink-listen-word') !== wordMark) CSS.highlights.set('wink-listen-word', wordMark);
      };
      const inView = (range) => { const box = range.getBoundingClientRect(); return box.bottom > 0 && box.top < innerHeight; };
      const scroller = (node) => {
        for (let at = node.parentElement; at && at !== document.body && at !== document.documentElement; at = at.parentElement) {
          if (/(auto|scroll|overlay)/.test(getComputedStyle(at).overflowY) && at.scrollHeight > at.clientHeight + 1) return at;
        }
        return null;
      };
      let shown = -1, shownRange = null, scrolledAt = 0, touchedAt = 0;
      // Someone scrolling for themselves (a wheel, a key, a touch, a click): a scroll of Wink's own on its way then no
      // longer counts as followed.
      const touched = () => { touchedAt = Date.now(); };
      const TOUCHES = ['wheel', 'touchstart', 'keydown', 'pointerdown'];
      for (const kind of TOUCHES) addEventListener(kind, touched, { capture: true, passive: true });
      // A quarter of the way down: what was just read stays in sight above it.
      const bring = (range) => {
        const box = range.getBoundingClientRect();
        const behavior = matchMedia('(prefers-reduced-motion: reduce)').matches ? 'instant' : 'smooth';
        const holder = scroller(range.startContainer);
        const top = holder ? holder.getBoundingClientRect().top : 0, height = holder ? holder.clientHeight : innerHeight;
        (holder || window).scrollBy({ top: box.top - top - height / 4, behavior });
        scrolledAt = Date.now();
      };
      const listen = {
        show(index, from, length, force) {
          const s = sentences[index];
          if (!s) return false;
          keep();
          if (index !== shown) {
            // (A smooth scroll of Wink's own still on its way counts as followed, unless someone has scrolled since.)
            const following = force || !shownRange || inView(shownRange) || (Date.now() - scrolledAt < 1500 && touchedAt < scrolledAt);
            shown = index;
            shownRange = rangeOf(s, s.start, s.end);
            sentenceMark.clear();
            if (shownRange) {
              sentenceMark.add(shownRange);
              if (following && !inView(shownRange)) bring(shownRange);
            }
          }
          wordMark.clear();
          if (length > 0) {
            const word = rangeOf(s, s.start + from, Math.min(s.end, s.start + from + length));
            if (word) wordMark.add(word);
          }
          return true;
        },
        clear() {
          for (const kind of TOUCHES) removeEventListener(kind, touched, { capture: true });
          sentenceMark.clear();
          wordMark.clear();
          if (CSS.highlights.get('wink-listen') === sentenceMark) CSS.highlights.delete('wink-listen');
          if (CSS.highlights.get('wink-listen-word') === wordMark) CSS.highlights.delete('wink-listen-word');
          if (document.adoptedStyleSheets.includes(sheet)) document.adoptedStyleSheets = document.adoptedStyleSheets.filter((one) => one !== sheet);
          if (globalThis.__winkListen === listen) delete globalThis.__winkListen;
          return true;
        },
      };
      globalThis.__winkListen = listen;
      return {
        ok: sentences.length > 0, lang, first,
        sentences: sentences.map((s) => s.p.text.slice(s.start, s.end)),
        paragraphs: sentences.map((s) => s.index),
      };
    };
    """#

    /// A web page: its article as Reader finds it, the article's title first when it's above it.
    static let page = library + ReaderScripts.findArticle + #"""

      const heading = top && (top.querySelector('h1') || [...doc.querySelectorAll('h1')].find(visible));
      return __winkListenCollect(parts, junk, heading && visible(heading) ? heading : null,
                                 plain(doc.documentElement.getAttribute('lang')));
    })()
    """#

    /// Reader's own page: its title, then its article.
    static let reader = library + #"""

    (() => {
      const heading = document.querySelector('article > header > h1');
      const content = document.querySelector('article > .content');
      return __winkListenCollect(content ? [content] : [], () => false, heading, document.documentElement.getAttribute('lang') || '');
    })()
    """#
}

/// View › Listen to Page (⇧⌘U): reads the page's article aloud with the Mac's voice for its language, sentence by
/// sentence, marking each on the page (and the word being said) as it goes; Reader's page when Reader is showing.
/// One page at a time: listening to another stops the first. It goes on while its tab is behind (the tab shows its
/// speaker), and stops when the tab's page goes (another page, Reader opening or closing, the tab closed or asleep).
@MainActor
@Observable
final class Listening: NSObject {
    static let shared = Listening()
    /// Wink's own world of the page (not the agents'): the page's scripts can't see what's in it.
    static let world = "wink-listen"

    enum Phase: String { case idle, preparing, speaking, paused }

    /// The speeds offered, as the player's menu lists them.
    static let speeds: [Double] = [0.75, 1, 1.25, 1.5, 2]

    private(set) var phase: Phase = .idle
    /// The tab being read (its id, for the views that show it).
    @ObservationIgnored private(set) weak var tab: Tab?
    private(set) var readingTabID: UUID?
    /// Reader's page, not the page under it.
    private(set) var inReader = false
    /// The sentence being said (or, paused, the one to go on with), and how many there are.
    private(set) var index = 0
    private(set) var count = 0
    /// The voice's name and language, as the player's help shows them.
    private(set) var voiceName = ""
    private(set) var voiceLanguage = ""
    var speed: Double {
        didSet { if speed != oldValue { WinkSettings.shared.listenSpeed = speed; speedChanged() } }
    }

    @ObservationIgnored private(set) var sentences: [String] = []
    @ObservationIgnored private var paragraphs: [Int] = []
    @ObservationIgnored private(set) var first = 0
    @ObservationIgnored private(set) var word: NSRange?
    @ObservationIgnored private var voice: AVSpeechSynthesisVoice?
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    /// The sentences given to the synthesizer, by their utterance (kept, so that each is told apart).
    @ObservationIgnored private var queued: [ObjectIdentifier: Int] = [:]
    @ObservationIgnored private var utterances: [AVSpeechUtterance] = []
    /// Counts each start and stop: an answer from the page about an earlier one comes to nothing.
    @ObservationIgnored private var generation = 0
    /// Paused, then moved or sped up: going on starts that sentence afresh.
    @ObservationIgnored private var restartOnResume = false
    /// Development: a rate of the synthesizer's own (0–1) in place of the speed's, so tests go quickly.
    @ObservationIgnored var testRate: Float?
    /// The marks the page is to show next, and whether a telling is on its way (one at a time, in order).
    @ObservationIgnored private var wantedMark: (index: Int, from: Int, length: Int, force: Bool)?
    @ObservationIgnored private var marking = false

    private override init() {
        speed = Self.speeds.contains(WinkSettings.shared.listenSpeed) ? WinkSettings.shared.listenSpeed : 1
        super.init()
        synthesizer.delegate = self
    }

    var isActive: Bool { phase != .idle }

    func isReading(_ tab: Tab) -> Bool { isActive && readingTabID == tab.id }

    /// Whether the page in this tab can be read: a web page or a file, or Reader.
    static func canListen(to tab: Tab?) -> Bool {
        guard let tab, tab.webView != nil, tab.loadFailure == nil, !tab.hasCrashed, !tab.isAsleep, !tab.isClosing else { return false }
        if tab.reader != nil { return true }
        return ["http", "https", "file"].contains(URLComponents(string: tab.url)?.scheme?.lowercased() ?? "")
    }

    /// View › Listen to Page, or Stop Listening for the tab being read.
    func toggle(_ tab: Tab) {
        if isReading(tab) { stop() } else { start(tab) }
    }

    func start(_ tab: Tab) {
        stop()
        guard Self.canListen(to: tab) else { return }
        generation += 1
        let generation = self.generation
        self.tab = tab
        readingTabID = tab.id
        inReader = tab.reader != nil
        phase = .preparing
        Task { [weak self] in
            guard let self else { return }
            let answer = await self.ask(self.inReader ? ListenScripts.reader : ListenScripts.page, timeout: 15) as? [String: Any]
            guard generation == self.generation, let tab = self.tab else { return }
            let sentences = answer?["sentences"] as? [String] ?? []
            guard answer?["ok"] as? Bool == true, !sentences.isEmpty else {
                self.stop()
                (tab.host as? BrowserWindowController)?.flash("Nothing on this page to read aloud")
                return
            }
            self.sentences = sentences
            self.paragraphs = answer?["paragraphs"] as? [Int] ?? []
            self.count = sentences.count
            self.first = min(max(0, (answer?["first"] as? NSNumber)?.intValue ?? 0), sentences.count - 1)
            self.voice = Self.voice(for: answer?["lang"] as? String ?? "", text: sentences.prefix(40).joined(separator: " "))
            self.voiceName = self.voice?.name ?? ""
            self.voiceLanguage = self.voice?.language ?? ""
            self.speak(from: self.first, force: true)
        }
    }

    func stop() {
        guard phase != .idle || tab != nil else { return }
        generation += 1
        let wasReading = (tab: tab, reader: inReader)
        phase = .idle
        tab = nil
        readingTabID = nil
        inReader = false
        sentences = []
        paragraphs = []
        count = 0
        index = 0
        word = nil
        restartOnResume = false
        wantedMark = nil
        queued = [:]
        utterances = []
        synthesizer.stopSpeaking(at: .immediate)
        // The marks go from the page (if it's still there to be told).
        if let tab = wasReading.tab {
            Task { _ = await Self.ask(tab, reader: wasReading.reader, "globalThis.__winkListen && __winkListen.clear()", timeout: 3) }
        }
    }

    /// The page that was being read goes (another page, Reader opening or closing, the tab closed, asleep, crashed).
    func pageGone(_ tab: Tab) {
        if self.tab === tab { stop() }
    }

    func pause() {
        guard phase == .speaking else { return }
        phase = .paused
        synthesizer.pauseSpeaking(at: .immediate)
    }

    func resume() {
        guard phase == .paused else { return }
        if restartOnResume || !synthesizer.isPaused {
            speak(from: index, force: false)
        } else {
            phase = .speaking
            synthesizer.continueSpeaking()
        }
    }

    func togglePause() { phase == .paused ? resume() : pause() }

    func next() { move(to: index + 1) }

    func previous() { move(to: index - 1) }

    private func move(to wanted: Int) {
        guard phase == .speaking || phase == .paused, count > 0 else { return }
        let target = min(max(0, wanted), count - 1)
        if phase == .paused {
            index = target
            word = nil
            restartOnResume = true
            mark(target, from: 0, length: 0, force: true)
        } else {
            speak(from: target, force: true)
        }
    }

    private func speedChanged() {
        switch phase {
        case .speaking: speak(from: index, force: false)
        case .paused: restartOnResume = true
        default: break
        }
    }

    /// The synthesizer's rate (0–1) for a speed: AVSpeechUtterance's default rate is 1×, and its rates above it are
    /// far from even (measured, words a minute over a long sentence: 0.5 → 204, 0.545 → 255, 0.59 → 306, 0.678 → 408).
    static func rate(for speed: Double) -> Float {
        switch speed {
        case ..<0.9: return 0.25
        case ..<1.1: return AVSpeechUtteranceDefaultSpeechRate
        case ..<1.35: return 0.545
        case ..<1.75: return 0.59
        default: return 0.678
        }
    }

    var rate: Float { testRate ?? Self.rate(for: speed) }

    /// From this sentence on: what was queued goes, and the next few are queued (more as each starts).
    private func speak(from start: Int, force: Bool) {
        guard start < sentences.count else { return stop() }
        queued = [:]
        utterances = []
        restartOnResume = false
        synthesizer.stopSpeaking(at: .immediate)
        index = start
        word = nil
        phase = .speaking
        mark(start, from: 0, length: 0, force: force)
        for at in start..<min(start + 3, sentences.count) { enqueue(at) }
    }

    private func enqueue(_ at: Int) {
        guard at < sentences.count, !queued.values.contains(at) else { return }
        let utterance = AVSpeechUtterance(string: sentences[at])
        utterance.voice = voice
        utterance.rate = rate
        // (A hidden test copy says nothing aloud: the Mac it runs on may be someone's.)
        utterance.volume = DebugDriver.isHeadless ? 0 : 1
        // A breath between paragraphs.
        if at + 1 < sentences.count, at < paragraphs.count, at + 1 < paragraphs.count, paragraphs[at] != paragraphs[at + 1] {
            utterance.postUtteranceDelay = 0.3 / max(speed, 0.5)
        }
        queued[ObjectIdentifier(utterance)] = at
        utterances.append(utterance)
        synthesizer.speak(utterance)
    }

    private func started(_ id: ObjectIdentifier) {
        guard let at = queued[id], phase == .speaking || phase == .paused else { return }
        index = at
        word = nil
        mark(at, from: 0, length: 0, force: false)
        enqueue(at + 3)
    }

    private func speaking(_ id: ObjectIdentifier, _ range: NSRange) {
        guard let at = queued[id], at == index else { return }
        word = range
        mark(at, from: range.location, length: range.length, force: false)
    }

    private func finished(_ id: ObjectIdentifier) {
        guard let at = queued.removeValue(forKey: id) else { return }
        utterances.removeAll { ObjectIdentifier($0) == id }
        if at == sentences.count - 1 { stop() }  // the end: read to the last word
    }

    /// The word being said, as the page has it.
    var saidWord: String {
        guard let word, index < sentences.count else { return "" }
        let sentence = sentences[index] as NSString
        guard word.location + word.length <= sentence.length else { return "" }
        return sentence.substring(with: word)
    }

    var saidSentence: String { index < sentences.count ? sentences[index] : "" }

    /// The rate the sentence being said was given (Development: a change of speed says it again, at the new one).
    var utteredRate: Float? { utterances.first { queued[ObjectIdentifier($0)] == index }?.rate }

    // MARK: The page's marks

    private func mark(_ index: Int, from: Int, length: Int, force: Bool) {
        // (A sentence's mark that hasn't been told yet keeps its "bring it into sight".)
        let force = force || (wantedMark.map { $0.index == index && $0.force } ?? false)
        wantedMark = (index, from, length, force)
        guard !marking else { return }
        marking = true
        Task { [weak self] in
            while let self, let wanted = self.wantedMark {
                self.wantedMark = nil
                _ = await self.ask("globalThis.__winkListen && __winkListen.show(\(wanted.index), \(wanted.from), \(wanted.length), \(wanted.force))",
                                   timeout: 3)
            }
            self?.marking = false
        }
    }

    private func ask(_ script: String, timeout: TimeInterval) async -> Any? {
        guard let tab else { return nil }
        return await Self.ask(tab, reader: inReader, script, timeout: timeout)
    }

    private static func ask(_ tab: Tab, reader: Bool, _ script: String, timeout: TimeInterval) async -> Any? {
        if reader { return try? await tab.reader?.evaluate(script, timeout: timeout) }
        guard tab.webView != nil, !tab.isClosing else { return nil }
        return try? await tab.cdp.evaluate(script, inWorld: world, timeout: timeout)
    }

    // MARK: The voice

    /// The Mac's voice for the page's language (its own, or the one its words are in), the better one of that voice
    /// if it's been downloaded (Spoken Content's "Enhanced" and "Premium"); the Mac's own language's voice otherwise.
    static func voice(for lang: String, text: String) -> AVSpeechSynthesisVoice? {
        var code = languageCode(lang)
        if code.isEmpty || AVSpeechSynthesisVoice(language: code) == nil {
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(String(text.prefix(2000)))
            if let found = recognizer.dominantLanguage.map({ languageCode($0.rawValue) }), AVSpeechSynthesisVoice(language: found) != nil {
                code = found
            }
        }
        guard let chosen = AVSpeechSynthesisVoice(language: code.isEmpty ? nil : code) ?? AVSpeechSynthesisVoice(language: nil) else { return nil }
        let better = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language == chosen.language && $0.name == chosen.name && $0.quality.rawValue > chosen.quality.rawValue
        }
        return better.max { $0.quality.rawValue < $1.quality.rawValue } ?? chosen
    }

    /// A language as the Mac's voices are named by it: "en-us" → "en-US", "zh-Hans" → "zh-CN".
    static func languageCode(_ value: String) -> String {
        let parts = value.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "-").split(separator: "-").map(String.init)
        guard let language = parts.first?.lowercased(), !language.isEmpty else { return "" }
        let scripts = ["zh-hans": "zh-CN", "zh-hant": "zh-TW"]
        if parts.count > 1, let known = scripts[language + "-" + parts[1].lowercased()] { return known }
        guard parts.count > 1, parts[1].count == 2 else { return language }
        return language + "-" + parts[1].uppercased()
    }

    /// Development (DebugDriver `state`).
    var debugSummary: String {
        func json(_ value: Any) -> String {
            (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])).flatMap { String(data: $0, encoding: .utf8) } ?? "null"
        }
        return "listening phase=\(phase.rawValue) tab=\(json(tab?.displayTitle ?? "")) reader=\(inReader) sentence=\(index) of=\(count) "
            + "first=\(first) speed=\(speed) rate=\(String(format: "%.3f", rate)) "
            + "uttered=\(utteredRate.map { String(format: "%.3f", $0) } ?? "-") voice=\(json(voiceLanguage + " " + voiceName)) "
            + "said=\(json(saidSentence)) word=\(json(saidWord)) sentences=\(json(sentences))"
    }
}

// AVSpeechSynthesizer tells its delegate on the main thread (and a word's range before it's said).
extension Listening: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Self.onMain { $0.started(id) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange,
                                       utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Self.onMain { $0.speaking(id, characterRange) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Self.onMain { $0.finished(id) }
    }

    nonisolated private static func onMain(_ work: @escaping @MainActor (Listening) -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { work(Listening.shared) }
        } else {
            Task { @MainActor in work(Listening.shared) }
        }
    }
}
