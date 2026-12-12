import AppKit

/// Copy Link with Highlight, in a page's right-click menu for selected words,
/// as Safari and Chrome have it: the page's address with a text fragment
/// (`#:~:text=`), which Chromium, Safari and Firefox scroll to and highlight
/// when the link is opened.
///
/// The words are read in Wink's own world, which the page's scripts can't see
/// or change. A highlight opens on the first place its words are found, so
/// every place they are found before the selection is looked for with
/// Chromium's own find (`window.find`, in any case, as a highlight finds
/// words), and words beside the selection are added (a prefix, a suffix, up to
/// five words) until none of those places has them beside it too. Words beside
/// a place are read as a highlight reads them, over spaces, line ends and the
/// edges of blocks. That find also finds words inside longer ones, which a
/// highlight passes over, so a link is never wrong for it, only now and then
/// longer than it needs to be. (Its whole-word option finds nothing in
/// Chromium.) The selection, the focus and every scroll are put back as they
/// were before anything is drawn.
@MainActor
enum HighlightLinks {
    static func copy(from tab: Tab, pageURL: String, notice: @escaping (String) -> Void) {
        Task { @MainActor in
            let found = (try? await tab.cdp.evaluateIsolated(script)) as? [String: Any]
            guard let start = found?["start"] as? String, !start.isEmpty else {
                NSPasteboard.copy(plainLink(pageURL))
                notice("Link copied without the highlight")
                return
            }
            NSPasteboard.copy(link(pageURL, prefix: found?["prefix"] as? String, start: start,
                                     end: found?["end"] as? String, suffix: found?["suffix"] as? String))
        }
    }

    /// The page's address with a text fragment for the words: `prefix-,start,end,-suffix`,
    /// each part percent-encoded ("-", "," and "&", which the fragment's syntax uses, too).
    static func link(_ pageURL: String, prefix: String?, start: String, end: String?, suffix: String?) -> String {
        var parts: [String] = []
        if let prefix, !prefix.isEmpty { parts.append(encode(prefix) + "-") }
        parts.append(encode(start))
        if let end, !end.isEmpty { parts.append(encode(end)) }
        if let suffix, !suffix.isEmpty { parts.append("-" + encode(suffix)) }
        let base = plainLink(pageURL)
        return base + (base.contains("#") ? "" : "#") + ":~:text=" + parts.joined(separator: ",")
    }

    /// The page's address, without a highlight it was opened on (a fragment of its own stays).
    static func plainLink(_ pageURL: String) -> String {
        guard let directive = pageURL.range(of: ":~:") else { return pageURL }
        var base = String(pageURL[..<directive.lowerBound])
        if base.hasSuffix("#") { base.removeLast() }
        return base
    }

    private static let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._~")

    private static func encode(_ term: String) -> String {
        term.addingPercentEncoding(withAllowedCharacters: unreserved) ?? term
    }

