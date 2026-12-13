import AppKit
import WinkEngine

/// Hide Distracting Items, as in Safari: parts of a page the user picked to hide
/// (a cookie banner, a sign-up box, an ad, a bar that follows the page), hidden
/// again whenever that page shows, before it is first drawn.
///
/// A page is its address without the query or the fragment. What is kept for it
/// is CSS selectors for the parts hidden, made by the page script below when the
/// part was picked, and whether hiding them freed the page's scrolling (a banner
/// that locks the page while it shows). Everyday windows keep them in
/// `hidden-items.json`; private windows keep their own, in memory, until the
/// last private window closes. Everyday hidings never show in a private window,
/// where a site could see them and know the visitor.
///
/// A tab on a site where something is hidden is given one DevTools new-document
/// script (with Page.enable, without which the engine never runs it), in a world
/// of Wink's own (`world`), not the agents': the engine gives a world made that
/// way the run of every site, and only Wink's own script ever runs in this one.
/// The script holds the selectors of that site's pages alone, so that no site is
/// handed what was hidden on another's: a page of another site on its way (the
/// engine's OnBeforeBrowse) has its site's given before it comes, and run again
/// as it comes, in case it came first. A brand-new tab's first page can: DevTools
/// hands the script to a renderer only as that renderer starts, with the page, so
/// the page's own script may see a hidden part, and now and then a frame is drawn
/// with it (Tests/browser_ux_test.py, hide_items). It puts a sheet in the page that is that
/// page's own; given again when what is hidden changes, it runs at once.
@MainActor
@Observable
final class HiddenItems {
    static let shared = HiddenItems()
    /// The page world Hide Distracting Items runs in.
    static let world = "wink-hide"

    struct Page: Codable, Equatable {
        var selectors: [String]
        /// The page locks its scrolling while what was hidden shows, and is let scroll.
        var unlocksScroll: Bool
        /// When something was last hidden on it (Clear Browsing Data for a time goes by it).
        var changed: Date
    }

    private(set) var everyday: [String: Page] = [:]
    private(set) var privately: [String: Page] = [:]
    @ObservationIgnored private let file = WinkPaths.shared.state.appendingPathComponent("hidden-items.json")

    private init() {
        if let data = try? Data(contentsOf: file), let pages = try? JSONDecoder().decode([String: Page].self, from: data) {
            everyday = pages.filter { !$0.value.selectors.isEmpty }
        }
    }

    /// The page an address is, for hiding: `scheme://host[:port]/path`, as a page's own
    /// `location.origin + location.pathname` says it. Nil for what isn't a web page.
    static func key(of address: String) -> String? {
        guard let parts = URLComponents(string: address), let scheme = parts.scheme?.lowercased(),
              scheme == "http" || scheme == "https", var host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
        let port = parts.port.map { ":\($0)" } ?? ""
        let path = parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
        return "\(scheme)://\(host)\(port)\(path)"
    }

    /// The site a page is of, for hiding (`key(of:)` without the path): `scheme://host[:port]`.
    static func origin(of address: String) -> String? {
        guard let key = key(of: address), let start = key.range(of: "://"),
              let slash = key[start.upperBound...].firstIndex(of: "/") else { return nil }
        return String(key[..<slash])
    }

    /// Whether a tab is one whose pages can have parts hidden: the user's own, everyday or private.
    static func applies(to tab: Tab) -> Bool { tab.profileKind != .agentIsolated }

    func page(at address: String, isPrivate: Bool) -> Page? {
        Self.key(of: address).flatMap { (isPrivate ? privately : everyday)[$0] }
    }

    /// How many parts of the tab's page are hidden.
    func count(in tab: Tab) -> Int {
        Self.applies(to: tab) ? page(at: tab.url, isPrivate: tab.isPrivate)?.selectors.count ?? 0 : 0
    }

