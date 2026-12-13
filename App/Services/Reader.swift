import AppKit
import WinkEngine

/// Reader: a page's article alone, in a quiet page of Wink's own shown over
/// the page, which stays as it was underneath (View › Show Reader, ⌥⌘R, and
/// the button at the end of the address bar).
///
/// The article is read on the Mac, in Wink's own script world of the page:
/// the page's scripts can't see that script or change what it finds. It is
/// rebuilt there from nothing, element by element, keeping only words, their
/// structure, pictures and links (http, https, mailto), so nothing of the
/// page's own runs in Reader; and Reader's page allows no script at all.
@MainActor
enum ReaderScripts {
    /// Whether the page reads as an article: enough long paragraphs, in sight,
    /// and not in a menu, a sidebar or the comments.
    static let readerable = #"""
    (() => {
      const doc = document;
      if (!doc.body) return false;
      const unlikely = /-ad-|^ad-|\bads?\b|advert|banner|breadcrumb|combx|comment|community|consent|cookie|cover-wrap|disqus|extra|footer|gdpr|header|legends|menu|modal|newsletter|outbrain|pager|pagination|popup|promo|related|remark|replies|rss|share|sharing|shoutbox|sidebar|skyscraper|social|sponsor|subscribe|supplemental|taboola|toolbar|widget/i;
      const maybe = /and|article|body|column|content|main|shadow|story|entry|post|text|blog/i;
      const nodes = new Set(doc.querySelectorAll('p, pre, article'));
      for (const br of doc.querySelectorAll('div > br')) nodes.add(br.parentElement);
      let score = 0;
      for (const node of nodes) {
        const match = (node.getAttribute('class') || '') + ' ' + (node.id || '');
        if (unlikely.test(match) && !maybe.test(match)) continue;
        if (node.closest('li, nav, aside, footer, [role=navigation], [role=complementary]')) continue;
        const length = (node.textContent || '').trim().length;
        if (length < 140) continue;
        if (node.checkVisibility ? !node.checkVisibility() : node.getClientRects().length === 0) continue;
        score += Math.sqrt(length - 140);
        if (score > 20) return true;
      }
      return false;
    })()
    """#

    /// The start of `extract`, which Listen to Page shares: finds the article in the page (`top`, the box with the
    /// most to read, and `parts`, it and its neighbours that read like it) and what in it is no part of it (`junk`).
    /// What follows it ends the function it starts.
    static let findArticle = #"""
    (() => {
      const doc = document, body = doc.body;
      if (!body) return { ok: false };
      const UNLIKELY = /-ad-|^ad-|\bads?\b|advert|banner|breadcrumb|combx|comment|community|consent|cookie|cover-wrap|disqus|extra|footer|gdpr|header|legends|menu|modal|newsletter|outbrain|pager|pagination|popup|promo|related|remark|replies|rss|share|sharing|shoutbox|sidebar|skyscraper|social|sponsor|subscribe|supplemental|taboola|toolbar|widget/i;
      const MAYBE = /and|article|body|column|content|main|shadow|story|entry|post|text|blog/i;
      const POSITIVE = /article|body|content|entry|hentry|h-entry|main|page|post|text|blog|story|prose/i;
      const NEGATIVE = /-ad-|hidden|^hid$| hid$| hid |^hid |banner|combx|comment|com-|contact|footer|gdpr|masthead|media|meta|outbrain|promo|related|scroll|share|shoutbox|sidebar|skyscraper|sponsor|shopping|tags|widget|subscribe|newsletter/i;
      const BYLINE = /byline|author|dateline|writtenby|p-author/i;
      const NOT_CONTENT = new Set(['navigation', 'complementary', 'banner', 'contentinfo', 'dialog', 'alertdialog', 'menu', 'menubar', 'search', 'form', 'toolbar']);
      const DROP = new Set(['script', 'style', 'noscript', 'template', 'iframe', 'frame', 'frameset', 'object', 'embed', 'applet', 'canvas', 'svg', 'math', 'form', 'input', 'button', 'select', 'textarea', 'option', 'optgroup', 'datalist', 'output', 'progress', 'meter', 'label', 'fieldset', 'legend', 'nav', 'aside', 'footer', 'dialog', 'link', 'meta', 'base', 'head', 'title', 'audio', 'video', 'source', 'track', 'map', 'area', 'menu', 'slot']);
      const BLOCKS = 'p, div, pre, ul, ol, dl, table, blockquote, h1, h2, h3, h4, h5, h6, section, article, figure, header, footer, aside, nav, form, hr, main';
      const TAG = { div: 5, article: 10, main: 10, section: 2, pre: 3, td: 3, blockquote: 3, address: -3, ol: -3, ul: -3, dl: -3, dd: -3, dt: -3, li: -3, form: -3, h1: -5, h2: -5, h3: -5, h4: -5, h5: -5, h6: -5, th: -5 };
      const plain = (value) => (value || '').replace(/\s+/g, ' ').trim();
      const classOf = (node) => node.getAttribute('class') || '';
      const names = (node) => classOf(node) + ' ' + (node.id || '');
      const visible = (node) => !node.hidden && node.getAttribute('aria-hidden') !== 'true'
        && (node.checkVisibility ? node.checkVisibility({ checkVisibilityCSS: true }) : node.getClientRects().length > 0);
      const lengths = new Map();
      const textLength = (node) => {
        let value = lengths.get(node);
        if (value === undefined) { value = plain(node.textContent).length; lengths.set(node, value); }
        return value;
      };
      const linkDensity = (node) => {
        const length = textLength(node);
        if (!length) return 0;
        let links = 0;
        for (const a of node.querySelectorAll('a')) links += textLength(a);
        return Math.min(1, links / length);
      };
      const bodyLength = textLength(body);

      // Not the article: a menu, a sidebar, comments, a banner, what can't be seen
      // (unless it holds most of the page's words).
      const unlikely = (node) => {
        const name = node.localName;
        if (name === 'body' || name === 'html' || name === 'main' || name === 'article') return false;
        if (DROP.has(name)) return true;
        if (name === 'header' && !node.querySelector('article, main')) return true;
        const role = node.getAttribute('role');
        if (role && NOT_CONTENT.has(role)) return true;
        if (node.hidden || node.getAttribute('aria-hidden') === 'true') return true;
        const match = names(node);
        return UNLIKELY.test(match) && !MAYBE.test(match) && textLength(node) < bodyLength * 0.5;
      };
      const outside = new Map();
      const excluded = (node) => {
        const path = [];
        let verdict = false;
        for (let at = node; at && at !== body && at !== doc.documentElement; at = at.parentElement) {
          if (outside.has(at)) { verdict = outside.get(at); break; }
          path.push(at);
          if (unlikely(at)) { verdict = true; break; }
        }
        for (const item of path) outside.set(item, verdict);
        return verdict;
      };

      // Paragraphs score their containers: the container with the most to read is the article.
      const scores = new Map();
      const weight = (node) => {
        let value = TAG[node.localName] || 0;
        const cls = classOf(node), id = node.id || '';
        if (cls) { if (NEGATIVE.test(cls)) value -= 25; if (POSITIVE.test(cls)) value += 25; }
        if (id) { if (NEGATIVE.test(id)) value -= 25; if (POSITIVE.test(id)) value += 25; }
        return value;
      };
      const paragraphs = [...doc.querySelectorAll('p, pre, td, h2, h3, h4, h5, h6')];
      for (const box of doc.querySelectorAll('div, section')) if (!box.querySelector(BLOCKS)) paragraphs.push(box);
      for (const node of paragraphs) {
        const length = textLength(node);
        if (length < 25 || excluded(node) || !visible(node)) continue;
        const score = 1 + (node.textContent.split(/[,，、،]/).length - 1) + Math.min(Math.floor(length / 100), 3);
        let level = 0;
        for (let at = node.parentElement; at && at !== doc.documentElement && level < 5; at = at.parentElement, level++) {
          if (!scores.has(at)) scores.set(at, weight(at));
          scores.set(at, scores.get(at) + score / (level === 0 ? 1 : level === 1 ? 2 : level * 3));
        }
      }
      const final = (node) => (scores.get(node) || 0) * (1 - linkDensity(node));
      const ranked = [...scores.keys()].map((node) => [node, final(node)]).sort((a, b) => b[1] - a[1]);
      let top = ranked.length ? ranked[0][0] : null;
      if (top && top !== body) {
        // Several containers nearly as good, in one bigger one: that one.
        const best = ranked[0][1];
        const close = ranked.slice(1, 6).filter(([, value]) => best > 0 && value / best >= 0.75).map(([node]) => node);
        if (close.length >= 3) {
          for (let at = top.parentElement; at && at !== body; at = at.parentElement) {
            if (close.filter((node) => at.contains(node)).length >= 3) { top = at; break; }
          }
        }
        // A score going up on the way to the page's body: more of the article is there.
        let last = scores.get(top) || 0;
        for (let at = top.parentElement; at && at !== body; at = at.parentElement) {
          if (!scores.has(at)) continue;
          const value = scores.get(at);
          if (value < last / 3) break;
          if (value > last) { top = at; break; }
          last = value;
        }
        while (top.parentElement && top.parentElement !== body && top.parentElement.children.length === 1) top = top.parentElement;
      }
      if (!top || textLength(top) < 200) {
        top = [...doc.querySelectorAll('article, main, [role=main]')].sort((a, b) => textLength(b) - textLength(a))[0] || body;
      }

      // What goes with it: its neighbours that read like it.
      const parts = [];
      const parent = top.parentElement;
      if (top !== body && parent) {
        const topScore = final(top), threshold = Math.max(10, topScore * 0.2);
        for (const sibling of parent.children) {
          if (sibling === top) { parts.push(sibling); continue; }
          if (excluded(sibling) || !visible(sibling)) continue;
          const bonus = classOf(sibling) && classOf(sibling) === classOf(top) ? topScore * 0.2 : 0;
          if (final(sibling) + bonus >= threshold) { parts.push(sibling); continue; }
          if (sibling.localName === 'p') {
            const length = textLength(sibling), density = linkDensity(sibling);
            if ((length > 80 && density < 0.25) || (length > 0 && length <= 80 && density === 0 && /\.( |$)/.test(sibling.textContent))) parts.push(sibling);
          }
        }
      } else {
        parts.push(top);
      }

      // Inside the article: what is no part of it (a share box, a list of other stories, what can't be seen).
      const junk = (node) => {
        const name = node.localName;
        if (DROP.has(name) || !visible(node)) return true;
        const role = node.getAttribute('role');
        if (role && NOT_CONTENT.has(role)) return true;
        if (name === 'header' && textLength(node) < 400 && !node.querySelector('p')) return true;
        const match = names(node);
        if (match.trim() && UNLIKELY.test(match) && (textLength(node) < 200 || linkDensity(node) > 0.5)) return true;
        if (BYLINE.test(match) && textLength(node) < 120 && !node.querySelector('p, h2, h3, h4, img, picture, figure')) return true;
        if ((name === 'div' || name === 'section' || name === 'ul' || name === 'ol' || name === 'table') && textLength(node) < 500 && linkDensity(node) > 0.5) return true;
        return false;
      };
    """#

    /// The article: its words and pictures rebuilt in a document of their own
    /// (one that runs nothing and loads nothing), with its title, author, site,
    /// date, language and length. `ok` is false for a page with too little to read.
    static let extract = findArticle + #"""

      // The article rebuilt in a document that runs nothing and loads nothing.
      const out = doc.implementation.createHTMLDocument('');
      const root = out.createElement('div');
      const KEEP = new Set(['p', 'h2', 'h3', 'h4', 'h5', 'h6', 'ul', 'ol', 'li', 'dl', 'dt', 'dd', 'blockquote', 'pre', 'code', 'figure', 'figcaption', 'table', 'caption', 'thead', 'tbody', 'tfoot', 'tr', 'th', 'td', 'hr', 'br', 'b', 'strong', 'i', 'em', 'u', 's', 'del', 'ins', 'sub', 'sup', 'mark', 'small', 'abbr', 'cite', 'q', 'kbd', 'var', 'samp', 'time', 'dfn', 'bdi', 'wbr', 'ruby', 'rt', 'rp']);
      const ATTRIBUTES = { td: ['colspan', 'rowspan'], th: ['colspan', 'rowspan', 'scope'], ol: ['start', 'reversed', 'type'], li: ['value'], time: ['datetime'], abbr: ['title'], dfn: ['title'] };
      const BOXES = new Set(['div', 'section', 'article', 'main', 'header', 'hgroup', 'center', 'details', 'summary']);
      const absolute = (value) => { if (!value) return ''; try { return new URL(value.trim(), doc.baseURI).href; } catch (error) { return ''; } };
      const linkFor = (node) => { const href = absolute(node.getAttribute('href')); return /^(https?|mailto):/i.test(href) ? href : ''; };
      const tiny = (img) => {  // an icon, a dot that counts visits: by its size on the page
        const width = img.width || img.naturalWidth || parseInt(img.getAttribute('width'), 10) || 0;
        const height = img.height || img.naturalHeight || parseInt(img.getAttribute('height'), 10) || 0;
        return (width > 0 && width < 48) || (height > 0 && height < 48);
      };
      const pictureFor = (img) => {
        let widest = '', widestSize = 0;
        for (const entry of (img.getAttribute('srcset') || img.getAttribute('data-srcset') || '').split(/,\s+/)) {
          const [address, size] = entry.trim().split(/\s+/);
          const value = parseFloat(size) || 1;
          if (address && value >= widestSize) { widest = address; widestSize = value; }
        }
        const lazy = ['data-src', 'data-original', 'data-lazy-src', 'data-url', 'data-hi-res-src', 'data-full-src'].map((name) => img.getAttribute(name));
        let fallback = '';
        for (const value of [...lazy, img.currentSrc, widest, img.getAttribute('src')]) {
          const address = absolute(value || '');
          if (/^https?:/i.test(address)) return address;
          if (!fallback && /^data:image\/(png|jpe?g|gif|webp|avif);base64,/i.test(address) && address.length > 400) fallback = address;
        }
        return fallback;
      };
      let images = 0, size = 0;
      const LIMIT = 4000000;  // bytes of Reader's page, near enough: an article, not a library
      const bytes = (text) => text.length + (text.match(/[^\x00-\x7f]/g) || []).length * 2;
      const addPicture = (img, into) => {
        if (images >= 120 || tiny(img)) return;
        const address = pictureFor(img);
        if (!address || size + address.length > LIMIT) return;
        const picture = out.createElement('img');
        picture.setAttribute('src', address);
        const alt = plain(img.getAttribute('alt'));
        if (alt) picture.setAttribute('alt', alt);
        // (Its shape, so the words don't jump as it comes.)
        const width = parseInt(img.getAttribute('width'), 10), height = parseInt(img.getAttribute('height'), 10);
        if (width > 0 && height > 0) { picture.setAttribute('width', String(width)); picture.setAttribute('height', String(height)); }
        into.append(picture);
        images++;
        size += address.length + bytes(alt) + 40;
      };
      const copy = (from, into) => {
        for (const child of from.childNodes) {
          if (size > LIMIT) return;
          if (child.nodeType === 3) { size += bytes(child.data); into.append(out.createTextNode(child.data)); continue; }
          if (child.nodeType !== 1) continue;
          const name = child.localName;
          if (junk(child)) continue;
          if (name === 'img') { addPicture(child, into); continue; }
          if (name === 'picture') { const img = child.querySelector('img'); if (img) addPicture(img, into); continue; }
          if (name === 'a') {
            const href = linkFor(child);
            if (!href) { copy(child, into); continue; }
            const link = out.createElement('a');
            link.setAttribute('href', href);
            copy(child, link);
            if (link.textContent.trim() || link.querySelector('img')) { into.append(link); size += href.length + 15; }
            continue;
          }
          if (name === 'h1') {
            const heading = out.createElement('h2');
            copy(child, heading);
            if (heading.textContent.trim()) into.append(heading);
            continue;
          }
          if (!KEEP.has(name)) {
            // A box of words with nothing block-like in it reads as a paragraph; any other box gives what it holds.
            if (BOXES.has(name) && !child.querySelector(BLOCKS + ', img, picture') && textLength(child) > 0) {
              const paragraph = out.createElement('p');
              copy(child, paragraph);
              if (paragraph.textContent.trim()) into.append(paragraph);
            } else {
              copy(child, into);
            }
            continue;
          }
          const element = out.createElement(name);
          for (const attribute of ATTRIBUTES[name] || []) {
            const value = child.getAttribute(attribute);
            if (value) element.setAttribute(attribute, value);
          }
          copy(child, element);
          if (!element.textContent.trim() && !element.querySelector('img') && !['br', 'hr', 'td', 'th', 'wbr'].includes(name)) continue;
          into.append(element);
          size += name.length * 2 + 5;
        }
      };
      for (const part of parts) {
        if (part.localName === 'p' || part.localName === 'pre' || part.localName === 'blockquote') {
          const holder = out.createElement('div');
          holder.append(out.createElement(part.localName));
          copy(part, holder.firstChild);
          if (holder.textContent.trim() || holder.querySelector('img')) root.append(holder.firstChild);
        } else {
          copy(part, root);
        }
      }

      // Its title, author, site and date.
      const meta = (...keys) => {
        for (const key of keys) {
          for (const element of doc.querySelectorAll('meta[property="' + key + '"], meta[name="' + key + '"], meta[itemprop="' + key + '"]')) {
            const value = plain(element.getAttribute('content'));
            if (value) return value;
          }
        }
        return '';
      };
      const host = location.hostname.replace(/^www\./, '');
      const site = meta('og:site_name', 'application-name') || host;
      let title = meta('og:title', 'twitter:title', 'dc.title', 'DC.title');
      const heading = top.querySelector('h1') || [...doc.querySelectorAll('h1')].find(visible);
      if (!title && heading) title = plain(heading.textContent);
      if (!title) title = plain(doc.title);
      for (const separator of [' | ', ' – ', ' — ', ' - ', ' · ', ' :: ']) {
        const at = title.lastIndexOf(separator);
        if (at <= 0) continue;
        const tail = title.slice(at + separator.length).trim().toLowerCase();
        if (tail && (tail === site.toLowerCase() || tail === host.toLowerCase())) { title = title.slice(0, at).trim(); break; }
      }
      let byline = meta('author', 'article:author', 'dc.creator', 'DC.creator', 'parsely-author', 'sailthru.author', 'byl');
      if (/^https?:/i.test(byline)) byline = '';
      if (!byline) {
        const found = top.querySelector('[rel~="author"], [itemprop~="author"] [itemprop~="name"], [itemprop~="author"], .byline, .author, [class*="byline"]')
          || doc.querySelector('[rel~="author"], [itemprop~="author"], .byline');
        if (found && visible(found)) byline = plain(found.textContent);
      }
      byline = byline.replace(/^by[:\s]+/i, '');
      if (byline.length > 100) byline = '';
      let published = meta('article:published_time', 'datePublished', 'date', 'pubdate', 'publishdate', 'dc.date', 'DC.date', 'parsely-pub-date', 'sailthru.date');
      if (!published) {
        const time = top.querySelector('time[datetime]') || doc.querySelector('time[datetime]');
        if (time) published = plain(time.getAttribute('datetime'));
      }

      // The title once: not again as the article's first heading.
      const first = root.querySelector('h2');
      if (first && plain(first.textContent).toLowerCase() === title.toLowerCase() && !first.previousElementSibling?.matches('p, ul, ol, pre, blockquote, table')) first.remove();

      const words = root.textContent || '';
      const CJK = /[぀-ヿ㐀-䶿一-鿿가-힯]/g;
      const cjk = (words.match(CJK) || []).length;
      const count = (words.replace(CJK, ' ').match(/\S+/g) || []).length;
      const lang = plain(doc.documentElement.getAttribute('lang'));
      const dir = (doc.documentElement.getAttribute('dir') || getComputedStyle(body).direction || '').toLowerCase() === 'rtl' ? 'rtl' : 'ltr';
      return { ok: plain(words).length >= 200, title, byline, site, published, lang, dir, html: root.innerHTML, words: count, cjk };
    })()
    """#
}

/// What Reader shows of a page: its article as `ReaderScripts.extract` found it.
struct ReaderArticle: Equatable {
    let title: String
    let byline: String
    let site: String
    let published: String
    let lang: String
    let dir: String
    let html: String
    let words: Int
    /// Characters of Chinese, Japanese or Korean, which are read by the character.
    let cjk: Int

    init?(_ value: Any?) {
        guard let object = value as? [String: Any], object["ok"] as? Bool == true,
              let html = object["html"] as? String, !html.isEmpty else { return nil }
        func text(_ key: String) -> String { (object[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        title = text("title")
        byline = text("byline")
        site = text("site")
        published = text("published")
        lang = text("lang")
        dir = text("dir") == "rtl" ? "rtl" : "ltr"
        self.html = html
        words = (object["words"] as? NSNumber)?.intValue ?? 0
        cjk = (object["cjk"] as? NSNumber)?.intValue ?? 0
    }

    /// Minutes to read it, at an unhurried pace.
    var minutes: Int { max(1, Int((Double(words) / 230 + Double(cjk) / 500).rounded())) }
}

/// Reader's own page for an article: Wink's type and paper, light or dark
/// with the Mac, and a policy that lets nothing run in it.
enum ReaderDocument {
    /// Bytes of the article Reader's page holds at most.
    static let budget = 6_000_000

    /// What Reader's page may do: show its words in its own style and the
    /// article's pictures, and nothing else. No script runs in it, it sends
    /// nothing anywhere, and nothing points its links elsewhere. (Sent with the
    /// page, and written in it too.)
    static let policy = "default-src 'none'; img-src http: https: data:; style-src 'unsafe-inline'; "
        + "base-uri 'none'; form-action 'none'; frame-ancestors 'none'"

    static func html(_ article: ReaderArticle, zoom: Int = 100) -> String {
        var content = article.html
        if content.utf8.count > budget {
            // Cut where a tag starts (a whole character too): what is cut away is only the end.
            let utf8 = content.utf8
            var cut = utf8.index(utf8.startIndex, offsetBy: budget)
            while cut > utf8.startIndex, utf8[cut] != UInt8(ascii: "<") { cut = utf8.index(before: cut) }
            content = String(decoding: utf8[..<cut], as: UTF8.self)
        }
        var details: [String] = []
        if !article.byline.isEmpty { details.append("By " + article.byline) }
        if let date = date(article.published) { details.append(date) }
        details.append("\(article.minutes) min read")
        let lang = article.lang.isEmpty ? "" : " lang=\"\(escape(article.lang))\""
        return """
        <!doctype html>
        <html\(lang) dir="\(article.dir)"\(zoom == 100 ? "" : " style=\"zoom: \(ReaderZoom.css(zoom))\"")>
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(policy)">
        <meta name="color-scheme" content="light dark">
        <title>\(escape(article.title))</title>
        <style>\(style)</style>
        </head>
        <body>
        <article>
        <header>
        <p class="site">\(escape(article.site))</p>
        <h1>\(escape(article.title))</h1>
        <p class="details">\(details.map(escape).joined(separator: "<span class=\"dot\"> · </span>"))</p>
        </header>
        <div class="content">
        \(content)
        </div>
        </article>
        </body>
        </html>
        """
    }

    /// A page's date as the Mac writes dates ("4 December 2026"), or nil for
    /// one that isn't written the standard way.
    static func date(_ text: String) -> String? {
        guard !text.isEmpty else { return nil }
        let reader = ISO8601DateFormatter()
        let writer = DateFormatter()
        writer.dateStyle = .long
        writer.timeStyle = .none
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime], [.withFullDate]] {
            reader.formatOptions = options
            guard let date = reader.date(from: text) else { continue }
            // (A day with no time is that day wherever the reader is.)
            if options == [.withFullDate] { writer.timeZone = TimeZone(identifier: "UTC") }
            return writer.string(from: date)
        }
        return nil
    }

    static func escape(_ text: String) -> String {
        var escaped = ""
        for character in text {
            switch character {
            case "&": escaped += "&amp;"
            case "<": escaped += "&lt;"
            case ">": escaped += "&gt;"
            case "\"": escaped += "&quot;"
            case "'": escaped += "&#39;"
            default: escaped.append(character)
            }
        }
        return escaped
    }

    static let style = """
    :root { color-scheme: light dark; --paper: #fbf8f3; --ink: #211e1b; --muted: #77706a; --rule: #e6ded3; --accent: #d4664a; --wash: rgba(252, 154, 124, .26); }
    @media (prefers-color-scheme: dark) { :root { --paper: #1c1a18; --ink: #ebe6df; --muted: #a39a90; --rule: #39332d; --accent: #fc9a7c; --wash: rgba(252, 154, 124, .28); } }
    html { background: var(--paper); }
    body { margin: 0; color: var(--ink); font: 20px/1.62 ui-serif, "New York", "Iowan Old Style", Georgia, serif; -webkit-font-smoothing: antialiased; text-rendering: optimizeLegibility; font-kerning: normal; }
    article { max-width: 35em; margin: 0 auto; padding: 72px 32px 112px; overflow-wrap: break-word; hyphens: auto; }
    header { margin-bottom: 2.4em; }
    .site { margin: 0 0 1.1em; font: 600 12px/1.4 -apple-system, system-ui, sans-serif; letter-spacing: .14em; text-transform: uppercase; color: var(--accent); }
    h1 { margin: 0; font-size: 2.1em; line-height: 1.12; letter-spacing: -.012em; text-wrap: balance; hyphens: manual; }
    .details { margin: 1.1em 0 0; font: 14px/1.5 -apple-system, system-ui, sans-serif; color: var(--muted); }
    .dot { color: var(--accent); }
    .content > :first-child { margin-top: 0; }
    h2, h3, h4, h5, h6 { line-height: 1.25; margin: 1.9em 0 .5em; text-wrap: balance; hyphens: manual; }
    h2 { font-size: 1.36em; } h3 { font-size: 1.16em; } h4, h5, h6 { font-size: 1em; }
    p, ul, ol, dl, blockquote, pre, table { margin: 0 0 1.1em; }
    li { margin: .3em 0; }
    a { color: inherit; text-decoration: underline; text-decoration-color: var(--accent); text-decoration-thickness: .07em; text-underline-offset: .18em; }
    a:hover { color: var(--accent); }
    img { display: block; max-width: 100%; height: auto; margin: 1.7em auto; border-radius: 6px; }
    figure { margin: 1.9em 0; }
    figure img { margin: 0 auto; }
    figcaption { margin-top: .75em; font: 14px/1.45 -apple-system, system-ui, sans-serif; color: var(--muted); text-align: center; }
    blockquote { margin-left: 0; padding-left: 1.1em; border-left: 3px solid var(--accent); font-style: italic; }
    pre, code, kbd, samp { font-family: ui-monospace, "SF Mono", Menlo, monospace; font-size: .82em; }
    pre { padding: 1em 1.2em; overflow-x: auto; line-height: 1.5; border-radius: 8px; background: color-mix(in srgb, var(--ink) 5%, transparent); }
    :not(pre) > code { padding: .1em .3em; border-radius: 4px; background: color-mix(in srgb, var(--ink) 7%, transparent); }
    hr { width: 30%; height: 1px; margin: 2.4em auto; border: 0; background: var(--rule); }
    table { display: block; overflow-x: auto; border-collapse: collapse; font-size: .84em; }
    th, td { padding: .45em .7em; border-bottom: 1px solid var(--rule); text-align: start; vertical-align: top; }
    mark, ::selection { background: var(--wash); color: inherit; }
    """
}

/// Reader's own zoom, the same for every article and kept after a quit, as
/// Safari's and Firefox's readers keep theirs. It is a CSS zoom on Reader's
/// page, written into the page as it opens (so it never shows at 100% first)
/// and changed in place after: Chromium's zoom, kept per host, never sees
/// Reader's one-off addresses, which would each be kept for good.
enum ReaderZoom {
    /// Chromium's own steps, so Reader zooms as pages do.
    static let steps = [25, 33, 50, 67, 75, 80, 90, 100, 110, 125, 150, 175, 200, 250, 300, 400, 500]

    /// The zoom a step goes to from `percent`, or nil where it can't go.
    static func after(_ percent: Int, _ step: BrowserWindowController.ZoomStep) -> Int? {
        switch step {
        case .zoomIn: return steps.first { $0 > percent }
        case .zoomOut: return steps.last { $0 < percent }
        case .actualSize: return percent == 100 ? nil : 100
        }
    }

    static func css(_ percent: Int) -> String { String(format: "%.2f", Double(percent) / 100) }
}

/// Reader on screen for one tab: its own view, over the tab's page, which
/// keeps its page. A link followed in it goes to the tab (or a new tab), and
/// what it is right-clicked for is the tab's, as for its page.
@MainActor
final class ReaderPage: NSObject, WinkWebViewDelegate {
    let view: WinkWebView
    let article: ReaderArticle
    /// The page the article is from: Reader closes when its tab goes elsewhere.
    let sourceURL: String
    /// Reader's page, as written (a hidden test copy writes it down).
    let document: String
    /// Reader takes the keys once its page is up (they were in the page).
    var wantsKeys = false
    /// Reader's zoom on this page (ReaderZoom), as last asked for.
    private(set) var zoom: Int
    /// The zoom its page was written with, and whether the page is up yet.
    private let writtenZoom: Int
    private var pageIsUp = false
    private weak var tab: Tab?

    init(article: ReaderArticle, sourceURL: String, tab: Tab, frame: NSRect) {
        self.article = article
        self.sourceURL = sourceURL
        self.tab = tab
        zoom = WinkSettings.shared.readerZoom
        writtenZoom = zoom
        document = ReaderDocument.html(article, zoom: zoom)
        // A page of Wink's own, from memory, at an address of its own: a secure
        // one, so Chromium asks before it reaches this Mac or the local network
        // (see requestPermissions), and one no web page can link to.
        // It keeps that page: a link followed in it is the tab's to open.
        let address = "wink-reader://" + UUID().uuidString.lowercased() + "/"
        view = WinkWebView(frame: frame, profile: tab.profile, ownPage: document, atAddress: address,
                           policy: ReaderDocument.policy)
        super.init()
        view.isPrivateBrowsing = tab.isPrivate
        view.isAudioMuted = true  // (nothing in it makes sound)
        view.delegate = self
    }

    /// Reader goes: at once from sight, its view a moment later. (Its tab
    /// moves the keys out of it first, see Tab.closeReader.)
    func close() {
        view.isHidden = true
        view.delegate = nil
        view.devToolsResultHandler = nil
        for waiting in answers.values { waiting.resume(throwing: CDPError(message: "Reader closed.")) }
        answers.removeAll()
        view.closeBrowserForce(true)
        let closing = view
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { closing.removeFromSuperview() }
    }

    // MARK: The page and its links

    func webView(_ webView: WinkWebView, didChangeLoading isLoading: Bool, canGoBack: Bool, canGoForward: Bool) {
        guard !isLoading, !pageIsUp else { return }
        pageIsUp = true
        if zoom != writtenZoom { applyZoom() }  // (zoomed while the page was still on its way)
    }

    /// Zooms Reader's page in place, through DevTools: nothing runs in the page itself.
    func setZoom(_ percent: Int) {
        guard percent != zoom else { return }
        zoom = percent
        if pageIsUp { applyZoom() }
    }

    private func applyZoom() {
        let value = ReaderZoom.css(zoom)
        Task { @MainActor in _ = try? await evaluate("document.documentElement.style.zoom = '\(value)'; 1", timeout: 5) }
    }

    func webViewDidCreateBrowser(_ webView: WinkWebView) {
        guard let tab, tab.reader === self else { return }
        tab.host?.tabReaderIsReady(tab)
    }

    func webView(_ webView: WinkWebView, openURL url: String, disposition: WinkOpenDisposition) {
        guard let tab, tab.reader === self else { return }
        tab.host?.tab(tab, readerOpens: url, disposition: disposition)
    }

    func webView(_ webView: WinkWebView, createWebViewForPopupWithURL url: String,
                 disposition: WinkOpenDisposition, userGesture: Bool) -> WinkWebView? {
        // (Nothing in Reader opens a window by itself: no script runs in it.)
        if userGesture, let tab, tab.reader === self {
            tab.host?.tab(tab, readerOpens: url, disposition: disposition == .currentTab ? .foregroundTab : disposition)
        }
        return nil
    }

    func webView(_ webView: WinkWebView, takesAppLink link: String, origin: WinkAppLinkOrigin) -> Bool {
        // Another app's link (mailto:) goes the way the page's own would; Reader stays as it is either way.
        guard let tab, let host = tab.host, !tab.isClosing, !DebugDriver.isAgentHeadless,
              host.tab(tab, canOpenInAnotherApp: link) else { return true }
        let asker = tab.url
        DispatchQueue.main.async { [weak tab] in
            guard let tab, !tab.isClosing else { return }
            tab.host?.tab(tab, openInAnotherApp: link, origin: origin, askedBy: asker)
        }
        return true
    }

    func webView(_ webView: WinkWebView, perform action: WinkContextAction, info: WinkContextMenuInfo) {
        guard let tab else { return }
        info.pageURL = sourceURL  // (the page is the article's, not Reader's own)
        tab.host?.tab(tab, contextAction: action, info: info)
    }

    func webView(_ webView: WinkWebView, didFindMatches count: Int, activeMatch: Int, finalUpdate: Bool) {
        guard let tab, tab.reader === self else { return }
        tab.findMatches = count
        tab.findActiveMatch = activeMatch
    }

    func webView(_ webView: WinkWebView, destinationForDownload download: WinkDownloadInfo,
                 completion: @escaping (String?) -> Void) {
        DownloadManager.shared.destination(for: download, from: webView, mayAsk: true, answer: completion)
    }

    /// What Reader's page asked to be let do (a hidden test copy looks).
    private(set) var asked: WinkPermissionKinds = []

    func webView(_ webView: WinkWebView, requestPermissions kinds: WinkPermissionKinds, origin: String,
                 decision: @escaping (Bool) -> Void) {
        asked.formUnion(kinds)
        // Chromium asks before Reader's page reaches this Mac or the local
        // network, as it would for any page from out on the web. A page served
        // from this Mac reaches both without asking, so its Reader may too, for
        // its pictures; a page from anywhere else gets no way in through Reader.
        // (A page from the local network itself, by a name of its own, can't be
        // told apart from one out on the web here: its pictures stay out.)
        decision(kinds == .localNetwork && Site.isLocalDevelopment(Site.host(of: sourceURL)))
    }

    func webView(_ webView: WinkWebView, authChallenge challenge: WinkAuthChallenge,
                 completion: @escaping (String?, String?) -> Void) {
        completion(nil, nil)  // (a picture behind a password stays out)
    }

    func webView(_ webView: WinkWebView, renderProcessDidTerminateWithStatus status: Int) {
        // Reader's page is gone: the page shows again, as it was.
        guard let tab, tab.reader === self else { return }
        tab.closeReader()
    }

    func webViewDidClose(_ webView: WinkWebView) {
        webView.removeFromSuperview()
    }

    // MARK: Asking Reader's page (a hidden test copy looks at what it shows)

    private var nextQuestion = 1
    private var answers: [Int: CheckedContinuation<Any?, Error>] = [:]

    func evaluate(_ expression: String, timeout: TimeInterval = 10) async throws -> Any? {
        let id = nextQuestion
        nextQuestion += 1
        let message: [String: Any] = ["id": id, "method": "Runtime.evaluate",
                                      "params": ["expression": expression, "returnByValue": true, "awaitPromise": true]]
        let data = try JSONSerialization.data(withJSONObject: message)
        view.devToolsResultHandler = { [weak self] id, success, result in
            self?.answer(id, success: success, result: result)
        }
        return try await withCheckedThrowingContinuation { continuation in
            answers[id] = continuation
            guard view.sendDevToolsMessage(data) else {
                answers.removeValue(forKey: id)
                continuation.resume(throwing: CDPError(message: "Reader's page can't be reached yet."))
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.answers.removeValue(forKey: id)?.resume(throwing: CDPError(message: "Reader's page didn't answer."))
            }
        }
    }

    private func answer(_ id: Int, success: Bool, result: Data) {
        guard let continuation = answers.removeValue(forKey: id) else { return }
        let object = (try? JSONSerialization.jsonObject(with: result)) as? [String: Any] ?? [:]
        if !success {
            continuation.resume(throwing: CDPError(message: object["message"] as? String ?? "DevTools error"))
        } else if let details = object["exceptionDetails"] as? [String: Any] {
            continuation.resume(throwing: CDPError(message: details["text"] as? String ?? "Script error"))
        } else {
            continuation.resume(returning: (object["result"] as? [String: Any])?["value"])
        }
    }
}