    /// Returns {prefix?, start, end?, suffix?} for the selection, or null.
    static let script = #"""
    (() => {
      const sel = document.getSelection();
      if (!sel || !sel.rangeCount || sel.isCollapsed || !document.body) return null;
      const saved = [];
      for (let i = 0; i < sel.rangeCount; i++) saved.push(sel.getRangeAt(i).cloneRange());
      // What finding moves, to be put back before anything is drawn: the selection (which way it was made too),
      // the focus, and the scroll of the window and of every pane that scrolls in it.
      const anchor = [sel.anchorNode, sel.anchorOffset, sel.focusNode, sel.focusOffset];
      const deepFocus = () => {
        let element = document.activeElement;
        while (element && element.shadowRoot && element.shadowRoot.activeElement) element = element.shadowRoot.activeElement;
        return element;
      };
      const focused = deepFocus();
      // (A find that stops in a text field selects its words there.)
      const fields = [];
      for (const field of document.querySelectorAll('input, textarea')) {
        try { if (field.selectionStart !== null) fields.push([field, field.selectionStart, field.selectionEnd, field.selectionDirection]); } catch (error) {}
      }
      const scrolled = [[window.scrollX, window.scrollY]];
      for (const element of document.querySelectorAll('*')) {
        if (element.scrollHeight > element.clientHeight || element.scrollWidth > element.clientWidth) {
          scrolled.push([element, element.scrollLeft, element.scrollTop]);
        }
      }
      const show = range => { sel.removeAllRanges(); sel.addRange(range); };
      // The words of a range as shown: a line for each block (and each line break).
      const shown = range => { show(range); return sel.toString(); };
      const tidy = line => line.replace(/\s+/g, ' ').trim();
      const words = line => line ? line.split(' ') : [];
      // Where a boundary falls in the page's text, counted alike for every boundary.
      const at = (node, offset) => {
        const r = document.createRange(); r.setStart(document.body, 0); r.setEnd(node, offset); return r.toString().length;
      };
      const collapsedAt = (node, offset) => { const r = document.createRange(); r.setStart(node, offset); r.collapse(true); return r; };
      // A text field a find stopped in: its words are in no text node of the page, so the find's range is before it.
      const fieldAt = range => {
        if (range.startContainer.nodeType === Node.TEXT_NODE) return null;
        const child = range.startContainer.childNodes[range.startOffset];
        return child && (child.tagName === 'INPUT' || child.tagName === 'TEXTAREA') ? child : null;
      };
      // Words as a pattern for text as it is, spaces and all.
      const pattern = term => new RegExp(term.split(' ').map(word => word.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('\\s+'), 'iu');
      // The first place words are found from a boundary on, as a highlight finds them (in text fields too, and in
      // closed details and hidden=until-found blocks, which it opens); backwards, the last one before it. A find that
      // stops in a field leaves its range just before the field, and one that stops in hidden words (it can't select
      // them) leaves it where the page is shown next: there the words are looked for in the field's value, or in the
      // hidden text it passed. A place it can't make out is `unknown`.
      const findFrom = (text, node, offset, backwards) => {
        show(collapsedAt(node, offset));
        if (!window.find(text, false, !!backwards, false, false, false, false)) return null;
        const found = sel.getRangeAt(0).cloneRange(), field = fieldAt(found);
        const hit = {range: found, start: at(found.startContainer, found.startOffset), end: at(found.endContainer, found.endOffset)};
        if (field) {
          const match = pattern(text).exec(field.value);
          Object.assign(hit, match ? {field, from: match.index, to: match.index + match[0].length} : {field, unknown: true});
        } else if (found.collapsed) {
          const hidden = !backwards && hiddenAt(text, [node, offset], found);
          Object.assign(hit, hidden ? {hidden} : {unknown: true});
        }
        return hit;
      };
      const segmenter = new Intl.Segmenter(undefined, {granularity: 'word'});
      // Words compared as a highlight compares them: in any case, with or without accents.
      const fold = text => text.normalize('NFKD').replace(/\p{M}/gu, '').toLowerCase().replace(/\u00df/g, 'ss')
        .replace(/[\u30a1-\u30f6]/g, kana => String.fromCharCode(kana.charCodeAt(0) - 0x60));
      const edges = text => {
        const found = new Set([0, text.length]);
        for (const piece of segmenter.segment(text)) found.add(piece.index);
        return found;
      };
      // Whether a highlight reads an element's words: shown, or in a closed details or a hidden=until-found block,
      // which it opens (a text field's words are its value, not the text in it).
      const reads = element => {
        if (!element || element.closest('textarea, select')) return false;
        if (element.checkVisibility({visibilityProperty: true})) return true;
        const shut = element.closest('details:not([open]), [hidden="until-found"]');
        return !!shut && reads(shut.parentElement);
      };
      // The block a node is in: words run on inside it, never past its edges.
      const blocks = new Map();
      const block = node => {
        const start = node.nodeType === Node.TEXT_NODE ? node.parentElement : node;
        if (!blocks.has(start)) {
          let element = start;
          while (element && element !== document.body && ['inline', 'contents'].includes(getComputedStyle(element).display)) {
            element = element.parentElement;
          }
          blocks.set(start, element || document.body);
        }
        return blocks.get(start);
      };
      const lastText = node => {
        const inner = document.createTreeWalker(node, NodeFilter.SHOW_TEXT);
        let last = null;
        while (inner.nextNode()) last = inner.currentNode;
        return last;
      };
      // The text position a boundary between nodes comes to, looking one way: [text node, offset], or [] at an end.
      const textAt = (node, offset, after) => {
        if (node.nodeType === Node.TEXT_NODE) return [node, offset];
        const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
        const child = node.childNodes[after ? offset : offset - 1];
        if (after) {
          if (child && child.nodeType === Node.TEXT_NODE) return [child, 0];
          walker.currentNode = child || lastText(node) || node;
          const next = walker.nextNode();
          return next ? [next, 0] : [];
        }
        if (child && child.nodeType === Node.TEXT_NODE) return [child, child.data.length];
        const last = child && lastText(child);
        if (last) return [last, last.data.length];
        walker.currentNode = child || node;
        const previous = walker.previousNode();
        return previous ? [previous, previous.data.length] : [];
      };
      // The line of words next to a text position, the last one before it or the first one after it, over the
      // spaces, line ends, block edges and hidden text in between, which a highlight passes over to reach its
      // prefix or its suffix.
      const read = (node, offset, after) => {
        if (!node) return '';
        const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
        walker.currentNode = node;
        const step = () => after ? walker.nextNode() : walker.previousNode();
        let text = reads(node.parentElement) ? (after ? node.data.slice(offset) : node.data.slice(0, offset)) : '';
        let edge = block(node), count = text.split(/\s+/).filter(Boolean).length;
        for (let next = step(); next && count < 15; next = step()) {
          if (next.nodeType === Node.ELEMENT_NODE) {
            if (next.tagName === 'BR' && reads(next)) text = after ? text + '\n' : '\n' + text;
            continue;
          }
          if (!reads(next.parentElement)) continue;
          const own = block(next), gap = own === edge ? '' : '\n';
          text = after ? text + gap + next.data : next.data + gap + text;
          edge = own;
          count += next.data.split(/\s+/).filter(Boolean).length;
        }
        const lines = text.split('\n').map(tidy).filter(Boolean);
        return (after ? lines[0] : lines[lines.length - 1]) || '';
      };
      // Words a find stopped at in hidden text: the first place they are in a hidden block between `from` and where
      // the find left the selection.
      const hiddenAt = (text, from, to) => {
        const span = document.createRange();
        try { span.setStart(...from); span.setEnd(to.startContainer, to.startOffset); } catch (error) { return null; }
        const [first] = textAt(from[0], from[1], true);
        if (!first) return null;
        const look = pattern(text), walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
        walker.currentNode = first;
        let group = [], edge = null;
        const search = () => {
          const match = group.length ? look.exec(group.map(node => node.data).join('')) : null;
          if (!match) return null;
          const locate = index => {
            let passed = 0;
            for (const node of group) {
              if (index <= passed + node.data.length) return [node, index - passed];
              passed += node.data.length;
            }
            return null;
          };
          const range = document.createRange();
          range.setStart(...locate(match.index));
          range.setEnd(...locate(match.index + match[0].length));
          return range;
        };
        for (let node = first; node && span.comparePoint(node, 0) <= 0; node = walker.nextNode()) {
          const parent = node.parentElement;
          const hidden = !!parent && !parent.checkVisibility({visibilityProperty: true}) && reads(parent);
          const own = hidden ? block(node) : null;
          if (!hidden || own !== edge) {
            const found = search();
            if (found) return found;
            group = [];
          }
          if (hidden) group.push(node);
          edge = own;
        }
        return search();
      };
      // The line of words beside a place: in a text field, its value around the words, or past the field.
      const beside = (place, after) => {
        if (place.unknown) return null;
        if (place.field) {
          const value = place.field.value;
          const lines = (after ? value.slice(place.to) : value.slice(0, place.from)).split('\n').map(tidy).filter(Boolean);
          if (lines.length) return after ? lines[0] : lines[lines.length - 1];
          const parent = place.field.parentNode, index = Array.prototype.indexOf.call(parent.childNodes, place.field);
          return read(...textAt(parent, after ? index + 1 : index, after), after);
        }
        const range = place.hidden || place.range, node = after ? range.endContainer : range.startContainer;
        return read(...textAt(node, after ? range.endOffset : range.startOffset, after), after);
      };
      // Whether a highlight finds its prefix (or its suffix) beside a place with this line beside it: the line ends
      // with it (or starts with it), on a word's edge.
      const fits = (line, context, after) => {
        if (line === null) return true;  // (beside a place that can't be made out: anything might be)
        const l = fold(line), c = fold(context);
        return after ? l.startsWith(c) && edges(l).has(c.length) : l.endsWith(c) && edges(l).has(l.length - c.length);
      };
      // The fewest words beside `ours` (a range `term` is found at) that tell it from every place `term` is found
      // before it, from `from` on, since a highlight takes the first place its words are found: {} when none are
      // needed, {prefix}, {suffix} or both, or null when five on a side won't do, or `term` isn't found at `ours`.
      const telling = (term, from, ours, sides) => {
        const start = at(ours.startContainer, ours.startOffset), end = at(ours.endContainer, ours.endOffset);
        const places = [];
        for (let hit = findFrom(term, ...from); ; ) {
          if (!hit || places.length === 100) return null;
          if (hit.field) {  // (on from past the field: a find from just before it would stop in it again)
            places.push(hit);
            const parent = hit.field.parentNode;
            hit = findFrom(term, parent, Array.prototype.indexOf.call(parent.childNodes, hit.field) + 1);
            continue;
          }
          if (hit.range.collapsed) {  // in hidden text: on from where the page is shown next
            places.push(hit);
            hit = findFrom(term, hit.range.endContainer, hit.range.endOffset);
            continue;
          }
          if (hit.start > start) return null;
          if (hit.start === start) { if (hit.end !== end) return null; break; }
          places.push(hit);
          hit = findFrom(term, hit.range.endContainer, hit.range.endOffset);
        }
        if (!places.length) return {};
        const mine = [sides.prefix ? words(beside({range: ours}, false)) : [], sides.suffix ? words(beside({range: ours}, true)) : []];
        const theirs = places.map(place => [sides.prefix ? beside(place, false) : '', sides.suffix ? beside(place, true) : '']);
        for (let n = 1; n <= 5; n++) {
          const prefix = n <= mine[0].length ? mine[0].slice(-n).join(' ') : '';
          const suffix = n <= mine[1].length ? mine[1].slice(0, n).join(' ') : '';
          if (prefix && theirs.every(([before]) => !fits(before, prefix, false))) return {prefix};
          if (suffix && theirs.every(([, after]) => !fits(after, suffix, true))) return {suffix};
          if (prefix && suffix && theirs.every(([before, after]) => !fits(before, prefix, false) || !fits(after, suffix, true))) {
            return {prefix, suffix};
          }
        }
        return null;
      };
      try {
        // The selection without the spaces at its ends, out to whole words.
        const picked = saved[0];
        const root = picked.commonAncestorContainer.nodeType === Node.TEXT_NODE
          ? picked.commonAncestorContainer.parentNode : picked.commonAncestorContainer;
        const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
        const texts = [];
        for (let node = walker.nextNode(); node; node = walker.nextNode()) {
          if (!picked.intersectsNode(node)) continue;
          const from = node === picked.startContainer ? picked.startOffset : 0;
          const to = node === picked.endContainer ? picked.endOffset : node.data.length;
          if (/\S/.test(node.data.slice(from, to)) && node.parentElement && node.parentElement.checkVisibility()) texts.push([node, from, to]);
        }
        if (!texts.length) return null;
        const wordAround = (text, index) => {
          for (const piece of segmenter.segment(text)) {
            if (index >= piece.index && index < piece.index + piece.segment.length) return piece.isWordLike ? piece : null;
          }
          return null;
        };
        const [first, firstFrom, firstTo] = texts[0];
        let start = firstFrom + first.data.slice(firstFrom, firstTo).search(/\S/);
        const startWord = wordAround(first.data, start);
        if (startWord) start = startWord.index;
        const [last, lastFrom, lastTo] = texts[texts.length - 1];
        const tail = last.data.slice(lastFrom, lastTo);
        let end = lastTo - (tail.length - tail.trimEnd().length);
        const endWord = wordAround(last.data, end - 1);
        if (endWord) end = endWord.index + endWord.segment.length;
        const range = document.createRange();
        range.setStart(first, start);
        range.setEnd(last, end);
        const ours = [at(first, start), at(last, end)];
        const lines = shown(range).split('\n').map(tidy).filter(Boolean);
        if (!lines.length) return null;
        const top = [document.body, 0];

        if (lines.length === 1 && lines[0].length <= 300) {
          const told = telling(lines[0], top, range, {prefix: true, suffix: true});
          return told && {...told, start: lines[0]};
        }

        // Longer, or over more than one block: its first words and its last, as few as are found first (a
        // highlight finds its last words after its first), from three on; or else three, with words beside them.
        const head = words(lines[0]), foot = words(lines[lines.length - 1]);
        const fewest = list => Math.min(3, list.length);
        const most = list => Math.max(fewest(list), Math.min(10, lines.length === 1 ? Math.floor(list.length / 2) : list.length));
        let opening = null;
        for (let n = fewest(head); n <= most(head) && !(opening && !opening.prefix); n++) {
          const term = head.slice(0, n).join(' ');
          const own = findFrom(term, first, start);
          if (!own || own.start !== ours[0]) break;
          const told = telling(term, top, own.range, {prefix: true});
          if (told && (!opening || !told.prefix)) opening = {...told, start: term, place: own.range};
        }
        if (!opening) return null;
        let closing = null;
        const after = [opening.place.endContainer, opening.place.endOffset];
        for (let n = fewest(foot); n <= most(foot) && !(closing && !closing.suffix); n++) {
          const term = foot.slice(-n).join(' ');
          const own = findFrom(term, last, end, true);
          if (!own || own.end !== ours[1]) break;
          const told = telling(term, after, own.range, {suffix: true});
          if (told && (!closing || !told.suffix)) closing = {...told, end: term};
        }
        if (!closing) return null;
        return {prefix: opening.prefix, start: opening.start, end: closing.end, suffix: closing.suffix};
      } finally {
        // The focus first: a field that loses it keeps the selection it has then.
        sel.removeAllRanges();
        if (deepFocus() !== focused) {
          if (focused && focused !== document.body && typeof focused.focus === 'function') focused.focus({preventScroll: true});
          else if (document.activeElement && typeof document.activeElement.blur === 'function') document.activeElement.blur();
        }
        for (const [field, from, to, direction] of fields) {
          try { if (field.selectionStart !== from || field.selectionEnd !== to) field.setSelectionRange(from, to, direction); } catch (error) {}
        }
        if (saved.length === 1 && anchor[0] && anchor[2]) sel.setBaseAndExtent(...anchor);
        else for (const range of saved) sel.addRange(range);
        // At once, whatever the page's own scroll-behavior: a smooth scroll back would be seen.
        for (const [element, left, top] of scrolled.slice(1)) {
          if (element.scrollLeft !== left || element.scrollTop !== top) element.scrollTo({left, top, behavior: 'instant'});
        }
        window.scrollTo({left: scrolled[0][0], top: scrolled[0][1], behavior: 'instant'});
      }
    })()
    """#
}