    /// Parts just hidden on a tab's page: kept for it, and hidden in every tab of its kind.
    func add(_ selectors: [String], unlocksScroll: Bool, in tab: Tab) {
        guard Self.applies(to: tab), let key = Self.key(of: tab.url), !selectors.isEmpty else { return }
        let isPrivate = tab.isPrivate
        var page = (isPrivate ? privately : everyday)[key] ?? Page(selectors: [], unlocksScroll: false, changed: Date())
        for selector in selectors where !page.selectors.contains(selector) { page.selectors.append(selector) }
        page.unlocksScroll = page.unlocksScroll || unlocksScroll
        page.changed = Date()
        if isPrivate { privately[key] = page } else { everyday[key] = page; save() }
        applyEverywhere(isPrivate: isPrivate)
    }

    /// Show Hidden Items: the tab's page shows all of itself again, wherever it's open.
    func showAll(in tab: Tab) {
        guard let key = Self.key(of: tab.url) else { return }
        if tab.isPrivate {
            guard privately.removeValue(forKey: key) != nil else { return }
        } else {
            guard everyday.removeValue(forKey: key) != nil else { return }
            save()
        }
        applyEverywhere(isPrivate: tab.isPrivate)
    }

    /// Clear Browsing Data and Forget This Site: the everyday pages whose host `matches`
    /// (all, when nil), or with `since`, those where something was hidden at that time or later.
    func forget(where matches: ((String) -> Bool)? = nil, since: Date? = nil) {
        let going = everyday.filter { key, page in
            (matches?(Site.host(of: key)) ?? true) && (since.map { page.changed >= $0 } ?? true)
        }
        guard !going.isEmpty else { return }
        for key in going.keys { everyday.removeValue(forKey: key) }
        save()
        applyEverywhere(isPrivate: false)
    }

    /// The last private window closed: what was hidden in private windows goes with them.
    func forgetPrivate() {
        guard !privately.isEmpty else { return }
        privately = [:]
        applyEverywhere(isPrivate: true)
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(everyday) else { return }
        try? data.write(to: file, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    // MARK: - Telling the pages

    /// What the pages of one site (`scheme://host[:port]`) are told as they start: the library, and the
    /// selectors of that site's pages, the page's own found by its address. Nil when nothing is hidden there.
    private func script(isPrivate: Bool, origin: String?) -> HiddenItemsScript? {
        guard let origin else { return nil }
        let pages = (isPrivate ? privately : everyday).filter { $0.key.hasPrefix(origin + "/") }
        guard !pages.isEmpty else { return nil }
        let table = pages.mapValues { ["s": $0.selectors, "u": $0.unlocksScroll] as [String: Any] }
        guard let data = try? JSONSerialization.data(withJSONObject: table, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return nil }
        // (The page's own frames are left alone: what is hidden is in the page.)
        let source = "(() => { if (window !== window.top) return;\n" + HiddenItemsScripts.library
            + "\nconst page = (\(json))[location.origin + location.pathname];"
            + "\n__winkHidden.set(page ? page.s : [], page ? page.u : false); })();"
        return HiddenItemsScript(source: source, pages: pages.keys.sorted())
    }

    private func applyEverywhere(isPrivate: Bool) {
        for tab in AppDelegate.shared?.allTabs ?? [] where tab.isPrivate == isPrivate { apply(to: tab) }
    }

    /// What is hidden changed, or the tab has a new browser (Tab.webViewDidCreateBrowser; the engine keeps
    /// the script per browser): it is told its page's site's, and the page open follows at once.
    func apply(to tab: Tab) {
        tell(tab, script(isPrivate: tab.isPrivate, origin: Self.origin(of: tab.url)), .changed)
    }

    /// A page is on its way to the tab (Tab, from the engine's OnBeforeBrowse): its browser is told that page's
    /// site's before it comes, and the page still open stays as it is until it goes.
    func prepare(_ tab: Tab, goingTo address: String) {
        tell(tab, script(isPrivate: tab.isPrivate, origin: Self.origin(of: address)), .leaving)
    }

    /// A page has come to the tab (Tab, from the engine's OnLoadStart): it hides what it should even if it came
    /// before its browser was told (a page from the cache can be that quick), or the way there was never said.
    func settle(_ tab: Tab, at address: String) {
        tell(tab, script(isPrivate: tab.isPrivate, origin: Self.origin(of: address)), .arrived)
    }

    private enum Moment { case changed, leaving, arrived }

    /// Gives the tab's browser the script wanted (or takes it away), one change at a time.
    private func tell(_ tab: Tab, _ wanted: HiddenItemsScript?, _ moment: Moment) {
        guard Self.applies(to: tab), let view = tab.webView else { return }
        // (Most pages: nothing hidden on their site, nor wanted or told before. Or on the way to a page of the same site.)
        if wanted == nil, tab.hiddenItemsWanted == nil, tab.hiddenItemsTold == nil { return }
        if moment == .leaving, tab.hiddenItemsWanted == wanted { return }
        tab.hiddenItemsWanted = wanted
        let earlier = tab.hiddenItemsWork
        tab.hiddenItemsWork = Task { [weak tab, weak view] in
            await earlier?.value
            guard let tab, let view, tab.webView === view, !tab.isClosing else { return }
            let wanted = tab.hiddenItemsWanted
            let told = tab.hiddenItemsTold?.view === view ? tab.hiddenItemsTold : nil
            let cdp = tab.cdp
            if told?.script == wanted {
                // Told that already. A page that has just come may have come before it was, and runs it now.
                if moment == .arrived, let wanted { _ = try? await cdp.evaluate(wanted.source, inWorld: Self.world, timeout: 5) }
                return
            }
            var identifier: String?
            if let wanted {
                _ = try? await cdp.send("Page.enable", timeout: 5)
                let answer = try? await cdp.send("Page.addScriptToEvaluateOnNewDocument",
                                                 ["source": wanted.source, "worldName": Self.world, "runImmediately": moment != .leaving],
                                                 timeout: 5)
                identifier = answer?["identifier"] as? String
            }
            // (The new one in before the old one goes: a page coming meanwhile has one or the other.)
            if let told {
                _ = try? await cdp.send("Page.removeScriptToEvaluateOnNewDocument", ["identifier": told.identifier], timeout: 5)
            }
            tab.hiddenItemsTold = nil
            if wanted == nil, moment == .changed {
                // Nothing hidden here any more: the page open shows all of itself.
                _ = try? await cdp.evaluate("globalThis.__winkHidden && __winkHidden.set([], false)", inWorld: Self.world, timeout: 5)
            }
            guard tab.webView === view, let wanted, let identifier else { return }
            tab.hiddenItemsTold = .init(view: view, script: wanted, identifier: identifier)
        }
    }

    /// Development (DebugDriver `state`): the everyday pages kept, with their selectors, and the private ones.
    var debugSummary: String {
        func list(_ pages: [String: Page]) -> String {
            pages.keys.sorted().map { key in
                let page = pages[key]!
                return "\(key)=\(page.selectors.joined(separator: "|"))\(page.unlocksScroll ? " +scroll" : "")"
            }.joined(separator: " ; ")
        }
        return "hidden-items everyday=[\(list(everyday))] private=[\(list(privately))]"
    }
}

/// A script of HiddenItems for one site's pages: its source, and the pages it has (development).
struct HiddenItemsScript: Equatable {
    let source: String
    let pages: [String]
}

/// What a tab's browser was last told by HiddenItems.
struct HiddenItemsTold {
    weak var view: WinkWebView?
    let script: HiddenItemsScript
    let identifier: String
}

/// The page side of Hide Distracting Items, in its own world of the page (HiddenItems.world):
/// `__winkHidden.set(selectors, unlocksScroll)` hides the page's parts with a style of Wink's (put
/// back if the page takes it out), `at(x, y)` finds what a click there would hide and where it is,
/// `hide(x, y)` hides it and says how it can be found again, `choosing(on)` shows a crosshair over
/// the page while the user picks. Points and boxes are fractions of the page's window.
enum HiddenItemsScripts {
    static let library = #"""
    (() => {
      if (globalThis.__winkHidden) return;
      const HIDE = '{display:none!important;visibility:hidden!important;pointer-events:none!important}';
      const UNLOCK = 'html{overflow-y:auto!important}body{overflow-x:clip!important;overflow-y:visible!important}';
      const CHOOSING = '*{cursor:crosshair!important}';
      let selectors = [], unlock = false, choosing = false, timer = 0, written = null;
      const needed = () => selectors.length > 0 || unlock || choosing;
      const text = () => selectors.map(s => s + HIDE).join('\n') + (unlock ? '\n' + UNLOCK : '') + (choosing ? '\n' + CHOOSING : '');
      // A sheet the document adopts, not a style element: a page's style policy (CSP) governs style elements, so
      // one would be refused on many a site, and the refusal reported to it, with the start of what was hidden;
      // it doesn't govern this. Its rules are in a layer, whose !important outranks the page's own unlayered ones.
      const sheet = new CSSStyleSheet();
      const adopted = () => document.adoptedStyleSheets.includes(sheet);
      const keep = () => { if (needed() && !adopted()) document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet]; };
      const put = () => {
        const css = needed() ? '@layer {\n' + text() + '\n}' : '';
        if (css !== written) { sheet.replaceSync(css); written = css; }
        if (needed()) {
          keep();
          // A page may set the document's sheets anew, without this one: it goes back.
          if (!timer) timer = setInterval(keep, 1000);
        } else {
          if (adopted()) document.adoptedStyleSheets = document.adoptedStyleSheets.filter(s => s !== sheet);
          clearInterval(timer);
          timer = 0;
        }
      };
      document.addEventListener('DOMContentLoaded', keep);
      addEventListener('load', keep);
      addEventListener('pageshow', keep);

      const valid = s => { try { document.querySelector(s); return typeof s === 'string' && s.length > 0; } catch (e) { return false; } };
      const only = (s, el) => { try { const all = document.querySelectorAll(s); return all.length === 1 && all[0] === el; } catch (e) { return false; } };
      const esc = s => CSS.escape(s);
      const covers = el => { const r = el.getBoundingClientRect(); return r.width >= innerWidth * 0.9 && r.height >= innerHeight * 0.9; };
      const position = el => getComputedStyle(el).position;

      // What a click at a point hides: a layer over the page (a banner, a dialog, a bar that stays) as a whole;
      // else the first thing of its own there (a picture, a frame) or block of some size, with the wrappers that
      // are about as big (a frame's box, an ad's label); never the page itself.
      const MEDIA = /^(iframe|img|video|embed|object|canvas|svg|picture|audio)$/;
      const itemAt = (x, y) => {
        // Only a web page's own parts: never the whole of a PDF, a picture or a text shown on its own.
        if (!/^(text\/html|application\/xhtml\+xml)$/.test(document.contentType)) return null;
        const root = document.documentElement, body = document.body;
        const chain = [];
        for (let el = document.elementFromPoint(x, y); el && el !== root && el !== body; el = el.parentElement) chain.push(el);
        if (!chain.length) return null;
        const scrolls = el => { const s = getComputedStyle(el); return /auto|scroll/.test(s.overflowY) && el.scrollHeight > el.clientHeight + innerHeight * 0.25; };
        let layer = null, page = chain.length;
        for (let i = 0; i < chain.length; i++) {
          const p = position(chain[i]);
          if (p !== 'fixed' && p !== 'sticky') continue;
          if (covers(chain[i]) && scrolls(chain[i])) { page = i; break; }  // the frame the page scrolls in: the page
          layer = chain[i];
        }
        if (layer) return layer;
        const viewport = innerWidth * innerHeight, whole = Math.max(root.scrollHeight, innerHeight);
        let item = null, size = 0, first = 0;
        for (let i = 0; i < page; i++) {
          const el = chain[i], r = el.getBoundingClientRect(), area = r.width * r.height;
          if (r.width >= innerWidth * 0.9 && r.height >= whole * 0.5) break;
          if (!item) {
            if (area > 0 && (MEDIA.test(el.localName) || area >= viewport * 0.01)) { item = el; size = first = area; }
            continue;
          }
          if (area > size * 1.5 || area > first * 3) break;
          item = el; size = area;
        }
        return item;
      };
      // Full-window dimmers that come with a dialog, beside it, with nothing to read in them.
      const dimmers = el => {
        if (position(el) !== 'fixed' || !el.parentElement) return [];
        return [...el.parentElement.children].filter(other => other !== el && !/^(script|style|link|template)$/.test(other.localName)
          && position(other) === 'fixed' && covers(other) && !(other.innerText || '').trim());
      };
      // The page can't scroll while it's taller than the window: once nothing covers the window any more (the
      // dialog that held it, and its dimmer, are gone), it may.
      const locked = () => {
        const tall = (document.scrollingElement || document.documentElement).scrollHeight > innerHeight + 2;
        const held = el => el && /hidden|clip/.test(getComputedStyle(el).overflowY);
        return tall && (held(document.documentElement) || held(document.body));
      };
      const covered = () => document.elementsFromPoint(innerWidth / 2, innerHeight / 2)
        .some(el => el !== document.documentElement && el !== document.body && position(el) === 'fixed' && covers(el));

      // How to find an element again when the page comes back: its id; its tag with a class or two, or an
      // attribute that names it, if that's all it fits; else that under its parent's, down from the nearest that
      // is alone in the page (the body at most), counted among its like only where its parent has more of them.
      const STATE = /^(is-|has-)|^(show|shown|open|opened|active|visible|in|fade|fade-in|animated|animate|enter|entered|enter-done|ready|loaded|closed|collapsed|expanded|focus|hover|selected|current)$/i;
      const NAMES = ['data-testid', 'data-test', 'data-qa', 'data-cy', 'aria-label', 'role', 'name'];
      const step = el => {
        const tag = esc(el.localName);
        if (el.id) { const s = '#' + esc(el.id); if (only(s, el)) return [s, true]; }
        const classes = [...el.classList].filter(c => c.length <= 60);
        const good = classes.filter(c => !STATE.test(c)).slice(0, 6);
        const tries = good.map(c => tag + '.' + esc(c));
        for (let i = 0; i < good.length; i++) for (let j = i + 1; j < good.length; j++) tries.push(tag + '.' + esc(good[i]) + '.' + esc(good[j]));
        if (classes.length) tries.push(tag + classes.map(c => '.' + esc(c)).join(''));
        for (const name of NAMES) { const value = el.getAttribute(name); if (value && value.length <= 80) tries.push(tag + '[' + name + '="' + esc(value) + '"]'); }
        tries.push(tag);
        for (const s of tries) if (only(s, el)) return [s, true];
        return [good.length ? tag + '.' + esc(good[0]) : tag, false];
      };
      const selectorFor = el => {
        const parts = [];
        for (let node = el; node && node !== document.documentElement; node = node.parentElement) {
          let [s, alone] = step(node);
          if (alone) { parts.unshift(s); break; }
          const parent = node.parentElement;
          if (parent && [...parent.children].some(other => other !== node && other.matches(s))) {
            s += ':nth-of-type(' + ([...parent.children].filter(other => other.localName === node.localName).indexOf(node) + 1) + ')';
          }
          parts.unshift(s);
          if (only(parts.join(' > '), el)) return parts.join(' > ');
        }
        const whole = parts.join(' > ');
        return only(whole, el) ? whole : null;
      };
      const name = el => el.localName + (el.id ? '#' + el.id : '') + [...el.classList].slice(0, 2).map(c => '.' + c).join('');
      const box = el => { const r = el.getBoundingClientRect(); return {x: r.left / innerWidth, y: r.top / innerHeight, w: r.width / innerWidth, h: r.height / innerHeight}; };

      const api = {
        set(list, open) { selectors = (list || []).filter(valid); unlock = !!open; put(); return selectors.length; },
        choosing(on) { choosing = !!on; put(); return choosing; },
        at(fx, fy) {
          const el = itemAt(fx * innerWidth, fy * innerHeight);
          return el ? Object.assign(box(el), {name: name(el)}) : null;
        },
        hide(fx, fy) {
          const el = itemAt(fx * innerWidth, fy * innerHeight);
          if (!el) return null;
          const shown = Object.assign(box(el), {name: name(el)});
          const list = [el, ...dimmers(el)].map(selectorFor).filter(s => s && valid(s));
          if (!list.length) return null;
          const fixed = position(el) === 'fixed';
          for (const s of list) if (!selectors.includes(s)) selectors.push(s);
          put();
          const held = fixed && locked() && !covered();
          if (held) { unlock = true; put(); }
          return Object.assign(shown, {selectors: list, unlock: held});
        },
        count() { return selectors.length; },
      };
      Object.defineProperty(globalThis, '__winkHidden', {value: Object.freeze(api)});
    })();
    """#
}
