#!/usr/bin/env python3
"""The browser's own behaviour, checked in a hidden Wink: sign-in prompts,
certificate warnings, downloads, history, menus, typed addresses, spelling.

    python3 -I Tests/browser_ux_test.py path/to/Wink.app [only ...]

Starts local servers (plain HTTP, and HTTPS with a certificate made on the
spot that nobody trusts), launches the app invisibly with a throwaway profile
(WINK_HOME, WINK_DEBUG_DIR, WINK_DEBUG_HEADLESS=1) and drives it through the
debug driver: commands.txt + SIGUSR2 in, state.txt out. Nothing is shown on
screen and nothing outside the temporary folder is touched. Every check must
pass. Name one or more sections to run only those.
"""
import base64
import ctypes
import ctypes.util
import hashlib
import http.server
import json
import math
import os
import plistlib
import re
import shutil
import signal
import socket
import sqlite3
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import zipfile
import zlib

ROOT = os.path.dirname(os.path.abspath(__file__))
APP = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "..", "build", "Wink.app"))
ONLY = set(sys.argv[2:])
WORK = tempfile.mkdtemp(prefix="wink-ux-")
DEBUG = os.path.join(WORK, "debug")
DOWNLOADS = os.path.join(WORK, "downloads")
failures = []
SLOW = 6.5  # seconds a slow page takes


def png(width, height):
    """A small picture, one colour."""
    def chunk(kind, data):
        body = kind + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body))
    rows = b"".join(b"\x00" + b"\x2a\x5c\xff" * width for _ in range(height))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


PIXEL = png(3, 2)


def pdf(text):
    """A one-page PDF with a line of text on it."""
    parts = [b"<< /Type /Catalog /Pages 2 0 R >>", b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
             b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 144] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>"]
    stream = ("BT /F1 24 Tf 40 70 Td (%s) Tj ET" % text).encode()
    parts.append(b"<< /Length %d >>\nstream\n" % len(stream) + stream + b"\nendstream")
    parts.append(b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
    out, offsets = b"%PDF-1.4\n", []
    for number, part in enumerate(parts, 1):
        offsets.append(len(out))
        out += b"%d 0 obj\n" % number + part + b"\nendobj\n"
    table = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(parts) + 1) + b"".join(b"%010d 00000 n \n" % at for at in offsets)
    return out + b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(parts) + 1, table)


REPORT = pdf("Hello PDF")


def pixels(data):
    """The (r, g, b) rows of a PNG of 8-bit RGB or RGBA, as the engine writes screenshots."""
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    at, packed = 8, b""
    while at < len(data):
        length, kind = struct.unpack(">I4s", data[at:at + 8])
        body = data[at + 8:at + 8 + length]
        if kind == b"IHDR":
            width, height, depth, colour = struct.unpack(">IIBB", body[:10])
            assert depth == 8 and colour in (2, 6) and body[12] == 0, body
            size = 3 if colour == 2 else 4
        elif kind == b"IDAT":
            packed += body
        at += 12 + length
    raw, stride, rows, above = zlib.decompress(packed), width * size, [], bytearray(width * size)
    for y in range(height):
        start = y * (stride + 1)
        kind, line = raw[start], bytearray(raw[start + 1:start + 1 + stride])
        for i in range(stride):
            left, up = (line[i - size] if i >= size else 0), above[i]
            corner = above[i - size] if i >= size else 0
            if kind == 1:
                line[i] = (line[i] + left) & 255
            elif kind == 2:
                line[i] = (line[i] + up) & 255
            elif kind == 3:
                line[i] = (line[i] + (left + up) // 2) & 255
            elif kind == 4:
                guess = left + up - corner
                near = min((abs(guess - left), 0, left), (abs(guess - up), 1, up), (abs(guess - corner), 2, corner))[2]
                line[i] = (line[i] + near) & 255
        rows.append([tuple(line[x * size:x * size + 3]) for x in range(width)])
        above = line
    return rows

# An article, for Reader: four paragraphs to read, with all that sits around such words on a news site.
ARTICLE_TEXT = (
    "The harbour wakes before the town does. For an hour the water belongs to the gulls, the ropes and the slow, "
    "patient boats that wait for the tide to turn, and nobody on the quay is in a hurry: the sea keeps its own time, "
    "and the people who work beside it learned long ago to keep that time too.",
    "At low tide the mud shines like pewter, and the boats lean on their keels as if they were tired. Children "
    "look for crabs under the weed, an old man paints his hull the same blue as last year, and the lighthouse "
    "stands at the end of the wall, white and unbothered, as it has for two hundred years.",
    "By noon the water is back, the gulls have moved to the fish market, and the harbour master writes the day "
    "into his book: wind from the west, a little rain, three boats out and three boats home again, which is the "
    "only line in the book that anyone ever reads twice.",
    "Evening is the quietest hour of all. The lamps come on one by one along the quay, the nets are folded, "
    "and the last ferry ties up with a sigh of rope against stone, while somebody whistles the tune that "
    "everybody here knows and nobody can name.",
)


def article_page():
    """A news site's page: its masthead and menu, an advert, the article, a sidebar, comments and a footer.
    In the article, things that do nothing on the page and must do nothing in Reader either."""
    p = ARTICLE_TEXT
    return ('<!doctype html><html lang="en"><head><meta charset="utf-8">'
            '<title>The Quiet Harbour | Tidewater Journal</title>'
            '<meta property="og:site_name" content="Tidewater Journal"><meta name="author" content="Mara Lind">'
            '<meta property="article:published_time" content="2026-12-04T09:30:00Z">'
            '<style>body{font:16px sans-serif;margin:0}.layout{display:flex;gap:20px}main{flex:3}aside{flex:1}</style>'
            '</head><body>'
            '<header class="masthead"><a href="/">Tidewater Journal</a> <nav class="menu"><a href="/page/news">News</a> '
            '<a href="/page/sport">Sport</a> <a href="/page/weather">Weather</a> <a href="/page/culture">Culture</a></nav></header>'
            '<div class="ad-banner">Sponsored: a lighthouse lamp for every home, half price today only</div>'
            '<div class="layout"><main><article class="post">'
            '<header><h1>The Quiet Harbour</h1><p class="byline">By <a rel="author" href="/page/mara">Mara Lind</a></p></header>'
            f'<p>{p[0]}</p>'
            '<p id="log">The lighthouse keeper&#39;s log says &lt;img src=x onerror="fetch(\'/leak/text\')"&gt; in the margin, '
            'which is only words on a page and stays that way.</p>'
            '<h2>Low tide</h2>'
            f'<p>{p[1]} Follow <a id="onward" href="/page/onward">the path onward</a>, or '
            '<a href="javascript:fetch(\'/leak/js\')">a script link</a> that goes nowhere.</p>'
            '<figure><img src="/picture/harbour.png" width="600" height="400" alt="Boats at rest">'
            '<figcaption>Boats at rest by the north wall.</figcaption></figure>'
            '<p><img src="data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7" '
            'data-src="/picture/lazy.png" width="600" height="300" alt="Nets drying"></p>'
            '<img src="/picture/tracker.png" width="1" height="1" alt="">'
            '<ul><li>Rope, tarred and coiled</li><li>Nets, mended twice a week</li><li>Lamps, trimmed at dusk</li></ul>'
            '<blockquote><p>The tide is the only clock here that never needs winding.</p></blockquote>'
            '<pre><code>high water 06:42   low water 12:55</code></pre>'
            '<template><img src="/leak/template" onerror="fetch(\'/leak/template-error\')"></template>'
            '<div class="share-tools"><a href="/page/share">Share this story</a> <a href="/page/post">Post it</a></div>'
            '<p style="display:none">The secret word is marmalade.</p>'
            f'<p>{p[2]} There is <a id="elsewhere" href="/page/elsewhere">another story</a> about the market.</p>'
            f'<p onclick="fetch(\'/leak/onclick\')">{p[3]}</p>'
            '<section class="comments"><h3>Leave a comment</h3><p>Lovely piece, I grew up two streets from that quay '
            'and still miss the sound of the ropes.</p></section>'
            '</article></main>'
            '<aside class="sidebar"><h3>Most read</h3><ul><li><a href="/page/gulls">Gulls return to the pier</a></li>'
            '<li><a href="/page/ferry">The ferry timetable changes</a></li></ul><p>A new lighthouse lamp is coming.</p></aside>'
            '</div><footer>&copy; Tidewater Journal</footer></body></html>').encode()


def late_article_page():
    """A page that puts its article up a moment after it has loaded, as pages built by script do."""
    import json
    article = "<article><h1>Late Harbour</h1>" + "".join(f"<p>{text}</p>" for text in ARTICLE_TEXT) + "</article>"
    return ("<!doctype html><meta charset=utf-8><title>Late Harbour</title><body><main id=slot><p>Loading</p></main>"
            f"<script>setTimeout(() => {{ document.getElementById('slot').innerHTML = {json.dumps(article)} }}, 900)</script>").encode()


# Plays a stream a canvas draws in each of the page's videos, muted (so it may
# play by itself): a video with no address of its own, as most video sites have.
PLAYING_STREAMS = ("(() => { const c = document.createElement('canvas'); c.width = 320; c.height = 180;"
                   " const x = c.getContext('2d'); let n = 0;"
                   " setInterval(() => { x.fillStyle = 'hsl(' + (n++ * 7 % 360) + ',70%,50%)'; x.fillRect(0, 0, 320, 180); }, 50);"
                   " return Promise.all([...document.querySelectorAll('video')].map(v => {"
                   " v.muted = true; v.srcObject = c.captureStream(20); return v.play(); }))"
                   ".then(() => 'playing', e => 'play ' + e.name); })()")


# Listen to Page's marks on a page: [the sentence marked, the word marked] (null where nothing is marked).
LISTEN_MARKS = ("JSON.stringify(['wink-listen', 'wink-listen-word'].map(n => { const h = CSS.highlights.get(n);"
                " return h && h.size ? [...h].map(r => r.toString()).join('|') : null; }))")


def page(title, body=""):
    return f"<!doctype html><meta charset=utf-8><title>{title}</title><body><h1>{title}</h1>{body}".encode()


def clutter(title, strict=False):
    """A page as many are: a bar that stays at the top, a letter's sign-up box over a dimmed page that it keeps from
    scrolling, a cookie bar, an ad with its label, and a long article. Its script counts the clicks it gets, and
    says, as it ends, which of those parts showed by then (`early`): what Wink hides must be hidden before that.
    `strict`: its styles and scripts carry the nonce its style policy (CSP) asks for, and it notes what that refuses."""
    words = "".join(f"<p class=lede>Paragraph {n} of the article, with enough words in it to read as one.</p>" for n in range(40))
    body = (f"<!doctype html><meta charset=utf-8><title>{title}</title>"
            "<style>body { margin: 0; font: 16px/1.5 sans-serif } .locked { overflow: hidden }"
            " header.masthead { position: sticky; top: 0; height: 50px; background: #ddd }"
            " .wall .dim { position: fixed; inset: 0; background: rgba(0, 0, 0, .4) }"
            " .wall .dialog { position: fixed; left: 100px; top: 120px; width: 400px; height: 200px; background: white }"
            " #consent { position: fixed; left: 0; right: 0; bottom: 0; height: 90px; background: #eee }"
            " .ad-slot { width: 300px; margin: 20px } .ad-slot .ad-box { width: 300px; height: 250px; background: #fc9 }"
            " p { margin: 20px }</style>"
            "<body class=locked><header class=masthead>Masthead</header>"
            "<div class=wall><div class=dim></div><div class=dialog role=dialog><p>Our letter, every week?</p>"
            "<button id=no>No thanks</button></div></div>"
            "<div id=consent><span>We use cookies.</span> <button id=accept>Accept</button></div>"
            f"<main><h1>{title}</h1><div class=ad-slot><small>Advertisement</small><div class=ad-box></div></div>{words}"
            "<a id=away href=/page/away>away</a></main>"
            "<script>window.clicks = 0; document.addEventListener('click', () => clicks++, true);"
            "window.accepted = 0; document.querySelector('#accept').onclick = () => accepted++;"
            "const shown = s => getComputedStyle(document.querySelector(s)).display;"
            "window.early = ['.dialog', '.dim', '#consent', '.ad-slot'].map(shown).join(',');"
            "window.drawnWith = 0; (function frame(n) { requestAnimationFrame(() => {"
            " if (shown('#consent') !== 'none' && ++drawnWith < 40) frame(n + 1); }); })(0);</script>")
    if strict:
        return (body.replace("<style>", "<style nonce=wink>").replace("<script>", "<script nonce=wink>")
                .replace("<title>", "<script nonce=wink>window.violations = []; document.addEventListener('securitypolicyviolation', "
                         "e => violations.push(e.violatedDirective + ' ' + e.sample))</script><title>", 1)).encode()
    return body.encode()


class Site(http.server.BaseHTTPRequestHandler):
    """Every fixture, by path. The page title says what was served."""
    protocol_version = "HTTP/1.1"
    release = threading.Event()  # lets the slow download finish
    signal = threading.Event()   # answers /signal: a page waiting on it goes on only when the test says so
    breaks = 0                   # how many times /flaky.bin still hangs up halfway
    dropping = False             # whether /drop hangs up without a word
    hits = {}                    # how often each path was asked for
    seen = []                    # every request: (the server's port, the name asked for, the path)
    pictures = []                # every picture asked for: (its path, the Referer and the Cookie it came with, or None)
    vault = []                   # what /vault was sent: ("tls" or "plain", its Authorization line or None)
    vault_cut = False            # whether the vault's HTTPS is being cut, as somebody on the network path can
    forms = []                   # every form sent: (its path, what it carried)
    suggested = []               # every search-suggestion question: (the text, its Cookie, User-Agent, Accept-Language, Referer)
    suggest_hold = threading.Event()  # the question "held" is answered only once this is set

    def log_message(self, *args):
        pass

    def reply(self, status, body, headers=()):
        self.send_response(status)
        for name, value in headers:
            self.send_header(name, value)
        if not any(name.lower() == "content-type" for name, _ in headers):
            self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):  # a form sent: the page it leads to, kept, or under /form/nostore, not to be kept
        path = self.path.split("?")[0]
        Site.forms.append((path, self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()))
        headers = [("Cache-Control", "no-store")] if path.startswith("/form/nostore") else []
        return self.reply(200, page(f"Sent {len(Site.forms)}"), headers)

    def do_GET(self):
        path = self.path.split("?")[0]
        Site.hits[path] = Site.hits.get(path, 0) + 1
        Site.seen.append((self.server.server_address[1], self.headers.get("Host", ""), path))
        if path.startswith("/long/"):  # a long page, with a field to type in
            return self.reply(200, page(f"Long {path[len('/long/'):]}", "<input id=note><div style='height: 6000px'></div><p>end</p>"))
        if path == "/shared.js":  # a shared worker that answers each page that talks to it
            return self.reply(200, b"onconnect = e => { const port = e.ports[0]; port.onmessage = m => port.postMessage('pong ' + m.data) }",
                              [("Content-Type", "text/javascript")])
        if path.startswith("/worker/"):  # a page that uses that worker (a "ping" event on it: it asks the worker)
            name = path[len("/worker/"):]
            return self.reply(200, page(f"Worker {name}", "<script>window.w = new SharedWorker('/shared.js');"
                                        f"w.port.onmessage = e => {{ document.title = 'Worker {name} ' + e.data }}; w.port.start();"
                                        "document.addEventListener('ping', () => w.port.postMessage('n'))</script>"))
        if path == "/form-auto":  # a page that sends its own form as it comes
            return self.reply(200, page("Sending", "<form method=post action=/form/kept><input name=q value=auto></form>"
                                                   "<script>document.forms[0].submit()</script>"))
        if path == "/highlight":  # words to link to: some on the page twice, some once, a passage over two blocks; far apart
            gap = "<div style='height: 3000px'></div>"
            return self.reply(200, page("Highlights", (
                "<script>const real = document.getSelection.bind(document);"
                " window.choose = (e, from, to) => { const s = real(), r = document.createRange(), t = e.firstChild;"
                " r.setStart(t, from ?? 0); r.setEnd(t, to ?? t.length); s.removeAllRanges(); s.addRange(r); return s.toString(); };"
                " window.span = (a, b) => { const s = real(), r = document.createRange(); r.setStart(a.firstChild, 0);"
                " r.setEnd(b.firstChild, b.firstChild.length); s.removeAllRanges(); s.addRange(r); return s.toString(); };"
                " window.selected = () => real().toString();"
                " window.getSelection = document.getSelection = () => null; window.find = () => true;</script>"
                "<p id=one>The quick brown fox jumps over the lazy dog.</p>" + gap
                + "<p id=two>Again: the <span id=pick>quick brown fox</span> naps.</p>" + gap
                + "<p id=three>Words found <span id=once>only here</span>, and <span id=part>nowhere else</span>.</p>" + gap
                + "<p id=four>A passage begins <span id=from>on this line</span></p>"
                + "<p id=five>and ends <span id=to>on the next one</span>, far apart.</p>" + gap
                + "<p id=long>This passage is long enough that its link names only its first words and its last words as a"
                " highlight of many lines does, for what lies between is found by finding the first words, then the next place"
                " after them where the last words come, which keeps the link short and still lands on all of the passage, from"
                " its first words to its last words</p>" + gap
                + "<p>Here it is once.</p><p>Twice the same.</p>" + gap
                + "<p>Here it is again.</p><p><span id=twin>Twice the same.</span></p>" + gap
                + "<p>Look:</p><p>Same words here</p><p>then one way.</p>" + gap
                + "<p>Look:</p><p><span id=cross>Same words here</span></p><p>then another way.</p>" + gap
                + "<p>Alike before.</p><p>Twice alike.</p><p>Alike after.</p>" + gap
                + "<p>Alike before.</p><p><span id=alike>Twice alike.</span></p><p>Alike after.</p>" + gap)))
        if path == "/highlight/panes":  # the same words in a search field, a pane that scrolls, a closed details, and once more
            lines = "".join(f"<p>line {i}</p>" for i in range(60))
            gap = "<div style='height: 3000px'></div>"
            return self.reply(200, page("Panes", (
                "<style>html, #pane { scroll-behavior: smooth }</style>"
                "<script>window.choose = e => { const s = getSelection(), r = document.createRange(); r.selectNodeContents(e);"
                " s.removeAllRanges(); s.addRange(r); return s.toString(); };"
                " window.events = []; for (const kind of ['toggle', 'beforematch'])"
                " document.addEventListener(kind, e => events.push(kind + ':' + e.target.id), true);</script>"
                "<input id=search value='the river bends' size=30>"
                f"<div id=pane style='height: 200px; overflow: auto'>{lines}<p>the river bends here</p></div>"
                "<details id=closed><summary>More</summary><p>Downstream, the river bends north.</p></details>"
                + gap + "<p>Downstream, <span id=river>the river bends</span> twice.</p>" + gap)))
        if path == "/silence.wav":  # ten seconds of sound that makes no sound (a page can play it without being heard)
            rate, seconds = 8000, 10
            data = bytes([128]) * (rate * seconds)  # 8-bit audio's silence is the middle value
            header = (b"RIFF" + (36 + len(data)).to_bytes(4, "little") + b"WAVEfmt " + (16).to_bytes(4, "little")
                      + (1).to_bytes(2, "little") + (1).to_bytes(2, "little") + rate.to_bytes(4, "little")
                      + rate.to_bytes(4, "little") + (1).to_bytes(2, "little") + (8).to_bytes(2, "little")
                      + b"data" + len(data).to_bytes(4, "little"))
            self.send_response(200)
            self.send_header("Content-Type", "audio/wav")
            self.send_header("Content-Length", str(len(header) + len(data)))
            self.end_headers()
            try:
                self.wfile.write(header + data)
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        if path == "/autoplay":  # a page that tries to play sound by itself (silence), and a muted video
            return self.reply(200, page("Autoplay", "<audio id=sound src='/silence.wav' autoplay loop></audio>"
                                                     "<audio id=asked src='/silence.wav' loop></audio>"
                                                     "<video id=quiet width=160 height=90 muted autoplay loop playsinline></video>"
                                                     "<script>window.tried = 'waiting';"
                                                     " document.querySelector('#asked').play()"
                                                     ".then(() => window.tried = 'played', e => window.tried = e.name);"
                                                     " const c = document.createElement('canvas'); c.width = 160; c.height = 90;"
                                                     " c.getContext('2d').fillRect(0, 0, 160, 90);"
                                                     " document.querySelector('#quiet').srcObject = c.captureStream(5);</script>"))
        if path == "/pip-video":  # a page that is all one playing video, to be put in a frame
            return self.reply(200, page("Video", "<style>body { margin: 0 }</style>"
                                                 "<video id=v width=320 height=180 playsinline></video>"
                                                 f"<script>window.started = {PLAYING_STREAMS}</script>"))
        if path == "/hungry":  # a page that holds on to 320 MB, written to (so that the Mac counts it as the page's)
            return self.reply(200, page("Hungry page", "<p>Holding on to memory</p><script>window.held = [];"
                                                       " for (let i = 0; i < 32; i++) {"
                                                       " const a = new Uint8Array(10 << 20); a.fill(i + 1); held.push(a); }"
                                                       " window.ready = true</script>"))
        if path == "/framing":  # a page with another site's frame in it
            return self.reply(200, page("Framing page", f"<iframe src='http://{TASK_FRAME_HOST}:{WEB_PORT}/page/framed'"
                                                        " width=300 height=80></iframe>"))
        if path == "/spinning":  # a page whose worker keeps a processor busy, for 40 s at most
            return self.reply(200, page("Spinning page", "<p>Spinning</p><script>"
                                                         "const code = 'const end = Date.now() + 40000; while (Date.now() < end) {}';"
                                                         " window.worker = new Worker(URL.createObjectURL(new Blob([code])));"
                                                         " window.ready = true</script>"))
        if path == "/listen/long":  # sixty short paragraphs of two sentences, for Listen to Page to read on and on
            said = "".join(f"<p id=p{n}>Paragraph {n} begins here. It ends with word {n}.</p>" for n in range(1, 61))
            return self.reply(200, ('<!doctype html><html lang="en"><meta charset=utf-8><title>Long listen</title>'
                                    '<style>body{font:18px/1.6 sans-serif;margin:0 40px}p{margin:0 0 24px}</style>'
                                    f'<body><main><article><h1>Long listen</h1>{said}</article></main>').encode())
        if path == "/listen/french":  # a page in French, that says so
            return self.reply(200, ('<!doctype html><html lang="fr"><meta charset=utf-8><title>Le port</title><body><article>'
                                    '<h1>Le port</h1><p>Le port se r\u00e9veille avant la ville. Les bateaux attendent la mar\u00e9e,'
                                    ' et personne sur le quai n\u2019est press\u00e9.</p></article>').encode())
        if path == "/listen/unmarked":  # a page in German, that doesn't say which language it's in
            return self.reply(200, ('<!doctype html><meta charset=utf-8><title>Der Hafen</title><body><article><h1>Der Hafen</h1>'
                                    '<p>Der Hafen erwacht vor der Stadt. Die Boote warten auf die Flut, und niemand am Kai hat es'
                                    ' eilig, denn das Meer hat seine eigene Zeit.</p></article>').encode())
        if path == "/listen/marks":  # footnote marks to leave out, words split across elements, a line break, spaces
            return self.reply(200, ('<!doctype html><html lang="en-GB"><meta charset=utf-8><title>Marks page</title><body><article>'
                                    '<h1>Marks page</h1><p>The tide turned at noon.<sup>[1]</sup> Gulls <em>circ</em>led the'
                                    ' <a href="/page/mast">mast</a>.<sup><a href="#n2">2</a></sup></p>'
                                    '<p>Ropes were coiled<sup>[citation needed]</sup> by hand<br>A new line starts here.</p>'
                                    '<p>Spaces    and\n   line ends are one space.</p></article>').encode())
        if path == "/suggest":  # a search engine's suggestions for "?q=", OpenSearch's way; what it was asked, and how, noted down
            q = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query).get("q", [""])[0]
            Site.suggested.append((q, self.headers.get("Cookie"), self.headers.get("User-Agent", ""),
                                   self.headers.get("Accept-Language", ""), self.headers.get("Referer")))
            try:
                if q == "held":  # answered only when the test says so
                    Site.suggest_hold.wait(10)
                if q == "broken":
                    return self.reply(200, b"<html>no suggestions here</html>")
                if q == "fail":
                    return self.reply(500, b"")
                if q == "moved":  # sends the asker elsewhere, which it mustn't follow
                    return self.reply(302, b"", [("Location", "/suggest?q=elsewhere")])
                if q == "huge":
                    return self.reply(200, json.dumps([q, [f"huge {n} " + "y" * 100 for n in range(1000)]]).encode(),
                                      [("Content-Type", "application/x-suggestions+json")])
                # What was typed, then the same once more in capitals, one that turns its text around, one too long,
                # one over two lines: none of these is a row; and more than are ever shown.
                found = [q, f"{q} one", f"{q} ONE".upper(), f"{q} two", f"\u202e{q} turned", "x" * 201, f"{q} three",
                         f"{q}\nsplit", f"{q} four", f"{q} five"]
                # (with a cookie, which a question after it mustn't carry)
                return self.reply(200, json.dumps([q, found]).encode(), [("Content-Type", "application/x-suggestions+json"),
                                                                        ("Set-Cookie", "asker=tracked; Path=/; Max-Age=3600")])
            except (BrokenPipeError, ConnectionResetError):
                return  # the asker gave up on it
        if path == "/echo":  # a page named for the query it was asked with
            query = self.path.split("?", 1)[1] if "?" in self.path else "-"
            return self.reply(200, page("Echo " + query.replace("&", "&amp;").replace("<", "&lt;")))
        if path == "/bounce":  # sends the browser on to the address after "?to=", as a link shortener does
            self.send_response(302)
            self.send_header("Location", urllib.parse.unquote(self.path.split("?to=", 1)[1]) if "?to=" in self.path else "/")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if path == "/spell":  # fields to write in, one to a line, large enough to right-click a word in
            return self.reply(200, page("Spell", "".join(f"<p><span contenteditable id={name} style='display:inline-block;"
                                                          "min-width:20px;font-size:40px'></span></p>"
                                                          for name in ("note", "fine", "german", "french", "later", "again"))))
        if path == "/article":  # (with a cookie of the site's own, which its pictures are asked for with)
            return self.reply(200, article_page(), [("Content-Type", "text/html; charset=utf-8"), ("Set-Cookie", "tide=high; Path=/")])
        if path == "/late-article":
            return self.reply(200, late_article_page())
        if path.startswith("/picture/"):  # a picture by any name
            Site.pictures.append((path, self.headers.get("Referer"), self.headers.get("Cookie")))
            return self.reply(200, PIXEL, [("Content-Type", "image/png")])
        if path.startswith("/leak"):  # what nothing in Reader, nor in its article's page, may ever ask for
            return self.reply(204, b"")
        if path == "/needles":
            return self.reply(200, page("Haystack", "<p id=hay>needle one, then needle two, then needle three</p>"))
        if path == "/wide":  # a page that scrolls sideways itself
            return self.reply(200, page("Wide", "<div style='width:6000px;height:40px;background:linear-gradient(90deg,#eee,#999)'></div>"))
        if path.startswith("/bare/"):  # an error, and no page to go with it
            return self.reply(int(path[len("/bare/"):]), b"")
        if path.startswith("/own/"):  # an error with the site's own page for it
            return self.reply(int(path[len("/own/"):]), page("Their own error page"))
        if path.startswith("/slow/"):  # a page that takes longer to come than a stuck page is given to make way
            time.sleep(SLOW)
            return self.reply(200, page(f"Slow {path[len('/slow/'):]}"))
        if path == "/links":
            return self.reply(200, page("Links", "<style>body{margin:0}h1{display:none}</style>"
                                        "<a href='/page/linked' style='position:absolute;left:40px;top:300px;"
                                        "width:200px;height:30px;background:#ddd'>linked</a>"))
        if path == "/opens":  # a page that opens a window by itself, and another at a click; its title says what it got
            return self.reply(200, page("Opens", "<script>document.title = 'Opens ' + (window.open('/page/popped') ? 'got' : 'none')</script>"
                                        "<button id=b onclick=\"document.title = 'Clicked ' + "
                                        "(window.open('/page/clicked') ? 'got' : 'none')\">open</button>"))
        if path == "/signal":
            Site.signal.wait(60)
            return self.reply(200, b"go", [("Content-Type", "text/plain")])
        if path == "/frames":  # a page holding a frame from another site...
            return self.reply(200, page("Frames", f"<iframe src='http://{FRAME_HOST}:{WEB_PORT}/buster'></iframe>"))
        if path == "/buster":  # ...which tries, with no click, to send the whole page to a third site, and reports a refusal
            return self.reply(200, page("Buster", "<script>setTimeout(() => { try { top.location = "
                                        f"'http://{THIRD_HOST}:{WEB_PORT}/page/hijacked' }} catch (e) {{ fetch('/caught') }} }}, 200)</script>"))
        if path == "/unsaved":  # a page that asks before it is left
            return self.reply(200, page("Unsaved", "<p>draft</p><script>window.onbeforeunload = e => { e.preventDefault(); return 'sure?' }</script>"))
        if path == "/speaks":  # a page holding a frame from another site...
            return self.reply(200, page("Speaks", f"<iframe src='http://{FRAME_HOST}:{WEB_PORT}/shouts'></iframe>"))
        if path == "/shouts":  # ...which has something to say, and then says that it was heard
            return self.reply(200, page("Shouts", "<script>alert('From a frame elsewhere.'); fetch('/shouted')</script>"))
        if path.startswith("/speaks-through/"):  # a page holding a frame from another site...
            return self.reply(200, page("Speaks through", f"<iframe src='http://{FRAME_HOST}:{WEB_PORT}/nests/{path.rsplit('/', 1)[1]}'></iframe>"))
        if path.startswith("/nests/"):  # ...which asks through a frame of its own that has no address
            says = "alert('From a frame with no address.')"
            inner = {"srcdoc": f'<iframe srcdoc="<script>{says}</script>"></iframe>',
                     "data": f'<iframe src="data:text/html,<script>{says}</script>"></iframe>',
                     "blank": f"<iframe id=inner></iframe><script>document.getElementById('inner').contentWindow.{says}</script>"}
            return self.reply(200, page("Nests", inner[path.rsplit("/", 1)[1]]))
        if path == "/apps":  # links that belong to other apps
            return self.reply(200, page("Apps", "<style>body{margin:0}h1{display:none}</style>"
                                        "<a id=chat href='wink-test-chat://room/7' style='position:absolute;left:40px;top:300px;"
                                        "width:200px;height:30px;background:#ddd'>chat</a>"
                                        "<p style='margin-top:400px'><a id=mail href='mailto:ada@example.com?subject=Hello'>mail</a> "
                                        "<a id=nobody href='wink-test-nobody://x'>nobody has this</a> "
                                        "<a id=shell href='shell:ls'>into the Mac</a> "
                                        "<a id=newtab target=_blank href='wink-test-chat://room/8'>chat, in a new tab</a> "
                                        "<a id=sent href='/to-chat'>sent on by the server</a> "
                                        f"<a id=onward href='http://{LONE_HOST}/to-mail'>sent on by a server that has no HTTPS</a></p>"))
        if path in ("/to-chat", "/to-nobody", "/to-mail"):  # a server sending the browser on to another app
            there = {"/to-chat": "wink-test-chat://room/10", "/to-nobody": "wink-test-nobody://x",
                     "/to-mail": "mailto:lin@example.com"}[path]
            return self.reply(302, b"", [("Location", there)])
        if path == "/drop" and Site.dropping:
            self.close_connection = True
            self.connection.shutdown(socket.SHUT_RDWR)
        elif path == "/drop":
            self.reply(200, page("Page mended"))
        elif path == "/protected":
            expected = "Basic " + base64.b64encode(b"ada:lovelace").decode()
            if self.headers.get("Authorization") == expected:
                self.reply(200, page("Welcome, ada"))
            else:
                self.reply(401, page("Not authorized"), [("WWW-Authenticate", 'Basic realm="Staff only"')])
        elif path.endswith(".pdf"):  # a PDF, which the engine shows in its viewer
            self.reply(200, REPORT, [("Content-Type", "application/pdf")])
        elif path == "/members":  # asks for a name and a password of its own (the credentials section writes them into the address)
            expected = "Basic " + base64.b64encode(b"grace:cobol-1959").decode()
            if self.headers.get("Authorization") == expected:
                self.reply(200, page("Members, grace"))
            else:
                self.reply(401, page("Members only"), [("WWW-Authenticate", 'Basic realm="Members"')])
        elif path == "/vault":  # asks for a name and a password, and keeps what it was sent and how
            expected = "Basic " + base64.b64encode(b"ada:lovelace").decode()
            how = "tls" if isinstance(self.connection, ssl.SSLSocket) else "plain"
            if how == "tls" and Site.vault_cut:
                self.close_connection = True
                return self.connection.shutdown(socket.SHUT_RDWR)
            Site.vault.append((how, self.headers.get("Authorization")))
            if self.headers.get("Authorization") == expected:
                self.reply(200, page("Vault open"))
            else:
                self.reply(401, page("Vault shut"), [("WWW-Authenticate", 'Basic realm="Vault"')])
        elif path.startswith("/frames-vault/"):  # a page that frames the vault, over http or https as its address says
            self.reply(200, page("Frames the vault", f"<iframe src='{path.rsplit('/', 1)[1]}://{VAULT_HOST}:{VAULT_PORT}/vault'></iframe>"))
        elif path == "/slow.bin" or path.startswith("/held/"):
            # A megabyte up front, the rest only once the test says so ("/held/<name>": under that name).
            name = path.rsplit("/", 1)[1] if path.startswith("/held/") else "slow.bin"
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Disposition", f'attachment; filename="{name}"')
            self.send_header("Content-Length", str(2 * 1024 * 1024))
            self.end_headers()
            try:
                self.wfile.write(b"a" * 1024 * 1024)
                self.wfile.flush()
                Site.release.wait(60)
                self.wfile.write(b"b" * 1024 * 1024)
            except OSError:
                pass  # the browser hung up: a cancelled download
        elif path == "/flaky.bin":
            # Promises two megabytes; hangs up after one while `breaks` lasts.
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Disposition", 'attachment; filename="flaky.bin"')
            self.send_header("Content-Length", str(2 * 1024 * 1024))
            self.end_headers()
            try:
                self.wfile.write(b"a" * 1024 * 1024)
                self.wfile.flush()
                if Site.breaks > 0:
                    Site.breaks -= 1
                    time.sleep(0.2)
                    self.close_connection = True
                    self.connection.shutdown(2)
                    return
                self.wfile.write(b"b" * 1024 * 1024)
            except OSError:
                pass
        elif path == "/menu":
            self.reply(200, page("Menus", '<p><a id=link href="/page/linked">a link</a> <a id=file href="/report.txt">a file</a> '
                                          '<a id=mail href="mailto:ada@example.com?subject=Hi">mail</a> '
                                          '<a id=script href="javascript:void(0)">script</a> '
                                          '<a id=local href="file:///etc/hosts">local</a></p>'
                                          '<p><img id=image src="/pixel.png" width=60 height=40></p>'
                                          '<p><video id=video src="/clip.mp4" width=120 height=80 controls></video></p>'
                                          '<p id=text>Q&amp;A: some words to select here</p><p><span id=word>serendipity</span></p>'
                                          '<p><input id=field value="typed"> '
                                          '<input id=secret type=password value="hunter22"></p>'
                                          '<div id=blank style="height:300px"></div>'))
        elif path == "/pixel.png":
            self.reply(200, PIXEL, [("Content-Type", "image/png")])
        elif path == "/image-words":  # pictures with words in them, drawn as the page loads, and one without
            self.reply(200, page("Image words",
                "<p><img id=words width=600 height=200 alt=''></p>"
                "<p style='background:#234;padding:8px'><img id=glass width=600 height=120 alt=''></p>"
                "<p style='background:#eed;padding:8px'><img id=ink width=600 height=120 alt=''></p>"
                "<p><img id=plain src='/pixel.png' width=120 height=80 alt=''></p>"
                "<script>"
                "function draw(id, w, h, ground, ink, lines) {"
                " const c = document.createElement('canvas'); c.width = w; c.height = h; const g = c.getContext('2d');"
                " if (ground) { g.fillStyle = ground; g.fillRect(0, 0, w, h); }"
                " g.fillStyle = ink; g.font = 'bold 44px Helvetica, Arial, sans-serif'; g.textBaseline = 'top';"
                " lines.forEach((line, i) => g.fillText(line, 24, 30 + i * 70));"
                " document.getElementById(id).src = c.toDataURL('image/png'); }"
                "draw('words', 600, 200, '#fff', '#111', ['Harbour opens at nine', 'Tickets at the gate']);"
                "draw('glass', 600, 120, null, '#fff', ['Sea view rooms']);"
                "draw('ink', 600, 120, null, '#111', ['Fresh fish daily']);"
                "</script>"))
        elif path == "/files":
            self.reply(200, page("Files", '<a id=tab target=_blank href="/report.txt">report in a new tab</a>'))
        elif path == "/report.txt":
            self.reply(200, b"quarterly numbers\n", [("Content-Type", "text/plain"),
                                                     ("Content-Disposition", 'attachment; filename="report.txt"')])
        elif path.startswith("/page/"):
            name = path[len("/page/"):]
            self.reply(200, page(f"Page {name}", '<a id=next href="/page/next">next</a>'))
        elif path.startswith("/report/"):  # the Privacy Report's: a page asking for "n" of each tracker in "t"
            name = path[len("/report/"):]
            query = urllib.parse.parse_qs(self.path.split("?", 1)[1] if "?" in self.path else "")
            hosts = [host for host in query.get("t", [""])[0].split(",") if host]
            copies = int(query.get("n", ["1"])[0])
            asked = "".join(f'<img src="http://{host}/collect?{name}-{at}-{index}" alt="" width=1 height=1>'
                            for at, host in enumerate(hosts) for index in range(copies))
            # (And a picture from another website, not a tracker: allowed, and no tracker in the report.)
            other = f'<img src="http://{REPORT_HOSTS[2]}:{self.server.server_address[1]}/pixel.png" alt="" width=1 height=1>'
            self.reply(200, page(f"Report {name}", f"<p>A page of {name}.</p>{asked}{other}"))
        elif path.startswith("/busy/"):  # a page that leaves what sites leave: a cookie, storage, a script worth compiling once
            name = path[len("/busy/"):]
            self.reply(200, f"<!doctype html><meta charset=utf-8><title>Busy {name}</title><link rel=icon href=/pixel.png>"
                            f"<body><h1>Busy {name}</h1><script src=/busy.js></script>".encode(),  # (an icon is read from the head only)
                       [("Content-Type", "text/html; charset=utf-8"), ("Set-Cookie", f"visit={name}; Path=/; Max-Age=86400")])
        elif path == "/busy.js":  # (kept for an hour, and long enough that the engine keeps its compiled code the second time)
            body = ("localStorage.setItem('seen', location.pathname); sessionStorage.setItem('seen', location.pathname);\n"
                    "const opening = indexedDB.open('notes', 1);\n"
                    "opening.onupgradeneeded = () => opening.result.createObjectStore('notes');\n"
                    "opening.onsuccess = () => {\n"
                    "  const writing = opening.result.transaction('notes', 'readwrite');\n"
                    "  writing.objectStore('notes').put(location.pathname, 'last');\n"
                    "  writing.oncomplete = () => { document.title += ' ready'; };\n"
                    "};\n"
                    + "".join(f"function step{n}(value) {{ return [value, {n}, value * {n} + {n}].join('-'); }}\n" for n in range(60)))
            self.reply(200, body.encode(), [("Content-Type", "text/javascript"), ("Cache-Control", "max-age=3600")])
        elif path in ("/clutter", "/clutter/other"):  # a page with parts worth hiding (and another page of the site like it)
            self.reply(200, clutter("Clutter" if path == "/clutter" else "Clutter other"))
        elif path == "/clutter/strict":  # the same, with a style policy (CSP) that allows only its own styles
            self.reply(200, clutter("Strict", strict=True),
                       [("Content-Security-Policy", "style-src 'nonce-wink'; script-src 'nonce-wink'; report-uri /csp-report")])
        elif path == "/later/a":  # a page to read later: a line its script adds a moment after it loads
            self.reply(200, page("Later a", "<p>The harbour lights at dusk.</p><script>setTimeout(() => {"
                                            " const p = document.createElement('p'); p.id = 'late';"
                                            " p.textContent = 'A line added by its script.'; document.body.append(p) }, 300)</script>"))
        elif path == "/later/links":  # a link to read later, by its words
            self.reply(200, page("Later links", "<p><a id=to-b href=/later/b>A Long Read About Tides</a></p>"))
        elif path == "/later/b":
            self.reply(200, page("Tides, at length", "<p>Twice a day the sea comes in.</p>"))
        elif path.startswith("/later/"):
            self.reply(200, page(f"Later {path[len('/later/'):]}"))
        elif path.startswith("/tr/"):  # Translate Page's pages: in Spanish, French and English, and Spanish that says it's English
            name = path[len("/tr/"):]
            pages = {
                "es": ("es", "Página española",
                       "<h1 id=heading>El gato duerme en el sofá</h1>"
                       "<p id=one>El gato duerme en el sofá de la sala mientras llueve afuera.</p>"
                       "<p id=two>Ayer leí <a id=book href=/tr/libro>el libro</a> que me <b id=bold>recomendaste</b> la semana pasada.</p>"
                       "<p id=run>Ejecuta <code id=cmd>npm install</code> y luego reinicia el servidor.</p>"
                       "<p id=keep translate=no>Bienvenidos a la casa de Juan</p>"
                       "<p id=note class=notranslate>Hasta luego, amigos míos</p>"
                       "<textarea id=field>Hola, ¿cómo estás?</textarea>"
                       "<ul id=list><li>Manzanas rojas y peras verdes</li><li>Leche fresca del mercado</li></ul>"
                       "<p id=count>Tengo 3 hermanos.</p>"
                       "<script>window.later = () => { const p = document.createElement('p'); p.id = 'later';\n"
                       "  p.textContent = 'La biblioteca abre a las nueve de la mañana.'; document.body.append(p); };\n"
                       "window.change = () => { document.getElementById('one').firstChild.data = 'El perro come en la cocina.'; };</script>"),
                "es2": ("es", "Segunda página", "<p id=one>Los niños juegan en el parque todos los domingos por la tarde.</p>"),
                "libro": ("es", "El libro", "<p id=one>Este libro cuenta la historia de una familia que vive junto al mar.</p>"),
                "fr": ("fr", "Page française", "<p id=one>Le chat dort sur le canapé du salon pendant qu'il pleut dehors.</p>"),
                "en": ("en", "English page", "<p id=one>The quick brown fox jumps over the lazy dog by the river bank.</p>"),
                "mislabeled": ("en", "Mislabeled", "<p id=one>Los niños juegan en el parque todos los domingos por la tarde, "
                                                   "y sus padres leen el periódico en un banco cercano.</p>"),
                # An encyclopedia's way with references: brackets in their own spans, right after a word in italics.
                "ref": ("es", "Referencias",
                        "<p id=lead><b id=name>El gato doméstico</b> (<i><b id=sci>Felis catus</b></i>),"
                        "<sup id=r1><a href=#n1><span>[</span>1<span>]</span></a></sup>"
                        "<sup id=r2><a href=#n2><span>[</span>2<span>]</span></a></sup> llamado comúnmente gato, "
                        "y de forma coloquial minino, es un mamífero carnívoro de la familia Felidae.</p>"),
                # Links side by side, a space apart: the space is part of what's read.
                "pair": ("es", "Pares", "<p id=pair>Lo describió el naturalista <a id=first href=#c>Carlos</a> <a id=last href=#l>Linneo</a> "
                                        "en 1758.</p>"),
                # A site's menu above its text, two long paragraphs and a short one, a button VoiceOver reads a label
                # for, and far below, a line and another such button; `order` lists what changed, in turn.
                "order": ("es", "Orden",
                          "<nav><ul><li id=m1>Portada</li><li id=m2>Comunidad</li><li id=m3>Cambios recientes</li>"
                          "<li id=m4>Página aleatoria</li><li id=m5>Ayuda</li><li id=m6>Donaciones</li></ul></nav>"
                          "<main><button id=b1 aria-label='Cerrar el menú'>×</button><p id=long>" + " ".join(TRANSLATE_LONG)
                          + "</p><p id=next>" + " ".join(TRANSLATE_LONG[:8]) + "</p><p id=short>El sol sale por el este.</p>"
                          "<div style='height: 3000px'></div><p id=far>Esta frase está muy abajo en la página.</p>"
                          "<button id=b2 aria-label='Volver arriba'>↑</button></main>"
                          "<script>window.order = []; new MutationObserver(records => { for (const r of records) {\n"
                          "  const el = r.type == 'attributes' ? r.target : r.target.parentElement;\n"
                          "  if (el && el.id && !order.includes(el.id)) order.push(el.id); }\n"
                          "}).observe(document.body, { subtree: true, characterData: true, attributes: true, attributeFilter: ['aria-label'] });"
                          "</script>"),
                # A news site's page: a menu of one-word labels, a search form, words in attributes (shown, and read
                # out), a box to type in, and what its script adds later (a style, a script, typing, a field).
                "labels": ("es", "Noticias del día",
                           "<header><nav><ul><li id=m1><a href=#p>Portada</a></li><li id=m2><a href=#c>Comunidad</a></li>"
                           "<li id=m3><a href=#a>Ayuda</a></li></ul></nav></header>"
                           "<main><h1 id=headline>El gobierno anunció un plan nuevo para las ciudades</h1>"
                           "<form id=find onsubmit='return false'><input id=search placeholder='Buscar en el sitio'> "
                           "<input id=go type=submit value=Buscar> <input id=named type=submit name=accion value=Enviar> "
                           "<input id=clear type=reset value='Borrar todo'></form>"
                           "<p><img id=pic src=/pixel.png alt='Un gato negro durmiendo en una silla'> "
                           "<a id=share href=#s title='Compartir en las redes sociales' aria-label='Compartir este artículo'>↗</a> "
                           "<button id=close aria-label='Cerrar la ventana'>×</button> "
                           "<abbr id=org title='Organización de las Naciones Unidas'>ONU</abbr> "
                           "<span id=own translate=no title='El nombre de la casa'>Casa Rosada</span></p>"
                           "<p><a id=edit href=#e>Editar</a></p>"
                           "<p id=langs><a href=#es>ES</a> | <a href=#en>EN</a> | <a href=#de>DE</a></p>"
                           "<p id=quote>Como dicen en Alemania, la <i id=word lang=de>Gemütlichkeit</i> es muy importante en invierno.</p>"
                           "<ul id=others><li><a lang=fr hreflang=fr href=#f>Français</a></li><li><a lang=de hreflang=de href=#d>Deutsch</a></li></ul>"
                           "<div id=editor contenteditable=true><p id=draft>Escribe aquí tu comentario sobre la noticia.</p></div>"
                           "<style title='Estilo de la página'>#headline { color: rgb(1, 2, 3) }</style></main>"
                           "<script>window.late = () => {\n"
                           "  const s = document.createElement('style'); s.id = 'late-style';\n"
                           "  s.textContent = '/* La nota en rojo, por favor */ #own { color: rgb(200, 0, 0) }'; document.head.append(s);\n"
                           "  const c = document.createElement('script'); c.id = 'late-script';\n"
                           "  c.textContent = '/* Cuenta las veces que se ejecuta */ window.ran = (window.ran || 0) + 1;';\n"
                           "  document.body.append(c);\n"
                           "  document.getElementById('draft').firstChild.data = 'Hola, escribo esto ahora mismo en la caja.';\n"
                           "  const q = document.createElement('p'); q.id = 'typed'; q.textContent = 'Y una línea nueva que acabo de escribir.';\n"
                           "  document.getElementById('editor').append(q);\n"
                           "  const f = document.createElement('input'); f.id = 'late-field'; f.placeholder = 'Tu correo electrónico';\n"
                           "  document.getElementById('find').append(f); };\n"
                           "window.relabel = () => { document.getElementById('search').placeholder = 'Buscar recetas de cocina'; };</script>"),
                # The same label in a dozen places, and in a tooltip.
                "repeat": ("es", "Repetidos", "<h1 id=top>Las noticias de hoy en la ciudad</h1>"
                           + "<p class=more>Leer más</p>" * 12 + "<button id=more title='Leer más'>×</button>"),
            }
            lang, title, body = pages.get(name, ("en", f"Translate {name}", ""))
            self.reply(200, f"<!doctype html><html lang={lang}><meta charset=utf-8><title>{title}</title><body>{body}".encode())
        elif path.startswith("/hv/"):  # the History view's pages, with an icon; two titles with what a search must take as it is
            name = path[len("/hv/"):]
            title = {"cotton": "100% Cotton", "snake": "snake_case notes"}.get(name, f"History {name}")
            self.reply(200, f"<!doctype html><meta charset=utf-8><title>{title}</title><link rel=icon href=/pixel.png>"
                            f"<body><h1>{title}</h1>".encode())
        elif path == "/keep":  # a page worth keeping: a picture, and a style of its own
            self.reply(200, page("Keep me", "<img id=pic src=/pixel.png><style>h1 { color: rgb(1, 2, 3) }</style>"))
        elif path in ("/keys", "/keys-through"):  # counts the key presses it sees; /keys keeps every one of them from Wink
            self.reply(200, page("Keys 0", "<script>window.keys = [];\n"
                                           "addEventListener('keydown', event => {\n"
                                           "  if (location.pathname == '/keys') event.preventDefault();\n"
                                           "  keys.push((event.metaKey ? 'M' : '') + (event.ctrlKey ? 'C' : '') + (event.altKey ? 'A' : '')\n"
                                           "            + (event.shiftKey ? 'S' : '') + event.key);\n"
                                           "  document.title = 'Keys ' + keys.length;\n"
                                           "}, true);</script>"))
        else:
            self.reply(200, page("Home"))


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        pass  # a browser hanging up mid-answer is part of these tests


class Either(Server):
    """Answers over TLS and in the clear on the one port, as somebody on the network path can for a site's own port."""
    def finish_request(self, request, client_address):
        request.settimeout(30)
        try:
            if request.recv(1, socket.MSG_PEEK) == b"\x16":  # a TLS hello
                if Site.vault_cut:
                    return
                request = self.context.wrap_socket(request, server_side=True)
        except OSError:
            return
        try:
            self.RequestHandlerClass(request, client_address, self)
        finally:
            try:
                request.close()
            except OSError:
                pass


def serve_either(handler, certificate):
    server = Either(("127.0.0.1", 0), handler)
    server.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    server.context.load_cert_chain(*certificate)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def serve(handler, certificate=None):
    server = Server(("127.0.0.1", 0), handler)
    server.daemon_threads = True
    if certificate:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(*certificate)
        # The handshake waits for each connection's own thread: a browser that
        # opens a spare connection and says nothing must not hold up the rest.
        server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def trusted_signed():
    """A certificate for TRUSTED_HOST signed by a test authority, as a real site's is (the server sends both), and
    the base64 SHA-256 of the authority's key, which the test copy is told to trust (WINK_DEBUG_TRUSTED_KEYS): a
    stand-in for a site whose certificate checks out. The Mac's own trust settings are never touched."""
    def run(*words, given=None):
        return subprocess.run(list(words), input=given, check=True, capture_output=True).stdout
    authority, authority_key = os.path.join(WORK, "authority.pem"), os.path.join(WORK, "authority-key.pem")
    run("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", authority_key, "-out", authority,
        "-days", "2", "-subj", "/CN=Wink Test Authority/O=Wink Tests",
        "-addext", "basicConstraints=critical,CA:TRUE", "-addext", "keyUsage=critical,keyCertSign,cRLSign")
    key, request = os.path.join(WORK, "trusted-key.pem"), os.path.join(WORK, "trusted.csr")
    run("openssl", "req", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", request,
        "-subj", "/CN=Wink Trusted Server/O=Wink Tests")
    extensions = os.path.join(WORK, "trusted.ext")
    with open(extensions, "w") as f:
        f.write(f"subjectAltName=DNS:{TRUSTED_HOST}\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n")
    own = run("openssl", "x509", "-req", "-in", request, "-CA", authority, "-CAkey", authority_key, "-set_serial", "2",
              "-days", "2", "-extfile", extensions)
    chain = os.path.join(WORK, "trusted-chain.pem")
    with open(chain, "wb") as f, open(authority, "rb") as signer:
        f.write(own + signer.read())
    public = run("openssl", "x509", "-in", authority, "-pubkey", "-noout")
    spki = run("openssl", "pkey", "-pubin", "-outform", "der", given=public)
    return (chain, key), base64.b64encode(hashlib.sha256(spki).digest()).decode()


def self_signed():
    """A certificate for localhost that no authority signed."""
    key, cert = os.path.join(WORK, "key.pem"), os.path.join(WORK, "cert.pem")
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", cert,
                    "-days", "2", "-subj", "/CN=Wink Test Server/O=Wink Tests",
                    "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1"],
                   check=True, capture_output=True)
    return cert, key


# A name on Chromium's built-in list of HTTPS-only sites (all of .dev is),
# pointed at the local servers: a site that allows no certificate exceptions.
STRICT_HOST = "wink-strict-test.dev"
# Names standing in for sites out on the web, each pointed at the local
# servers port by port (see main): a site with no HTTPS at all, one whose
# HTTPS takes the call and says nothing, one whose certificate nobody signed,
# one whose HTTPS works, and a name that doesn't exist.
PLAIN_HOST = "wink-plain-test.example"
SILENT_HOST = "wink-silent-test.example"
UNSIGNED_HOST = "wink-unsigned-test.example"
SECURE_HOST = "wink-secure-test.example"
# A site whose certificate checks out: its own server, with a certificate whose key the test copy trusts.
TRUSTED_HOST = "wink-trusted-test.example"
TRUSTED_KEYS = ""  # (main fills it in, before the test copy starts)
MISSING_HOST = "wink-missing-test.example"
# Two more sites, for a page that holds a frame from one which points at the other.
FRAME_HOST = "wink-frame-test.example"
VAULT_HOST = "wink-vault-test.example"  # answers over HTTPS and in the clear on its one port (see Either)
VAULT_PORT = 8443
LONE_HOST = "wink-lone-test.example"    # has no HTTPS, and is never shown a page: only sent on
THIRD_HOST = "wink-third-test.example"
# Only the traces section goes to these: one Wink loads as it is (a local name), one it tries over HTTPS first.
TRACE_HOSTS = ("wink-trace-one.test", "wink-trace-two.example")
# Clear Browsing Data for a time: a site used only before it, one first used in it, one used in both.
BEFORE_HOST, DURING_HOST, BOTH_HOST = "wink-before-test.test", "wink-during-test.test", "wink-both-test.test"
NAP_HOST, NAP_WORKER_HOST = "wink-nap-test.test", "wink-nap-worker.test"  # sites of the sleeping tabs' own
# Translate Page's long paragraph: some seconds of the framework's work, for a short one beside it to finish first.
TRANSLATE_LONG = (
    "El pueblo se encuentra en un valle rodeado de montañas cubiertas de pinos.",
    "Cada mañana los pescadores salen al lago antes de que amanezca.",
    "La plaza mayor tiene una fuente de piedra que construyeron hace tres siglos.",
    "Los sábados se celebra un mercado donde se venden frutas, quesos y pan recién hecho.",
    "En invierno la nieve cierra a menudo el único camino que lleva a la ciudad.",
    "La escuela tiene solo dos aulas, pero los niños aprenden a tocar la guitarra.",
    "Durante las fiestas de agosto todo el pueblo baila hasta muy tarde en la calle.",
    "El museo guarda herramientas antiguas que usaban los agricultores de la región.",
    "Muchos turistas vienen en primavera para caminar por los senderos del bosque.",
    "La panadería abre a las seis y su pan de centeno es famoso en toda la comarca.",
    "Junto al río hay un molino viejo que todavía funciona los días de fiesta.",
    "Los ancianos se sientan en los bancos de la plaza para hablar del tiempo.",
    "La iglesia tiene un campanario desde el que se ve todo el valle.",
    "En otoño las hojas de los castaños cubren los caminos de color dorado.",
    "El médico visita el pueblo dos veces por semana y atiende en el ayuntamiento.",
    "Por la noche el cielo está tan oscuro que se pueden ver miles de estrellas.",
    "Algunas familias todavía hacen queso con la leche de sus propias cabras.",
    "El autobús pasa una vez al día y siempre llega con algunos minutos de retraso.",
)
HISTORY_HOSTS = ("wink-history-one.test", "wink-history-two.test")  # the History view's (the first has a subdomain too)
OFTEN_HOSTS = ("wink-often-one.test", "wink-often-two.test", "wink-often-once.test", "wink-often-old.test")  # sites visited often
TASK_FRAME_HOST = "wink-task-frame.test"  # a site whose frame the Task Manager names
REPORT_HOSTS = ("wink-report-one.test", "wink-report-two.test", "wink-report-plain.test", "wink-report-hidden.test",
                "wink-report-off.test", "wink-report-burst.test")  # the Privacy Report's websites
REPORT_TRACKERS = ("google-analytics.com", "googletagmanager.com", "scorecardresearch.com")  # on Wink's block list
RULES = [f"MAP {STRICT_HOST} 127.0.0.1"]  # main adds the rest once the servers have their ports
WEB_PORT = 0
DOOR = None
EAR = None


class Door:
    """A port that takes connections and never says a word: an HTTPS that hangs."""

    def __init__(self):
        self.socket = socket.socket()
        self.socket.bind(("127.0.0.1", 0))
        self.socket.listen(32)
        self.port = self.socket.getsockname()[1]
        self.callers = []
        threading.Thread(target=self.listen, daemon=True).start()

    def listen(self):
        while True:
            try:
                self.callers.append(self.socket.accept()[0])
            except OSError:
                return


class Ear:
    """A port that notes down the name each caller asked for (the server name of a secure
    connection, the Host of a plain one) and hangs up: what the names pointed at it were asked."""

    def __init__(self):
        self.socket = socket.socket()
        self.socket.bind(("127.0.0.1", 0))
        self.socket.listen(16)
        self.port = self.socket.getsockname()[1]
        self.heard = []
        threading.Thread(target=self.listen, daemon=True).start()

    def listen(self):
        while True:
            try:
                caller = self.socket.accept()[0]
            except OSError:
                return
            caller.settimeout(2)
            try:
                self.heard.append(self.name(caller.recv(4096)))
            except OSError:
                self.heard.append("(a caller who said nothing)")
            caller.close()

    @staticmethod
    def name(hello):
        if hello[:1] != b"\x16":  # plain http
            hosts = [line[5:].strip().decode("latin-1") for line in hello.split(b"\r\n") if line.lower().startswith(b"host:")]
            return hosts[0] if hosts else "(plain, no name)"
        try:  # a TLS client hello, down to its server name
            at = 43
            at += 1 + hello[at]  # session id
            at += 2 + int.from_bytes(hello[at:at + 2], "big")  # cipher suites
            at += 1 + hello[at]  # compression methods
            end = at + 2 + int.from_bytes(hello[at:at + 2], "big")
            at += 2
            while at + 4 <= end:
                kind, size = int.from_bytes(hello[at:at + 2], "big"), int.from_bytes(hello[at + 2:at + 4], "big")
                if kind == 0:
                    return hello[at + 9:at + 4 + size].decode("latin-1")
                at += 4 + size
        except IndexError:
            pass
        return "(secure, no name)"


def closed_port():
    """A port nothing listens on: connections to it are refused."""
    probe = socket.socket()
    probe.bind(("127.0.0.1", 0))
    port = probe.getsockname()[1]
    probe.close()
    return port


class Wink:
    def __init__(self):
        os.makedirs(DEBUG)
        os.makedirs(DOWNLOADS)
        self.start()

    def start(self):
        self.launches = getattr(self, "launches", 0) + 1
        env = dict(os.environ, WINK_HOME=os.path.join(WORK, "home"), WINK_DEBUG_DIR=DEBUG, WINK_DEBUG_HEADLESS="1",
                   WINK_MCP_SOCKET="mcp.sock", WINK_DEBUG_DOWNLOADS=DOWNLOADS,
                   WINK_DEBUG_RESOLVER_RULES=", ".join(RULES), WINK_DEBUG_TRUSTED_KEYS=TRUSTED_KEYS,
                   WINK_DEBUG_LANGUAGES="en-US,fr-FR,de-DE")  # the same on every Mac, whatever its own
        env.pop("WINK_HEADLESS", None)
        pid = os.path.join(DEBUG, "pid")
        if os.path.exists(pid):
            os.remove(pid)
        self.process = subprocess.Popen([os.path.join(APP, "Contents", "MacOS", "Wink")], cwd=WORK, env=env,
                                        stdout=subprocess.DEVNULL, stderr=open(os.path.join(WORK, "wink.log"), "ab"))
        deadline = time.time() + 40
        while not os.path.exists(pid):
            if time.time() > deadline or self.process.poll() is not None:
                raise SystemExit("Wink did not start; see " + os.path.join(WORK, "wink.log"))
            time.sleep(0.1)
        deadline = time.time() + 30
        while "browser window:" not in self.state() and time.time() < deadline:  # the first window
            time.sleep(0.1)
        time.sleep(0.5)

    def relaunch(self):
        """Quits and starts again on the same profile, as a user would."""
        self.quit()
        self.start()

    def run(self, *commands):
        """Hands the driver its commands and waits until it has taken them (it removes the file)."""
        target = os.path.join(DEBUG, "commands.txt")
        with open(target + ".new", "w") as f:
            f.write("\n".join(commands) + "\n")
        os.replace(target + ".new", target)
        os.kill(self.process.pid, signal.SIGUSR2)
        deadline = time.time() + 30
        while os.path.exists(target) and time.time() < deadline and self.process.poll() is None:
            time.sleep(0.02)
        time.sleep(0.1)

    def output(self, command, name, timeout=10):
        """Runs a command that answers in a file and returns the answer."""
        path = os.path.join(DEBUG, name)
        if os.path.exists(path):
            os.remove(path)
        self.run(command)
        deadline = time.time() + timeout
        while time.time() < deadline:
            try:
                with open(path) as f:
                    text = f.read()
                if text:
                    return text
            except OSError:
                pass
            time.sleep(0.05)
        return ""

    def state(self):
        return self.output("state", "state.txt")

    def evaluate(self, script):
        return self.output("eval " + script.replace("\n", " "), "eval.txt")

    def wait(self, label, test, timeout=15):
        """Polls the app's state until `test(state)` holds; one check either way."""
        deadline = time.time() + timeout
        state = ""
        while time.time() < deadline:
            state = self.state()
            try:
                if test(state):
                    check(label, True)
                    return state
            except Exception:
                pass
            time.sleep(0.2)
        # (The tab in front and the address bar first: the whole state runs long, and is cut.)
        check(label, False, f"front: {front(state)}\naddress: {address(state)}\n{state}")
        return state

    def quit(self):
        if self.process.poll() is None:
            self.run("quit")
            try:
                self.process.wait(15)
            except subprocess.TimeoutExpired:
                self.process.kill()


def check(label, condition, detail=""):
    print(("ok   " if condition else "FAIL ") + label + ("" if condition else f"\n     {str(detail)[:1500]}"), flush=True)
    if not condition:
        failures.append(label)


def eventually(test, timeout=10.0):
    """Whether `test()` comes to hold in time: for what isn't in the app's state (a file, a list in a file)."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        if test():
            return True
        time.sleep(0.1)
    return bool(test())


def window(state):
    """The part of the state about the window commands go to."""
    blocks = ("\n" + state).split("\nbrowser window:")[1:]
    for block in blocks:
        if " front=true" in block.splitlines()[0]:
            return "browser window:" + block
    return "browser window:" + blocks[0] if blocks else ""


def active(state):
    """The title of the tab in front."""
    head = window(state).splitlines()[:1]
    return head[0].split(" active=", 1)[1].split(" sidebar=", 1)[0] if head else ""


def lines(state, prefix):
    return [line.strip() for line in state.splitlines() if line.strip().startswith(prefix)]


def front(state):
    """The state line of the tab in front."""
    for line in lines(window(state), "tab "):
        if " hidden=false " in line:
            return line
    return ""


def ended(state):
    """How many pages had their process ended because they held on to a tab that was sent elsewhere."""
    return int((lines(state, "pages ended to leave=") or ["=-1"])[0].split("=")[1])


def titles(state):
    """The front window's tabs by title, in order."""
    return [line.split(" title=", 1)[1].split(" owner=", 1)[0] for line in lines(window(state), "tab ")]


def named(listed):
    """A menu's items by name, whether they can be chosen right now or not."""
    return [title[:-len(" (off)")] if title.endswith(" (off)") else title for title in listed]


def after(listed, heading):
    """A menu's items under one heading, up to the next separator."""
    if heading not in listed:
        return []
    rest = listed[listed.index(heading) + 1:]
    return rest[:rest.index("-")] if "-" in rest else rest


def address(state):
    found = lines(window(state), "address ")
    return found[0] if found else ""


def download(state, name):
    """The state line of the newest download called `name`."""
    found = lines(state, f"download {name} ")
    return found[0] if found else ""


def files():
    """What is in the downloads folder: name -> size."""
    return {name: os.path.getsize(os.path.join(DOWNLOADS, name)) for name in sorted(os.listdir(DOWNLOADS))}


def xattr(path, name):
    """A file's extended attribute of that name (None when it has none)."""
    getxattr = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True).getxattr
    getxattr.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int]
    getxattr.restype = ctypes.c_ssize_t
    size = getxattr(path.encode(), name.encode(), None, 0, 0, 0)
    if size < 0:
        return None
    buffer = ctypes.create_string_buffer(size)
    size = getxattr(path.encode(), name.encode(), buffer, size, 0, 0)
    return buffer.raw[:size] if size >= 0 else None


# Listens, as Finder does, for files being downloaded into a folder, and says
# what it hears, a line each: "published|update|gone|cancel <file> <kind>
# <done>/<total>". With "cancel", it presses Finder's ✕ on each, a second on.
LISTENER = r"""
import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
let arguments = CommandLine.arguments
let folder = URL(fileURLWithPath: arguments[1], isDirectory: true)
let cancelling = arguments.count > 3 && arguments[3] == "cancel"
var watching: [NSKeyValueObservation] = []
// As first heard, a file's progress has only its raw keys; after that, it is
// read as Finder would read it (fileURL, fileOperationKind).
func say(_ event: String, _ progress: Progress, typed: Bool = false) {
    let url = typed ? progress.fileURL : progress.userInfo[.fileURLKey] as? URL
    let kind = typed ? progress.fileOperationKind?.rawValue : progress.userInfo[.fileOperationKindKey] as? String
    let named = kind.map { $0 == Progress.FileOperationKind.downloading.rawValue ? "downloading" : $0 } ?? "-"
    print("\(event) \(url?.lastPathComponent ?? "?") \(named) \(progress.completedUnitCount)/\(progress.totalUnitCount)")
}
let token = Progress.addSubscriber(forFileURL: folder) { progress in
    say("published", progress)
    watching.append(progress.observe(\.completedUnitCount) { progress, _ in say("update", progress, typed: true) })
    if cancelling {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { say("cancel", progress); progress.cancel() }
    }
    return { say("gone", progress) }
}
print("listening")
RunLoop.main.run(until: Date().addingTimeInterval(Double(arguments[2]) ?? 30))
Progress.removeSubscriber(token)
"""


def listener():
    """The listener above, built once per run."""
    binary = os.path.join(WORK, "listener")
    if not os.path.exists(binary):
        source = os.path.join(WORK, "listener.swift")
        with open(source, "w") as out:
            out.write(LISTENER)
        subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-Onone", source, "-o", binary],
                       check=True, capture_output=True, timeout=600)
    return binary


sections = []


def section(function):
    sections.append(function)
    return function


@section
def signin(wink, web, secure):
    """A password-protected page asks in a card with a name and a password."""
    wink.run(f"open {web}/protected")
    state = wink.wait("sign-in prompt appears", lambda s: "Sign in to 127.0.0.1" in s)
    prompt = "".join(lines(state, "prompt "))
    check("prompt names the server and quotes its realm", "It says: “Staff only”" in prompt, prompt)
    check("prompt has a name and a password field", "fields=[\"Name\", \"Password\"]" in prompt, prompt)
    check("no warning for a page on this Mac", "isn’t encrypted" not in prompt, prompt)

    wink.run("prompt-fill ada|wrong", "accept")
    state = wink.wait("a wrong password asks again, saying so", lambda s: "wasn’t accepted" in s)
    wink.run("prompt-fill ada|lovelace", "accept")
    wink.wait("the right password opens the page", lambda s: active(s) == "Welcome, ada" and "prompt title" not in s)

    wink.run(f"open {web}/protected")
    wink.wait("signed in for the rest of the session", lambda s: titles(s).count("Welcome, ada") == 2 and "prompt title" not in s)

    # Cancel: the server's own page shows, nothing hangs.
    wink.run("private " + web + "/protected")
    wink.wait("a private window asks on its own", lambda s: len(lines(s, "prompt title=Sign in to 127.0.0.1")) == 1)
    wink.run("deny")
    wink.wait("Cancel shows the server's own answer", lambda s: "title=Not authorized" in s and "prompt title" not in s)
    wink.run("close-window")
    wink.wait("the private window closes", lambda s: "private=true" not in s)

    # What is typed for a site goes to that site and to nobody else. Somebody on the network path can cut a
    # connection to the site's HTTPS and answer on that very port in the clear, in the site's own words.
    vault, there = f"https://{VAULT_HOST}:{VAULT_PORT}", f"{VAULT_HOST}:{VAULT_PORT}"
    signed = "Basic " + base64.b64encode(b"ada:lovelace").decode()
    del Site.vault[:]
    wink.run(f"open {vault}/page/vault")
    wink.wait("(a site with HTTPS: its test certificate has to be accepted by hand", lambda s: "failure=-202" in front(s))
    wink.run("certificate-visit")
    wink.wait(" which it now is)", lambda s: active(s) == "Page vault" and "loading=false" in front(s))
    wink.run(f"navigate {vault}/vault")
    state = wink.wait("a site over HTTPS asks under its name alone", lambda s: len(lines(s, f"prompt title=Sign in to {there} |")) == 1)
    check("with no warning", "isn’t encrypted" not in "".join(lines(state, "prompt ")), lines(state, "prompt "))
    # ...in a frame of a page of theirs (which this engine asks nobody about, while other sites' cookies are kept out),
    wink.run(f"open {web}/frames-vault/http")
    wink.wait("(a page elsewhere frames that port in the clear)", lambda s: active(s) == "Frames the vault" and "loading=false" in front(s))
    check("(and its frame is answered in the clear)", eventually(lambda: ("plain", None) in Site.vault), Site.vault)
    wink.run("close")
    # ...and as a page of its own, once Wink's try at HTTPS for that address has been cut.
    Site.vault_cut = True
    wink.run(f"open http://{there}/vault")
    state = wink.wait("the same name and port answering in the clear gets a card of its own",
                      lambda s: len(lines(s, f"prompt title=Sign in to http://{there} |")) == 1, timeout=25)
    Site.vault_cut = False
    cards = lines(state, "prompt title=Sign in to")
    check("(on its own tab, which is in front)", len(cards) == 1, cards)
    check("which says http, and that the password could be read", bool(cards) and "isn’t encrypted" in cards[0], cards)
    check("while the site's card waits on the site's tab", f'"Sign in to {there}"' in "".join(lines(state, "cards waiting=")),
          lines(state, "cards waiting="))
    wink.run("select-title Page vault")
    state = wink.wait("the site's tab in front shows the site's card", lambda s: active(s) == "Page vault"
                      and len(lines(s, f"prompt title=Sign in to {there} |")) == 1)
    check("(and only it)", len(lines(state, "prompt title=")) == 1, lines(state, "prompt "))
    wink.run("prompt-fill ada|lovelace", "accept")
    state = wink.wait("signing in to the site opens the site", lambda s: "Vault open" in titles(s))
    check("the card in the clear still waits for an answer of its own",
          f'"Sign in to http://{there}"' in "".join(lines(state, "cards waiting=")), lines(state, "cards waiting="))
    wink.run(f"select-title http://{there}/vault")
    wink.wait("(its tab in front, with its card)", lambda s: len(lines(s, f"prompt title=Sign in to http://{there} |")) == 1)
    wink.run("deny")
    wink.wait("(and gets none)", lambda s: "prompt title" not in s and "Sign in" not in "".join(lines(s, "cards waiting=")))
    time.sleep(0.5)
    check("the password went to the site, over HTTPS", ("tls", signed) in Site.vault, Site.vault)
    check("and never out in the clear", [sent for how, sent in Site.vault if how == "plain" and sent] == [], Site.vault)
    wink.run("close", "select-title Vault open", "close")


@section
def credentials(wink, web, secure):
    """A name and password written into an address sign in to the page, and go no further: Wink's own copy of the address has neither."""
    port = web.rsplit(":", 1)[1]
    secret = "cobol-1959"
    members = f"{web}/members"

    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def holding(state):
        return [line.strip()[-110:] for line in state.splitlines() if secret in line]

    def kept():
        """The files of Wink's profile that hold the password."""
        found = []
        for folder, _, names in os.walk(os.path.join(WORK, "home")):
            for name in names:
                path = os.path.join(folder, name)
                try:
                    with open(path, "rb") as f:
                        if secret.encode() in f.read():
                            found.append(os.path.relpath(path, WORK))
                except OSError:
                    pass
        return found

    before = count(wink.state())
    wink.run(f"new-window {web}/page/members-home")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and loaded("Page members-home")(s))
    wink.run(f"navigate http://grace:{secret}@localhost:{port}/members")
    state = wink.wait("a name and password written into an address sign in, with no card to ask",
                      lambda s: loaded("Members, grace")(s) and "prompt title" not in s)
    check("the tab's address goes without them", front(state).endswith(f" http://localhost:{port}/members"), front(state)[-80:])
    wink.run(f"open http://grace:{secret}@127.0.0.1:{port}/members")
    state = wink.wait("(in a new tab too)", lambda s: loaded("Members, grace")(s) and len(titles(s)) == 2
                      and front(s).endswith(" " + members) and "prompt title" not in s)
    check("its address goes without them", front(state).endswith(" " + members), front(state)[-80:])
    check("nothing Wink shows has them, and Handoff offers the page without them",
          holding(state) == [] and f"handoff offered={members} " in state, holding(state))
    wink.run("menu-pick Edit | Copy Page Address")
    copied = wink.output("copied", "copied.txt")
    check("Copy Page Address copies the address without them", copied.startswith(f"text={members} "), copied)
    saved = os.path.join(WORK, "members.mhtml")
    answer = wink.output("save-page " + saved, "savepage.txt", timeout=60)
    with open(saved, encoding="utf-8", errors="replace") as f:
        archive = f.read()
    check("Save Page As names the page without them", answer.startswith("succeeded=true") and secret not in archive
          and f"Snapshot-Content-Location: {members}" in archive, [answer] + [line for line in archive.splitlines() if "Location:" in line])
    os.remove(saved)

    wink.run(f"navigate {web}/page/after-members")
    wink.wait("(on to another page)", loaded("Page after-members"))
    listed = wink.output("history-menu back", "history.txt")
    check("the list behind Back names the page without them", listed == f"Members, grace | {members}", listed)
    wink.run("back")
    wink.wait("Back finds the page still signed in (the engine keeps them for its own page)",
              lambda s: loaded("Members, grace")(s) and "prompt title" not in s and front(s).endswith(" " + members))
    wink.run("close")
    state = wink.wait("(the tab closed)", lambda s: len(titles(s)) == 1)
    check("the closed tab is kept without them", holding(state) == [], holding(state))
    wink.run("reopen")
    wink.wait("and comes back signed in: the engine keeps the sign-in for the site, not the address",
              lambda s: loaded("Members, grace")(s) and "prompt title" not in s and front(s).endswith(" " + members))

    wink.run(f"navigate http://grace:{secret}@127.0.0.1:{closed_port()}/nowhere")
    state = wink.wait("a page that can't load is named without them", lambda s: "failure said=" in window(s) and "loading=false" in front(s))
    check("(nothing in the state has them)", holding(state) == [], holding(state))
    time.sleep(2)  # (the session is written a second after a change)
    check("no file Wink keeps has them: not the session, not history", kept() == [], kept())
    wink.run(f"window {before}", "close-window")
    wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before and "members" not in s)


@section
def certificate(wink, web, secure):
    """A certificate nobody vouches for stops the page, with a way through where one is safe."""
    port = secure.rsplit(":", 1)[1]
    wink.run(f"open {web}/page/one")
    wink.wait("a plain page opens", lambda s: active(s) == "Page one")
    wink.run(f"navigate {secure}/page/secret")
    # (Its button says "Go Back" once the engine's page for the failure has a place in the tab's history,
    # a moment after the warning is up; until then it says "Close Tab", and does that.)
    state = wink.wait("an untrusted certificate stops the page", lambda s: "failure=-202" in front(s) and "back=true" in front(s))
    tab = front(state)
    check("the warning knows the certificate", "subject=Wink Test Server issuer=Wink Test Server" in tab, tab)
    check("a self-signed certificate on a plain site may be passed", "passable=true strict=false" in tab, tab)
    check("the page itself never showed", "Page secret" not in state, state)
    check("the tab is named after the address, not the engine's error page", "/page/secret" in active(state), active(state))

    wink.run("failure-leave")
    wink.wait("Go Back returns to the page before", lambda s: active(s) == "Page one" and "failure=none" in front(s))

    wink.run(f"navigate {secure}/page/secret")
    wink.wait("the warning shows again", lambda s: "failure=-202" in front(s))
    wink.run("certificate-visit")
    state = wink.wait("Visit Anyway opens the page", lambda s: active(s) == "Page secret" and "failure=none" in front(s))
    check("the page stays marked as not secure", "insecure=true" in front(state) and "Not secure" in address(state), state)
    wink.run(f"navigate {secure}/page/two")
    state = wink.wait("the site stays open for the session", lambda s: active(s) == "Page two" and "failure=none" in front(s))
    check("and stays marked", "Not secure" in address(state), address(state))

    # A site that told browsers to insist on HTTPS: no exceptions.
    wink.run(f"open https://{STRICT_HOST}:{port}/page/strict")
    state = wink.wait("an HTTPS-only site is stopped too", lambda s: "failure=-202" in front(s))
    check("with no way through", "passable=false strict=true" in front(state), front(state))
    wink.run("certificate-visit")
    time.sleep(1.5)
    state = wink.state()
    check("asking anyway changes nothing", "failure=-202" in front(state) and "Page strict" not in state, front(state))
    wink.run("failure-leave")
    wink.wait("with nowhere to go back to, the tab closes", lambda s: STRICT_HOST not in s and active(s) == "Page two")

    # Clear Browsing Data forgets the exception.
    wink.run("clear-data")
    time.sleep(1.0)
    wink.run(f"navigate {secure}/page/three")
    wink.wait("clearing browsing data forgets the accepted certificate", lambda s: "failure=-202" in front(s))
    wink.run("certificate-visit")
    wink.wait("accepted once more", lambda s: active(s) == "Page three")

    # The exception lasts until Wink quits, not longer.
    wink.relaunch()
    wink.run(f"open {secure}/page/four")
    wink.wait("after a restart the warning is back", lambda s: "failure=-202" in front(s) and "Page four" not in s, timeout=25)


@section
def downloads(wink, web, secure):
    """Downloads show how they are going, can be held or stopped, and outlive their tab."""
    megabyte = 1024 * 1024
    wink.run(f"open {web}/page/files")
    wink.wait("a page to download from", lambda s: active(s) == "Page files")
    tabs = len(lines(window(wink.state()), "tab "))

    wink.run(f"navigate {web}/report.txt")
    state = wink.wait("a small file arrives", lambda s: "complete=true" in download(s, "report.txt"))
    check("it is in the folder under its own name", files() == {"report.txt": 18}, files())
    check("the tab still shows its page", active(state) == "Page files" and "/page/files" in address(state), address(state))
    check("the list says how big it was and where from", "| 18 bytes · 127.0.0.1" in download(state, "report.txt"),
          download(state, "report.txt"))
    # (Only asked, not chosen: the list is a popover, which a hidden copy never shows.)
    shortcut = wink.output("menu-target View | Downloads (⇧⌘J)", "target.txt")
    check("⇧⌘J shows this list too, Chrome's key for it (as ⌥⌘L does)",
          "target=AppDelegate valid=true" in shortcut and shortcut.endswith(" key=shift+cmd+j"), shortcut)
    wink.run(f"navigate {web}/report.txt")
    wink.wait("a second file of the same name gets its own", lambda s: "complete=true" in download(s, "report 2.txt"))
    check("neither replaced the other", files() == {"report 2.txt": 18, "report.txt": 18}, files())

    # A big one, held halfway by the server.
    Site.release.clear()
    wink.run(f"navigate {web}/slow.bin")
    state = wink.wait("a big file starts arriving", lambda s: f"received={megabyte} " in download(s, "slow.bin"))
    check("while it arrives the file carries a working name", files().get("slow.bin.part") == megabyte
          and "slow.bin" not in files(), files())
    check("the list measures it", " of " in download(state, "slow.bin") and "downloads active=1" in state,
          download(state, "slow.bin"))
    wink.run("download pause")
    wink.wait("it can be held", lambda s: "paused=true" in download(s, "slow.bin") and "· Paused" in download(s, "slow.bin"))
    wink.run("download resume")
    wink.wait("and let go again", lambda s: "paused=false" in download(s, "slow.bin"))

    # Closing the tab it came from must not end it.
    wink.run("close")
    state = wink.wait("its tab closes", lambda s: len(lines(window(s), "tab ")) == tabs - 1)
    time.sleep(1.0)
    state = wink.state()
    check("the download is still alive after its tab closed", "kept views=1" in state
          and "canceled=false" in download(state, "slow.bin") and files().get("slow.bin.part") == megabyte, state)
    Site.release.set()
    state = wink.wait("and finishes", lambda s: "complete=true" in download(s, "slow.bin") and "kept views=0" in s)
    check("the whole file is there under its real name", files().get("slow.bin") == 2 * megabyte
          and "slow.bin.part" not in files(), files())

    # Stopping one removes what had arrived; another try fetches it again.
    wink.run(f"open {web}/page/files")
    wink.wait("a page again", lambda s: active(s) == "Page files")
    Site.release.clear()
    wink.run(f"navigate {web}/slow.bin")
    wink.wait("another big file starts", lambda s: f"received={megabyte} " in download(s, "slow 2.bin"))
    wink.run("download cancel")
    state = wink.wait("it can be stopped", lambda s: "canceled=true" in download(s, "slow 2.bin"))
    check("nothing unfinished is left behind", eventually(lambda: not any("slow 2" in name for name in files())), files())
    check("a stopped download offers another try", "retry=true" in download(state, "slow 2.bin")
          and "| Canceled" in download(state, "slow 2.bin"), download(state, "slow 2.bin"))
    wink.run("download retry")
    wink.wait("another try starts it afresh", lambda s: f"received={megabyte} " in download(s, "slow 2.bin")
              and "canceled=false" in download(s, "slow 2.bin"))
    Site.release.set()
    wink.wait("and this time it finishes", lambda s: "complete=true" in download(s, "slow 2.bin"))
    check("with the whole file", files().get("slow 2.bin") == 2 * megabyte, files())

    # A connection that drops once: Chromium fetches the file again by itself.
    Site.breaks = 1
    wink.run(f"navigate {web}/flaky.bin")
    state = wink.wait("a connection that drops once is mended quietly", lambda s: "complete=true" in download(s, "flaky.bin"), timeout=25)
    check("as one download, one whole file", len(lines(state, "download flaky")) == 1
          and files().get("flaky.bin") == 2 * megabyte and "flaky.bin.part" not in files(), state)

    # One that keeps dropping: the list says so, and another try picks it up.
    Site.breaks = 50
    wink.run(f"navigate {web}/flaky.bin")
    state = wink.wait("a connection that keeps dropping shows as a failure", lambda s: "failed=true" in download(s, "flaky 2.bin"), timeout=40)
    check("in plain words, with another try on offer", "| Failed: " in download(state, "flaky 2.bin")
          and "retry=true" in download(state, "flaky 2.bin"), download(state, "flaky 2.bin"))
    Site.breaks = 0
    wink.run("download retry")
    wink.wait("another try completes it", lambda s: "complete=true" in download(s, "flaky 2.bin"), timeout=25)
    check("and the file is whole", files().get("flaky 2.bin") == 2 * megabyte and "flaky 2.bin.part" not in files(), files())

    # A link that opens a new tab for what turns out to be a file.
    wink.run(f"navigate {web}/files")
    wink.wait("a page with such a link", lambda s: active(s) == "Files")
    before = len(lines(window(wink.state()), "tab "))
    wink.run("gesture document.getElementById('tab').click()")
    state = wink.wait("the file arrives", lambda s: "complete=true" in download(s, "report 3.txt"))
    wink.wait("the empty tab it opened is gone again", lambda s: len(lines(window(s), "tab ")) == before and active(s) == "Files")

    # A private window that closes mid-download.
    Site.release.clear()
    wink.run(f"private {web}/page/private")
    wink.wait("a private window", lambda s: "private=true" in s and active(s) == "Page private")
    wink.run(f"navigate {web}/slow.bin")
    wink.wait("downloads there too", lambda s: f"received={megabyte} " in download(s, "slow 3.bin"))
    wink.run("close-window")
    wink.wait("the window closes", lambda s: "private=true" not in s)
    Site.release.set()
    wink.wait("its download finishes all the same, and then leaves the list (its window is gone)",
              lambda s: not download(s, "slow 3.bin") and "kept views=0" in s and files().get("slow 3.bin") == 2 * megabyte)

    wink.run("downloads-clear")
    state = wink.wait("Clear empties the list", lambda s: not lines(s, "download "))
    check("and leaves the files", files().get("slow 3.bin") == 2 * megabyte and len(files()) == 8, files())

    # Quitting mid-download asks first, and leaves nothing half-done behind.
    Site.release.clear()
    wink.run(f"navigate {web}/slow.bin")
    wink.wait("one more on its way", lambda s: f"received={megabyte} " in download(s, "slow 4.bin"))
    # (A hidden Wink can't put the question on screen: it lands in a file, and the test answers.)
    wink.run("alert-answer Keep Downloading")
    asked = wink.output("quit", "alert.txt").splitlines()
    time.sleep(0.8)
    check("quitting mid-download asks first", asked[:1] == ["A download is still on its way"]
          and "[Keep Downloading]" in asked and "[Quit Anyway]" in asked, asked)
    check("Keep Downloading keeps Wink open and the download going", wink.process.poll() is None
          and "downloads active=1" in wink.state() and files().get("slow 4.bin.part") == megabyte, files())
    wink.quit()  # answered with the other button, Quit Anyway
    time.sleep(0.5)
    check("Quit Anyway quits", wink.process.poll() is not None)
    check("and removes the unfinished file", not any(name.endswith(".part") or "slow 4" in name for name in files()), files())
    Site.release.set()
    wink.start()


@section
def download_origin(wink, web, secure):
    """A downloaded file is marked so macOS checks it before it first opens, and says where it came from, as in Safari and Chrome: never with a name and password, never from a private window."""
    def arrives(before):
        """The file the download adds to the folder, once it is whole."""
        added = []

        def whole():
            added[:] = [name for name in files() if name not in before and not name.endswith(".part")]
            return len(added) == 1
        check("(the file arrives)", eventually(whole, 20), files())
        return os.path.join(DOWNLOADS, added[0]) if added else ""

    def where_from(path):
        record = xattr(path, "com.apple.metadata:kMDItemWhereFroms") if path else None
        return plistlib.loads(record) if record else []

    def marked(path):
        flag = xattr(path, "com.apple.quarantine") if path else None
        return flag is not None and b";Wink;" in flag

    wink.run(f"open {web}/page/origin")
    wink.wait("(a page to download from)", lambda s: active(s) == "Page origin" and "loading=false" in front(s))
    before = set(files())
    wink.run(f"navigate {web}/report.txt")
    path = arrives(before)
    check("a downloaded file is marked as downloaded, so macOS checks it before it first opens", marked(path),
          xattr(path, "com.apple.quarantine") if path else path)
    check("and Finder's Get Info says where it came from", where_from(path) == [f"{web}/report.txt"], where_from(path))

    before = set(files())
    wink.run(f"navigate http://grace:cobol-1959@{web.split('://', 1)[1]}/report.txt")
    path = arrives(before)
    check("a name and password in the address aren't kept with the file", where_from(path) == [f"{web}/report.txt"]
          and b"cobol" not in (xattr(path, "com.apple.metadata:kMDItemWhereFroms") or b""), where_from(path))

    before = set(files())
    wink.run(f"private {web}/page/origin-private")
    wink.wait("(a private window)", lambda s: "private=true" in s and active(s) == "Page origin-private" and "loading=false" in front(s))
    wink.run(f"navigate {web}/report.txt")
    path = arrives(before)
    check("a private window's download is marked too", marked(path), path)
    check("but doesn't say where it came from", where_from(path) == [], where_from(path))
    wink.run("close-window")
    wink.wait("(the private window closed)", lambda s: "private=true" not in s and active(s) == "Page origin")
    wink.run("close")


@section
def finder_progress(wink, web, secure):
    """While a file downloads, Finder shows its progress on it (and the Dock's Downloads stack on the folder), and its ✕ stops it; Wink's Dock icon counts what is on its way. As in Safari and Chrome."""
    megabyte = 1024 * 1024
    heard_file = os.path.join(WORK, "heard.txt")

    def heard():
        if not os.path.exists(heard_file):
            return []
        with open(heard_file) as out:
            return out.read().splitlines()

    def listen(*extra):
        with open(heard_file, "w") as out:
            process = subprocess.Popen([listener(), DOWNLOADS, "40", *extra], stdout=out, stderr=subprocess.STDOUT)
        check("(a program listening for downloads, as Finder does)", eventually(lambda: "listening" in heard(), 15), heard())
        return process

    def stop(process):
        Site.release.set()
        process.kill()
        process.wait()

    def dock(state):
        found = lines(state, "downloads active=")
        return found[0].split(" dock=", 1)[1].split(" ", 1)[0] if found else "?"

    wink.run(f"open {web}/page/finder")
    wink.wait("(a page to download from)", lambda s: active(s) == "Page finder" and "loading=false" in front(s))
    listening = listen()
    try:
        Site.release.clear()
        wink.run(f"navigate {web}/held/finder.bin")
        state = wink.wait("a file on its way, held halfway", lambda s: f"received={megabyte} " in download(s, "finder.bin"))
        check("Finder hears of it as a file being downloaded, under its working name",
              eventually(lambda: any(line.startswith("published finder.bin.part downloading ") for line in heard())), heard())
        check("and how far along it is", eventually(lambda: f"update finder.bin.part downloading {megabyte}/{2 * megabyte}" in heard()),
              heard())
        check("Wink's Dock icon counts it", dock(state) == "1", dock(state))
        Site.release.set()
        wink.wait("(it carries on, and is whole)", lambda s: "complete=true" in download(s, "finder.bin"))
        check("Finder is told it's done", eventually(lambda: any(line.startswith("gone finder.bin.part ") for line in heard())), heard())
        check("and the Dock icon has no number", eventually(lambda: dock(wink.state()) == "-"), dock(wink.state()))
    finally:
        stop(listening)

    listening = listen("cancel")
    try:
        Site.release.clear()
        wink.run(f"navigate {web}/held/finder-stop.bin")
        wink.wait("Finder's ✕ on the file stops the download in Wink", lambda s: "canceled=true" in download(s, "finder-stop.bin"), timeout=15)
        check("(it was Finder's ✕)", any(line.startswith("cancel finder-stop.bin.part ") for line in heard()), heard())
        check("and nothing of it is left", eventually(lambda: not any(name.startswith("finder-stop") for name in files())), files())
        check("(no number on the Dock icon)", eventually(lambda: dock(wink.state()) == "-"), dock(wink.state()))
    finally:
        stop(listening)
    wink.run("close")


@section
def pdf_viewer(wink, web, secure):
    """A PDF opens in the tab, in the engine's viewer, with no Google button in it (Save to Drive, Summarize)."""
    def count(state):
        return state.count("browser window:")

    def shot(clip):
        """The page's pixels in `clip` (x, y, width, height, scale), as rows of (r, g, b)."""
        x, y, width, height, scale = clip
        answer = wink.output("cdp Page.captureScreenshot " + json.dumps(
            {"clip": {"x": x, "y": y, "width": width, "height": height, "scale": scale}}), "cdp.txt", timeout=20)
        if not answer.startswith("ok "):
            return []
        return pixels(base64.b64decode(json.loads(answer[3:])["data"]))

    def buttons():
        """How many buttons the viewer's toolbar shows at its right end (light marks on dark, apart from each other)."""
        width = int(wink.evaluate("innerWidth").split(" ", 1)[1])
        rows = shot((width - 170, 6, 170, 40, 1))
        inked = [any(sum(row[x]) > 480 for row in rows) for x in range(len(rows[0]))] if rows else []
        marks, gap = 0, 99
        for ink in inked:
            if ink and gap >= 8:
                marks += 1
            gap = 0 if ink else gap + 1
        return marks

    def page_drawn():
        """Whether the viewer has drawn a white page (it is dark all round)."""
        size = wink.evaluate("innerWidth + ' ' + innerHeight").split(" ")[1:]
        rows = shot((0, 0, int(size[0]), int(size[1]), 0.125))
        white = sum(1 for row in rows for colour in row if min(colour) > 235)
        return bool(rows) and white > 0.02 * len(rows) * len(rows[0])

    def viewer(title):
        return lambda s: active(s) == title and "loading=false" in front(s) and "failure=none" in front(s)

    before = count(wink.state())
    wink.run(f"new-window {web}/report.pdf")
    wink.wait("a PDF opens in the tab", lambda s: count(s) == before + 1 and viewer("report.pdf")(s))
    check("(as a PDF, not a download)", wink.evaluate("document.contentType") == "ok application/pdf"
          and "downloads active=0" in wink.state(), wink.evaluate("document.contentType"))
    check("the viewer draws its page", eventually(page_drawn, 15))
    check("and its toolbar ends in Download, Print and More, with no Save to Drive", eventually(lambda: buttons() == 3, 10), buttons())
    local = os.path.join(WORK, "kept report.pdf")
    with open(local, "wb") as f:
        f.write(REPORT)
    wink.run("open-file " + local)
    wink.wait("a PDF on this Mac opens in the viewer too", lambda s: viewer("kept report.pdf")(s) and "file://" in front(s))
    check("(and draws its page)", eventually(page_drawn, 15))
    wink.run(f"window {before}", "close-window")
    wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before and "report.pdf" not in s)


@section
def history(wink, web, secure):
    """Back and Forward list the pages further along, and a two-finger swipe goes one page."""
    wink.run(f"open {web}/page/a")
    wink.wait("a first page", lambda s: active(s) == "Page a")
    for name in "bcd":
        wink.run(f"navigate {web}/page/{name}")
        wink.wait(f"then page {name}", lambda s: active(s) == f"Page {name}" and "loading=false" in front(s))

    listed = wink.output("history-menu back", "history.txt").splitlines()
    check("holding Back lists the earlier pages, nearest first",
          [line.split(" | ")[0] for line in listed] == ["Page c", "Page b", "Page a"], listed)
    check("each with its address", listed and listed[0].endswith("/page/c"), listed)
    check("nothing lies ahead yet", wink.output("history-menu forward", "history.txt").strip() == "(empty)")

    wink.run("history-pick back 2")
    wink.wait("picking the third goes straight there", lambda s: active(s) == "Page a" and "back=false forward=true" in front(s))
    listed = wink.output("history-menu forward", "history.txt").splitlines()
    check("Forward then lists the later pages", [line.split(" | ")[0] for line in listed] == ["Page b", "Page c", "Page d"], listed)
    wink.run("history-pick forward 1")
    wink.wait("and picking one lands on it", lambda s: active(s) == "Page c" and "back=true forward=true" in front(s))
    wink.run("reload")
    wink.wait("(the page loaded again)", lambda s: active(s) == "Page c" and "loading=false" in front(s))

    def visits():  # the browsing history Wink keeps, by path: how often each page was visited
        try:
            with sqlite3.connect(f"file:{os.path.join(WORK, 'home', 'state', 'history.sqlite')}?mode=ro", uri=True) as db:
                rows = db.execute("SELECT url, visit_count FROM visits").fetchall()
        except sqlite3.Error:
            return {}
        return {url.replace(web, ""): count for url, count in rows if url.replace(web, "") in expected}

    expected = {"/page/a": 1, "/page/b": 1, "/page/c": 1, "/page/d": 1}
    check("each page is in the history as visited once: Back, Forward and Reload add no visits",
          eventually(lambda: visits() == expected), visits())

    # On page c of a, b, c, d: both ways are open. A two-finger swipe has no fingers here, so
    # the whole gesture is played to Chromium's own recogniser the way a trackpad sends it:
    # two touches land on the page, scroll events follow (the page gets to use them first),
    # the touches travel across, and lift. What the recogniser made of each step comes back.
    wink.run("swipe-setting on")  # whatever this Mac's own "Swipe between pages" says

    def swipe(how):
        time.sleep(0.3)  # a page only just shown, on a slow machine, may not be taking scrolls yet
        return wink.output("swipe-gesture " + how, "swipegesture.txt", timeout=30)

    def stages(trace):
        return [line.split(": ")[1].split()[0] for line in trace.splitlines() if line.startswith(("down:", "moved", "lifted:"))]

    def arrow(trace):  # where the arrow started and ended, from its left edge
        found = [line for line in trace.splitlines() if line.startswith("arrow shown in=RenderWidgetHostViewCocoa ")]
        return [float(part.split("{{")[1].split(",")[0]) for part in found[0].split(" from=")[1].split(" to=")] if found else []

    trace = swipe("back")
    wink.wait("a swipe back goes one page back", lambda s: active(s) == "Page b" and "loading=false" in front(s))
    check("the page is where the Mac sends the touches and the scroll", "page takes trackpad touches=1" in trace
          and "view in the middle of the page=RenderWidgetHostViewCocoa" in trace and "allows swiping=1" in trace, trace)
    check("the page was asked first, and had no use for the scroll",
          "down: pending page-declined=0" in trace and "moved 1/8: potential page-declined=1 overscroll=1" in trace, trace)
    check("the recogniser followed the fingers to the end", stages(trace)[-2:] == ["tracking", "completed"], trace)
    check("with its arrow sliding in from the left", len(arrow(trace)) == 2 and arrow(trace)[0] < arrow(trace)[1] < 0, trace)
    trace = swipe("forward")
    wink.wait("a swipe forward goes one page forward", lambda s: active(s) == "Page c" and "loading=false" in front(s))
    check("its arrow comes in from the right", len(arrow(trace)) == 2 and arrow(trace)[0] > arrow(trace)[1] > 0, trace)
    # (Page c is one a swipe left and another came back to: the engine used to let the first
    # swipe on such a page go by, its earlier scroll never having been closed.)
    trace = swipe("back far=0.03")
    time.sleep(0.5)
    check("a swipe that stops short goes nowhere, though the page it came back to follows it",
          active(wink.state()) == "Page c" and "tracking" in stages(trace), trace)
    trace = swipe("back down=0.3")
    time.sleep(0.5)
    check("fingers going down the trackpad are a scroll, not a swipe", active(wink.state()) == "Page c"
          and "cancelled" in stages(trace) and "tracking" not in stages(trace), trace)

    # A page that scrolls sideways itself (a map, a wide table) keeps the swipe for as long as it can move.
    wink.run(f"navigate {web}/wide")
    wink.wait("a page wider than the window", lambda s: active(s) == "Wide" and "loading=false" in front(s))
    before = wink.output("eval scrollTo(2000, 0); scrollX", "eval.txt")
    trace = swipe("back")
    time.sleep(0.5)
    after = wink.output("eval scrollX", "eval.txt")
    check("scrolled to its middle, the page takes the swipe as a scroll", active(wink.state()) == "Wide"
          and before == "ok 2000" and after.startswith("ok ") and 0 < float(after[3:]) < 2000
          and set(stages(trace)) == {"pending"}, [before, after, trace])
    def at_left_edge():  # (the scroll the page took may still be going: the page is there once it stays there)
        wink.output("eval scrollTo(0, 0); scrollX", "eval.txt")
        time.sleep(0.3)
        return wink.output("eval scrollX", "eval.txt") == "ok 0"

    check("(the page back at its left edge, and staying there)", eventually(at_left_edge), wink.output("eval scrollX", "eval.txt"))
    swipe("back")
    wink.wait("at its left edge, the same swipe goes back", lambda s: active(s) == "Page c" and "loading=false" in front(s))
    swipe("back")
    wink.wait("and again straight after, from the page just returned to", lambda s: active(s) == "Page b" and "loading=false" in front(s))
    swipe("back")
    wink.wait("back at the first page", lambda s: active(s) == "Page a" and "back=false forward=true" in front(s))
    trace = swipe("back")
    time.sleep(0.5)
    check("with nothing behind it, a swipe back does nothing and shows no arrow", active(wink.state()) == "Page a"
          and set(stages(trace)) == {"pending"} and not arrow(trace), trace)

    # Real mouse clicks on the buttons themselves (they do their own mouse tracking, for the hold).
    def button(state, name):
        found = [word for line in lines(window(state), "buttons ") for word in line.split() if word.startswith(name + "=")]
        return found[0].split("=")[1].split(",") if found else ["0", "0", "missing"]

    state = wink.state()
    check("on the first page Back is off and Forward is on", button(state, "Back")[2] == "off" and button(state, "Forward")[2] == "on",
          lines(window(state), "buttons "))
    x, y, _ = button(state, "Forward")
    wink.run(f"click {x} {y}")
    state = wink.wait("a click on Forward goes one page forward", lambda s: active(s) == "Page b" and "loading=false" in front(s))
    x, y, _ = button(state, "Back")
    wink.run(f"click {x} {y}")
    wink.wait("a click on Back goes one page back", lambda s: active(s) == "Page a" and "back=false" in front(s))

    # Holding a button, and pulling down from it. (A hidden Wink has no screen
    # to pop the list up on: it lands in a file, as it would have been shown.)
    def held():
        try:
            with open(os.path.join(DEBUG, "held.txt")) as f:
                return f.read().splitlines()
        except OSError:
            return []

    def forget():
        if os.path.exists(os.path.join(DEBUG, "held.txt")):
            os.remove(os.path.join(DEBUG, "held.txt"))

    later = ["Forward", "Page b", "Page c", "Wide"]
    x, y, _ = button(wink.state(), "Forward")
    x, y = int(x), int(y)
    forget()
    wink.run(f"press {x} {y}")
    check("holding Forward down lists the later pages", eventually(lambda: held() == later), held())
    wink.run(f"release {x} {y}")
    time.sleep(0.5)
    check("and goes nowhere by itself", active(wink.state()) == "Page a")
    forget()
    wink.run(f"press {x} {y}", f"drag {x} {y + 30}", f"release {x} {y}")  # all at once: no time to count as a hold
    check("pulling down from it shows the list at once", eventually(lambda: held() == later), held())
    forget()
    wink.run(f"press {x} {y}", f"drag {x + 300} {y}")
    time.sleep(0.9)
    check("held but moved off the button, nothing is listed", held() == [], held())
    wink.run(f"release {x + 300} {y}")
    time.sleep(0.5)
    check("and letting go there is no click", active(wink.state()) == "Page a")


@section
def bookmarks(wink, web, secure):
    """⌘D keeps the page in front as a bookmark, as in Safari and Chrome: the Bookmarks menu lists it, the address bar finds it, a quit keeps it."""
    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def listed():
        return wink.output("menu Bookmarks", "menubar.txt").splitlines()

    def notice(state):
        found = lines(window(state), "zoom chip=")
        return found[0].split(" notice=", 1)[1].split(" kept=", 1)[0] if found else "?"

    def rows(typed):
        wink.run("address", "address-type " + typed)
        found = wink.wait(f"(suggestions for “{typed}”)", lambda s: "rows=[]" not in address(s) and "dropdown=hidden" not in address(s))
        wink.run("address-key escape")
        return address(found).split(" rows=[", 1)[1].split("] dropdown=", 1)[0]

    def stored(fragment):
        """Whether the profile's database keeps a bookmark whose address holds `fragment`."""
        database = sqlite3.connect(f"file:{os.path.join(WORK, 'home', 'State', 'history.sqlite')}?mode=ro", uri=True)
        try:
            return database.execute("SELECT COUNT(*) FROM bookmarks WHERE url LIKE ?", (f"%{fragment}%",)).fetchone()[0] > 0
        finally:
            database.close()

    before = count(wink.state())
    wink.run(f"new-window {web}/page/keep-me")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and loaded("Page keep-me")(s))
    check("the Bookmarks menu offers to keep the page", [item.removesuffix(" (off)") for item in listed()[:3]] == ["Bookmark This Page", "Bookmark All Tabs…", "Show All Bookmarks"]
          and "Page keep-me" not in listed(), listed())
    answer = wink.output("key d cmd", "key.txt")
    check("⌘D is Bookmark This Page", "item=Bookmark This Page" in answer, answer)
    wink.wait("which keeps it, and says so for a moment", lambda s: notice(s) == "Added to Bookmarks")
    check("the menu then offers to take it away, and lists it", listed()[0] == "Remove Bookmark" and "Page keep-me" in listed(),
          listed())
    check("(kept in the profile)", stored("/page/keep-me"))
    wink.wait("(the word goes again)", lambda s: notice(s) == "-")

    wink.run(f"navigate {web}/page/elsewhere")
    wink.wait("(on to another page)", loaded("Page elsewhere"))
    check("another page isn't one", listed()[0] == "Bookmark This Page" and "Page keep-me" in listed(), listed())
    suggested = rows("keep")
    check("the address bar finds the bookmark", "bookmark:Page keep-me" in suggested, suggested)
    wink.run("menu-pick Bookmarks | Page keep-me")
    wink.wait("choosing it in the Bookmarks menu opens it", loaded("Page keep-me"))

    wink.quit()
    wink.start()
    wink.wait("(Wink again, with this section's window)", lambda s: count(s) == before + 1)
    check("a bookmark stays after a quit", "Page keep-me" in listed(), listed())
    wink.run(f"window {before}")
    wink.wait("(its page in front)", loaded("Page keep-me"))
    wink.run("menu-pick Bookmarks | Remove Bookmark")
    wink.wait("Remove Bookmark takes it away, and says so", lambda s: notice(s) == "Bookmark removed")
    check("the menu no longer lists it", listed()[0] == "Bookmark This Page" and "Page keep-me" not in listed(), listed())
    check("(and the profile doesn't keep it)", not stored("/page/keep-me"))
    wink.run(f"window {before}", "close-window")
    wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before and "keep-me" not in titles(s))


@section
def menus(wink, web, secure):
    """A right click offers what one expects for a link, a picture, a video, a selection, the page."""
    wink.run(f"open {web}/menu")
    wink.wait("a page with things to right-click", lambda s: active(s) == "Menus" and "loading=false" in front(s))
    time.sleep(0.5)

    def menu(target):
        return wink.output("context-menu " + target, "menu.txt").splitlines()

    closing = ["-", "View Page Source", "Inspect"]

    def selected(text, linked=True):  # on a Mac a right click on a link selects its text, as in Chrome
        return (["-", "Copy"] + ([] if linked else ["Copy Link with Highlight"])  # (a link to words, not on a link's)
                + [f"Search the Web for “{text}”", "Ask Wink About Selection"])

    # The Mac's own services for selected words come first, as in Safari (not for a link's words,
    # as in Chrome). The Mac's translation came with macOS 14.4.
    version = subprocess.run(["sw_vers", "-productVersion"], capture_output=True, text=True).stdout.strip()
    translates = tuple(int(part) for part in version.split(".")[:2]) >= (14, 4)

    def looked(text):
        return [f"Look Up “{text}”"] + ([f"Translate “{text}”"] if translates else [])

    link = menu("#link")
    check("a link: open it four ways, download it, copy it", link == [
        "Open Link in New Tab", "Open Link in Background", "Open Link in New Window", "Open Link in Private Window",
        "-", "Download Linked File", "Add Link to Reading List", "Copy Link", "Share Link…"] + selected("a link") + closing, link)
    mail = menu("#mail")
    check("a mail link offers its address, not tabs", mail == ["Copy Email Address"] + selected("mail") + closing, mail)
    script = menu("#script")
    check("a link that only runs a script isn't offered as one", script == looked("script") + selected("script") + closing,
          script)
    local = menu("#local")
    check("a link the page may not follow can only be copied", local == ["Copy Link"] + selected("local") + closing, local)
    image = menu("#image")
    check("a picture: open, save, copy it or its words, share", image == [
        "Open Image in New Tab", "Save Image to Downloads", "Copy Image", "Copy Text from Image", "Copy Image Address",
        "Share Image…"] + closing, image)
    video = menu("#video")
    check("a video: open, download, copy its address", video == ["Open Video in New Tab", "Download Video",
                                                                 "Copy Video Address"] + closing, video)
    wink.evaluate("getSelection().selectAllChildren(document.querySelector('#text'))")
    selection = menu("#text")
    named = "Q&A: some words to select h…"
    check("a selection: look it up, translate it, copy it, or search for it by name",
          selection == looked(named) + selected(named, linked=False) + closing, selection)
    shown = wink.output(f"context-menu #text | Look Up “{named}”", "lookup.txt")
    check("Look Up shows the Mac's panel for words a page's script selected (Chromium knows other ones: not over them)",
          shown == "Q&A: some words to select here\nover the words: no", shown)
    if translates:
        wink.run(f"context-menu #text | Translate “{named}”")
        spot = wink.evaluate("(() => { const r = document.querySelector('#text').getBoundingClientRect(); "
                             "return Math.round(r.left + Math.min(r.width / 2, 20)) + ',' + Math.round(r.top + r.height / 2); })()")
        spot = spot.strip().removeprefix("ok ")
        wink.wait("Translate shows the Mac's translation, pointing at the words right-clicked",
                  lambda s: f"  translation text=Q&A: some words to select here | at={spot} | tab=front" in s)
        wink.run(f"open {web}/page/elsewhere")
        wink.wait("another tab in front: the translation, of a page no longer shown, goes",
                  lambda s: active(s) == "Page elsewhere" and "  translation " not in s)
        wink.run("close")
        wink.wait("the page of menus in front again", lambda s: active(s) == "Menus")
    wink.evaluate("getSelection().removeAllRanges()")
    # A word selected the way a person does it, with a real double-click: once the page is shown again (a tab was
    # just closed in front of it) and the word stays where it is, read twice alike a moment apart.
    wink.wait("(the page of menus shown)", lambda s: active(s) == "Menus" and " title=Menus " in front(s))
    eventually(lambda: wink.evaluate("document.visibilityState") == "ok visible")
    where = ("(() => { const e = document.querySelector('#word'); e.scrollIntoView({block: 'center'}); "
             "const r = e.getBoundingClientRect(); return Math.round(r.left + r.width / 2) + ',' + Math.round(r.top + r.height / 2); })()")
    readings = [wink.evaluate(where)]
    eventually(lambda: readings.append(wink.evaluate(where)) or readings[-1] == readings[-2], timeout=5)
    spot = readings[-1]
    px, py = (int(part) for part in spot.strip().removeprefix("ok ").split(","))
    frame = (lines(window(wink.state()), "root=") or [""])[0].split("content={{")[1].split("}")[0].split(", ")
    wink.run(f"click {int(float(frame[0])) + px} {int(float(frame[1])) + py} 2")
    check("a double-click selects a word", eventually(lambda: wink.evaluate("getSelection().toString()") == "ok serendipity"),
          wink.evaluate("getSelection().toString()"))
    word = menu("#word")
    check("a word: Look Up first", word == looked("serendipity") + selected("serendipity", linked=False) + closing, word)
    shown = wink.output("context-menu #word | Look Up “serendipity”", "lookup.txt")
    check("Look Up shows the Mac's panel over the word itself (here: what it would show)",
          shown == "serendipity\nover the words: 11 characters", shown)
    wink.evaluate("getSelection().removeAllRanges()")
    blank = menu("#blank")
    check("the page itself: back, forward, reload, print, share", blank == [
        "Back (off)", "Forward (off)", "Reload", "-", "Print…", "Share Page…", "Ask Wink About This Page"] + closing, blank)
    field = menu("#field")
    check("a text field keeps the editing menu", "Paste" in " ".join(field) and field[-1] == "Inspect", field)
    wink.evaluate("document.querySelector('#field').select()")
    field = menu("#field")
    check("words selected in a text field: Look Up and Translate, then the editing menu",
          field[:len(looked("typed")) + 1] == looked("typed") + ["-"] and "Paste" in field and field[-1] == "Inspect", field)
    wink.evaluate("document.querySelector('#secret').select()")
    secret = menu("#secret")
    check("...but not in a password field", "Paste" in secret
          and not any(item.startswith(("Look Up", "Translate")) for item in secret), secret)
    wink.evaluate("document.activeElement.blur()")

    def copied(target, item):
        wink.run(f"context-menu {target} | {item}")
        for _ in range(20):
            answer = wink.output("copied", "copied.txt")
            if answer != copied.last:
                break
            time.sleep(0.1)
        copied.last = answer
        return answer

    copied.last = wink.output("copied", "copied.txt")
    check("nothing was copied by looking", copied.last == "text= types= picture=none", copied.last)
    answer = copied("#link", "Copy Link")
    check("Copy Link copies the address", answer.startswith(f"text={web}/page/linked types="), answer)
    answer = copied("#mail", "Copy Email Address")
    check("Copy Email Address copies just the address", answer.startswith("text=ada@example.com types="), answer)
    answer = copied("#local", "Copy Link")
    check("a link that can't be followed copies as written", answer.startswith("text=file:///etc/hosts types="), answer)
    answer = copied("#video", "Copy Video Address")
    check("Copy Video Address copies the file's address", answer.startswith(f"text={web}/clip.mp4 types="), answer)
    answer = copied("#image", "Copy Image")
    check("Copy Image copies the picture itself", "public.png" in answer and "public.tiff" in answer
          and answer.endswith("picture=3x2"), answer)

    # Share: the Mac's picker (here: what it would have shared, and where it would have pointed).
    def clicked(css):  # where the driver's right click lands on an element (it scrolls it to the middle first)
        return wink.evaluate(f"(() => {{ const r = document.querySelector('{css}').getBoundingClientRect(); "
                             "return Math.round(r.left + Math.min(r.width / 2, 20)) + ',' + Math.round(r.top + r.height / 2); })()"
                             ).strip().removeprefix("ok ")

    def from_there(shared, css):  # the picker points at the right click (to the pixel: an inline picture sits between two)
        where = shared.splitlines()[-1].removeprefix("from: page at ").split(",")
        there = clicked(css).split(",")
        return len(where) == 2 and all(abs(int(a) - int(b)) <= 1 for a, b in zip(where, there))

    shared = wink.output("context-menu #link | Share Link…", "shared.txt")
    check("Share Link… shares the link, from where it was right-clicked",
          shared.startswith(f"link {web}/page/linked\nsubject: -\nfrom: page at ") and from_there(shared, "#link"), shared)
    shared = wink.output("context-menu #image | Share Image…", "shared.txt")
    check("Share Image… shares the picture itself",
          shared.startswith("picture 3x2\nsubject: -\nfrom: page at ") and from_there(shared, "#image"), shared)
    shared = wink.output("context-menu #blank | Share Page…", "shared.txt")
    check("Share Page… shares the page's address, its title for a subject",
          shared.startswith(f"link {web}/menu\nsubject: Menus\nfrom: page at ") and from_there(shared, "#blank"), shared)
    local = menu("#local")
    check("a link that can't be followed isn't offered to share", "Share Link…" not in local, local)

    tabs = len(lines(window(wink.state()), "tab "))
    wink.run("context-menu #link | Open Link in Background")
    state = wink.wait("a link opens in the background", lambda s: len(lines(window(s), "tab ")) == tabs + 1
                      and "title=Page linked" in s and active(s) == "Menus")
    files_before = set(files())
    wink.run("context-menu #file | Download Linked File")
    wink.wait("a linked file downloads", lambda s: "complete=true" in "".join(lines(s, "download report")))
    wink.run("context-menu #image | Save Image to Downloads")
    wink.wait("a picture saves to Downloads", lambda s: "complete=true" in download(s, "pixel.png"))
    new = set(files()) - files_before
    check("both files are there", len(new) == 2 and "pixel.png" in new and files()["pixel.png"] == len(PIXEL), new)

    wink.run("context-menu #link | Open Link in New Window")
    wink.wait("a link opens in a new window", lambda s: s.count("browser window:") == 2 and active(s) == "Page linked"
              and "private=true" not in s)
    wink.run("close-window")
    wink.wait("which closes again", lambda s: s.count("browser window:") == 1)
    wink.run("context-menu #link | Open Link in Private Window")
    state = wink.wait("a link opens in a private window", lambda s: "front=true private=true" in s and active(s) == "Page linked")
    there = wink.output("context-menu #next", "menu.txt").splitlines()
    check("from a private window, a new window is private too", "Open Link in New Private Window" in there
          and "Open Link in Private Window" not in there and "Open Link in New Window" not in there, there)
    wink.run("close-window")
    wink.wait("the private window closes", lambda s: "private=true" not in s)
    wink.run("downloads-clear")


@section
def closed(wink, web, secure):
    """A closed tab or window comes back, and the History menu lists what was closed and visited."""
    def menu(name):
        return wink.output("menu " + name, "menubar.txt").splitlines()

    wink.run(f"open {web}/page/one")
    wink.wait("a tab", lambda s: active(s) == "Page one" and "loading=false" in front(s))
    wink.run(f"open {web}/page/two")
    wink.wait("and a second", lambda s: active(s) == "Page two" and "loading=false" in front(s))
    wink.run(f"open {web}/page/last")
    before = titles(wink.wait("and a third", lambda s: active(s) == "Page last" and "loading=false" in front(s)))
    wink.run("select-title Page two")
    wink.wait("the middle one in front", lambda s: active(s) == "Page two")
    wink.run("close")
    wink.wait("closing it", lambda s: "Page two" not in titles(s))
    check("File offers to reopen the closed tab", "Reopen Closed Tab" in menu("File"), menu("File"))
    listed = menu("History")
    check("History lists it first under Recently Closed", after(listed, "[Recently Closed]")[:1] == ["Page two"], listed)
    check("above its lists the History menu keeps its commands",
          named(listed[:5]) == ["Back", "Forward", "-", "Show All History", "Clear Browsing Data…"], listed)
    check("a page that never loaded is not in the history", "Privacy error" not in listed
          and not any("/page/secret" in row or "/page/strict" in row for row in listed), listed)
    wink.run("reopen")
    state = wink.wait("⇧⌘T brings it back", lambda s: active(s) == "Page two" and "loading=false" in front(s))
    check("to the place it had among the tabs", titles(state) == before, (titles(state), before))
    check("and it is no longer listed as closed", "Page two" not in after(menu("History"), "[Recently Closed]"))

    wink.run(f"new-window {web}/page/three")
    wink.wait("a second window", lambda s: s.count("browser window:") == 2 and active(s) == "Page three"
              and "loading=false" in front(s))
    wink.run(f"open {web}/page/four")
    wink.wait("with two tabs", lambda s: active(s) == "Page four" and "loading=false" in front(s))
    wink.run("close-window")
    wink.wait("closing the window", lambda s: s.count("browser window:") == 1)
    check("File now offers to reopen the window", "Reopen Closed Window" in menu("File"), menu("File"))
    listed = menu("History")
    check("History lists the window as one entry", after(listed, "[Recently Closed]")[:1] == ["Page four and 1 other tab"], listed)
    wink.run("menu-pick History | Page four and 1 other tab")
    state = wink.wait("choosing it brings the window back", lambda s: s.count("browser window:") == 2
                      and active(s) == "Page four" and "loading=false" in front(s))
    check("with both its tabs, in order", titles(state) == ["Page three", "Page four"], titles(state))
    wink.run("close-window")
    wink.wait("closed once more", lambda s: s.count("browser window:") == 1)
    wink.run("reopen")
    state = wink.wait("⇧⌘T brings a window back too", lambda s: s.count("browser window:") == 2 and active(s) == "Page four")
    check("again with both tabs", titles(state) == ["Page three", "Page four"], titles(state))
    wink.run("close-window")
    wink.wait("and closed for good", lambda s: s.count("browser window:") == 1)
    wink.wait("a closed window leaves memory, views and all", lambda s: "windows open=1 in memory=1" in s)

    wink.run(f"private {web}/page/secret")
    wink.wait("a private window", lambda s: "front=true private=true" in s and active(s) == "Page secret"
              and "loading=false" in front(s))
    wink.run(f"open {web}/page/hidden")
    wink.wait("with a second private tab", lambda s: active(s) == "Page hidden" and "loading=false" in front(s))
    wink.run("close")
    wink.wait("one private tab closed", lambda s: "Page hidden" not in titles(s))
    wink.run("close-window")
    wink.wait("then the private window", lambda s: "private=true" not in s)
    listed = menu("History")
    check("nothing private is listed as closed or visited", not any("secret" in line or "hidden" in line for line in listed), listed)
    visited = after(listed, "[Recently Visited]")
    check("History lists the pages visited lately, latest first", visited[:1] == ["Page four"]
          and {"Page one", "Page two", "Page three", "Page last"} <= set(visited), visited)

    count = len(titles(wink.state()))
    wink.run("menu-pick History | Page one")
    state = wink.wait("choosing a visited page opens it in the tab on screen", lambda s: active(s) == "Page one"
                      and "loading=false" in front(s))
    check("not in a new tab", len(titles(state)) == count, titles(state))

    wink.run("clear-data")
    listed = menu("History")
    check("Clear Browsing Data empties both lists", named(listed) == ["Back", "Forward", "-", "Show All History", "Clear Browsing Data…"], listed)
    check("and there is nothing to reopen", "Reopen Closed Tab (off)" in menu("File"), menu("File"))


@section
def windows(wink, web, secure):
    """A tab moves to a window of its own, its page as it is, and the windows merge back into one."""
    def menu(name):
        return wink.output(f"menu {name}", "menubar.txt").splitlines()

    def count(state):
        return state.count("browser window:")

    def blocks(state):  # each window's part of the state, the front one's first line marked " front=true"
        return ["browser window:" + block for block in ("\n" + state).split("\nbrowser window:")[1:]]

    def kept():
        return wink.evaluate("window.kept").strip()

    def frame(state):  # the front window's frame: x, y (from the screen's bottom), width, height
        found = re.search(r" frame=\{\{([-\d.]+), ([-\d.]+)\}, \{([-\d.]+), ([-\d.]+)\}\}", window(state).splitlines()[0])
        return tuple(float(n) for n in found.groups()) if found else None

    wink.run(f"open {web}/page/one")
    wink.wait("a page", lambda s: active(s) == "Page one" and "loading=false" in front(s))
    wink.run(f"navigate {web}/page/two")
    wink.wait("then another in the same tab", lambda s: active(s) == "Page two" and "back=true" in front(s)
              and "loading=false" in front(s))
    wink.evaluate("window.kept = 'still here'; 1")
    wink.run(f"open {web}/page/three")
    wink.wait("and a second tab", lambda s: active(s) == "Page three" and "loading=false" in front(s))
    listed = menu("Window")
    check("Window offers to move a tab to a new window; with no other window there is nothing to merge",
          "Move Tab to New Window" in listed and "Merge All Windows (off)" in listed, listed)
    wink.run("select-title Page two")
    state = wink.wait("(the first tab in front again)", lambda s: active(s) == "Page two")
    before, was = count(state), frame(state)
    wink.run("menu-pick Window | Move Tab to New Window")
    state = wink.wait("Move Tab to New Window: the tab in a window of its own, in front",
                      lambda s: count(s) == before + 1 and active(s) == "Page two" and titles(s) == ["Page two"])
    now = frame(state)
    check("as big as the window it came from, a step down and to the right of it",
          was and now and now == (was[0] + 24, was[1] - 24, was[2], was[3]), (was, now))
    check("its page is the very same, not loaded again", kept() == "ok still here", kept())
    check("its history came along", "back=true" in front(state), front(state))
    left = [block for block in blocks(state) if " front=true" not in block.splitlines()[0]]
    check("the window it left shows its other tab", any(" active=Page three " in block.splitlines()[0] for block in left),
          [block.splitlines()[0] for block in left])
    wink.run("back")
    wink.wait("and it goes back, in its new window", lambda s: active(s) == "Page one" and titles(s) == ["Page one"])
    wink.run("forward")
    wink.wait("(and forward again)", lambda s: active(s) == "Page two" and "loading=false" in front(s))
    listed = menu("Window")
    check("a window's only tab can't move to a new window (it has one); now there is a window to merge",
          "Move Tab to New Window (off)" in listed and "Merge All Windows" in listed, listed)

    gone = after(menu("History"), "[Recently Closed]")
    wink.run("menu-pick Window | Merge All Windows")
    state = wink.wait("Merge All Windows: the other window's tabs come here, after this one's, and it goes",
                      lambda s: count(s) == before and titles(s)[:1] == ["Page two"] and "Page three" in titles(s))
    check("the tab in front stays in front, its page the same", active(state) == "Page two" and kept() == "ok still here",
          (active(state), kept()))
    check("the window that went isn't listed as a closed one: nothing was closed",
          after(menu("History"), "[Recently Closed]") == gone, after(menu("History"), "[Recently Closed]"))

    # A window that fills its screen: the new one can't step down and to the right, and doesn't run off the screen.
    wink.run(f"open {web}/page/four")
    wink.wait("(a second tab again)", lambda s: active(s) == "Page four" and titles(s)[-1:] == ["Page four"])
    wink.run("window-frame fill")
    filled = frame(wink.wait("(the window fills its screen)", lambda s: frame(s) and frame(s) != was))
    wink.run("menu-pick Window | Move Tab to New Window")
    state = wink.wait("(the tab of a window that fills its screen moves too)",
                      lambda s: count(s) == before + 1 and titles(s) == ["Page four"])
    check("and its window stays on the screen, at its top left", frame(state) == filled, (filled, frame(state)))
    wink.run("menu-pick Window | Merge All Windows")
    wink.wait("(merged again)", lambda s: count(s) == before and "Page four" in titles(s))
    wink.run("select-title Page four", "close")
    wink.wait("(that tab closed)", lambda s: "Page four" not in titles(s))

    # Merging wakes no sleeping tab (a window that goes doesn't put another of its tabs in front first).
    def sleeping(state):
        return sorted(line.split(" title=", 1)[1].split(" owner=", 1)[0] for line in lines(state, "tab ") if " asleep=true " in line)

    for name in ("nap-one", "nap-two", "nap-three"):
        wink.run(f"open {web}/page/{name}")
        wink.wait(f"(a tab: {name})", lambda s: active(s) == f"Page {name}" and "loading=false" in front(s))
    wink.run("menu-pick Window | Move Tab to New Window")
    state = wink.wait("(the last of them in a window of its own)", lambda s: count(s) == before + 1 and titles(s) == ["Page nap-three"])
    # In the window it left, the first in front and the second asleep after it: the one in front goes first.
    here = next(i for i, block in enumerate(blocks(state)) if "title=Page nap-one " in block)
    there = next(i for i, block in enumerate(blocks(state)) if " front=true" in block.splitlines()[0])
    # (Only that tab: the tabs earlier sections left here stay as they are, awake.)
    wink.run(f"window {here}", "select-title Page nap-one", "sleep-now Page nap-two", f"window {there}")
    asleep = wink.wait("(the tab after the one in front, asleep)", lambda s: "Page nap-two" in sleeping(s)
                       and titles(s) == ["Page nap-three"])
    wink.run("menu-pick Window | Merge All Windows")
    state = wink.wait("(merged again)", lambda s: count(s) == before and "Page nap-one" in titles(s) and "Page nap-two" in titles(s))
    check("merging wakes no sleeping tab", set(sleeping(asleep)) <= set(sleeping(state)), (sleeping(asleep), sleeping(state)))
    for name in ("nap-one", "nap-two", "nap-three"):
        wink.run(f"select-title Page {name}", "close")
    wink.wait("(those tabs closed)", lambda s: not any(title.startswith("Page nap-") for title in titles(s)))

    # A tab whose page is asking something stays where its question is.
    wink.run("select-title Page three")
    wink.wait("(the other tab in front)", lambda s: active(s) == "Page three")
    wink.evaluate("setTimeout(() => { alert('Wait for me.'); document.title = 'answered' }, 30); 1")
    wink.wait("its page asks something", lambda s: "message=Wait for me. |" in s)
    check("while it waits for an answer, its tab can't move", "Move Tab to New Window (off)" in menu("Window"), menu("Window"))
    wink.run("return")
    wink.wait("(answered)", lambda s: active(s) == "answered" and "message=Wait for me. |" not in s)
    check("answered, it can", "Move Tab to New Window" in menu("Window"), menu("Window"))
    # (Its tab closes, and "Page two" stays: the merges put it before the tabs earlier sections left, so closing it
    # would put one of those in front, which may be asleep: woken, a page that wants a password would ask again.)
    wink.run("close")
    wink.wait("(its tab closed)", lambda s: "answered" not in titles(s) and active(s) != "answered")

    # A private tab: its new window is private, and shares its session.
    wink.run(f"private {web}/page/secret-one")
    wink.wait("a private window", lambda s: "front=true private=true" in s and active(s) == "Page secret-one"
              and "loading=false" in front(s))
    wink.evaluate("document.cookie = 'kept=private-one'; 1")
    wink.run(f"open {web}/page/secret-two")
    wink.wait("with a second tab", lambda s: active(s) == "Page secret-two" and "loading=false" in front(s))
    wink.run("select-title Page secret-one", "menu-pick Window | Move Tab to New Window")
    state = wink.wait("a private tab moves to a private window of its own",
                      lambda s: "front=true private=true" in s and titles(s) == ["Page secret-one"]
                      and s.count("private=true") == 2)
    wink.run(f"open {web}/page/secret-three")
    wink.wait("(a new tab in that window)", lambda s: active(s) == "Page secret-three" and "loading=false" in front(s))
    check("whose new tabs share the private session it came with",
          "kept=private-one" in wink.evaluate("document.cookie"), wink.evaluate("document.cookie"))
    wink.run("menu-pick Window | Merge All Windows")
    state = wink.wait("private windows merge with private windows",
                      lambda s: s.count("private=true") == 1 and sorted(titles(s)) == ["Page secret-one", "Page secret-three", "Page secret-two"])
    check("and the ordinary window is left as it was", count(state) == before + 1, count(state))
    wink.run("close-window")
    wink.wait("(the private window closed)", lambda s: "private=true" not in s and count(s) == before)
    wink.run("window-frame {{%g, %g}, {%g, %g}}" % was)  # (the sections after this one find the window as it was)
    state = wink.wait("(the window as big as it was)", lambda s: frame(s) == was)
    check("no card is left over in any window", not lines(state, "prompt "), lines(state, "prompt "))


@section
def offline(wink, web, secure):
    """A page that can't load says why, and loads by itself once it can."""
    offline = '{"offline": %s, "latency": 0, "downloadThroughput": -1, "uploadThroughput": -1}'
    wink.run(f"open {web}/page/before")
    state = wink.wait("a page", lambda s: active(s) == "Page before" and "loading=false" in front(s))
    check("the window carries the page's name", any(line.startswith("window ") and " title=Page before class=" in line
                                                    for line in state.splitlines()), lines(state, "window "))

    # The tab's own network goes (Chromium's switch for it), and so does the Mac's.
    wink.run("cdp Network.enable {}", "cdp Network.emulateNetworkConditions " + offline % "true", "network offline")
    time.sleep(0.5)
    asked = Site.hits.get("/page/later", 0)
    wink.run(f"navigate {web}/page/later")
    state = wink.wait("without a network the page fails", lambda s: "failure=-106" in front(s))
    told = lines(window(state), "failure page:")
    check("and says so, with a promise", told == ["failure page: You’re offline | Wink will load this page as soon as you’re back online."], told)
    check("the tab is named after the address meanwhile", active(state).endswith("/page/later"), active(state))

    # Chromium tries the page on screen again by itself, as soon as its network returns; a tab in the background
    # it leaves alone. So: the tab goes to the background, its network returns, and only then does the Mac's.
    time.sleep(1.5)
    wink.run(f"open {web}/page/elsewhere")
    wink.wait("another tab in front", lambda s: active(s) == "Page elsewhere" and "loading=false" in front(s))
    wink.run(f"cdp @{web}/page/later Network.emulateNetworkConditions " + offline % "false")
    time.sleep(2.0)
    state = wink.state()
    check("offline, nothing asks for the page", Site.hits.get("/page/later", 0) == asked and "Page later" not in titles(state),
          (Site.hits.get("/page/later", 0), titles(state)))
    wink.run("network online")
    state = wink.wait("back online the page loads by itself, in the background",
                      lambda s: "Page later" in titles(s) and active(s) == "Page elsewhere")
    check("asked for once", Site.hits.get("/page/later", 0) == asked + 1, Site.hits.get("/page/later", 0))

    # A site that hangs up: the page says so, and comes back by itself once the site answers.
    Site.dropping = True
    wink.run(f"navigate {web}/drop")
    state = wink.wait("a site that hangs up fails differently", lambda s: "failure=-324" in front(s))
    told = lines(window(state), "failure page:")
    check("and is described as such", told and told[0].startswith("failure page: The connection was interrupted | 127.0.0.1 closed"), told)
    Site.dropping = False
    wink.wait("once the site answers the page loads by itself", lambda s: active(s) == "Page mended" and "failure=none" in front(s),
              timeout=40)

    # A site that answers with an error and no page of its own: the page says which, in words.
    for status, title in ((404, "Page not found"), (403, "127.0.0.1 won’t show this page"),
                          (503, "127.0.0.1 isn’t working right now"), (418, "127.0.0.1 couldn’t show this page")):
        wink.run(f"navigate {web}/bare/{status}")
        state = wink.wait(f"an error {status} with no page to it fails", lambda s: "failure=-379" in front(s) and f"/bare/{status}" in front(s))
        told = lines(window(state), "failure page:")
        check("and is put in words", bool(told) and told[0].startswith(f"failure page: {title} | "), told)
        said = lines(window(state), "failure said=")
        check("with the number, for whoever wants it", bool(said) and said[0].startswith(f"failure said=HTTP {status} of="), said)
    wink.run(f"navigate {web}/own/404")
    wink.wait("a site's own error page is shown as it is", lambda s: active(s) == "Their own error page" and "failure=none" in front(s))


@section
def https(wink, web, secure):
    """A name typed without https:// tries HTTPS first, and plain http only where the site has none."""
    def typed(text):
        wink.run("address", "address-type " + text, "address-key enter")

    def plainly(host):  # what was asked of that name in the clear
        return [path for port, name, path in Site.seen if name == host and port == WEB_PORT and path != "/favicon.ico"]

    wink.run(f"open {web}/page/start")
    wink.wait("a page to start from", lambda s: active(s) == "Page start" and "loading=false" in front(s))

    # A site with no HTTPS at all: nothing answers on its secure port.
    typed(f"{PLAIN_HOST}/page/plain")
    state = wink.wait("a typed name whose site has no HTTPS opens all the same",
                      lambda s: active(s) == "Page plain" and "loading=false" in front(s))
    check("as plain http, and the bar says so", front(state).endswith(f"http://{PLAIN_HOST}/page/plain")
          and "Not secure" in address(state), state)
    wink.run("back")
    wink.wait("Back from it returns to the page before, not to the try that failed",
              lambda s: active(s) == "Page start" and "failure=none" in front(s) and "loading=false" in front(s))
    wink.run("forward")
    wink.wait("and Forward to it again", lambda s: active(s) == "Page plain" and "forward=false" in front(s) and "loading=false" in front(s))
    wink.run(f"open-typed {PLAIN_HOST}/page/plain-two")
    wink.wait("the same in a new tab", lambda s: active(s) == "Page plain-two" and "loading=false" in front(s))
    wink.run("close")

    # A site whose HTTPS takes the connection and then says nothing.
    knocks = len(DOOR.callers)
    began = time.time()
    typed(f"{SILENT_HOST}/page/silent")
    time.sleep(1.0)
    state = wink.state()
    check("HTTPS is tried first, and nothing is asked in the clear meanwhile",
          len(DOOR.callers) > knocks and plainly(SILENT_HOST) == [], (len(DOOR.callers), plainly(SILENT_HOST)))
    check("the bar shows the name as typed, without a warning", "Not secure" not in address(state)
          and "loading=true" in front(state) and front(state).endswith(f"https://{SILENT_HOST}/page/silent"), state)
    state = wink.wait("after three seconds of silence the page loads as plain http",
                      lambda s: active(s) == "Page silent" and "loading=false" in front(s), timeout=12)
    waited = time.time() - began
    check("in about that time, not the engine's half minute", 2.5 < waited < 8, waited)
    check("marked as not secure", "Not secure" in address(state), address(state))
    knocks = len(DOOR.callers)
    typed(f"{SILENT_HOST}/page/again")
    wink.wait("the next visit doesn't wait again", lambda s: active(s) == "Page again" and "loading=false" in front(s), timeout=2.5)
    check("it goes straight to plain http, until Wink quits", len(DOOR.callers) == knocks, len(DOOR.callers))

    # HTTPS that was asked for is HTTPS or nothing.
    typed(f"https://{PLAIN_HOST}/page/asked")
    state = wink.wait("an address typed with https:// is never downgraded", lambda s: "failure=-102" in front(s))
    check("the page that didn't come says why", any("refused to connect" in line for line in lines(window(state), "failure page:")),
          lines(window(state), "failure page:"))

    # A name that doesn't exist: plain http would fail the same way.
    typed(f"{MISSING_HOST}/somewhere")
    state = wink.wait("a name that doesn't exist fails as typed", lambda s: "failure=-105" in front(s))
    check("with no try in the clear", front(state).endswith(f"https://{MISSING_HOST}/somewhere"), front(state))

    # A certificate nobody signed, on a name typed bare: nobody asked for HTTPS, so the plain site opens.
    typed(f"{UNSIGNED_HOST}/page/unsigned")
    state = wink.wait("a typed name whose HTTPS has a bad certificate opens as plain http",
                      lambda s: active(s) == "Page unsigned" and "loading=false" in front(s))
    check("marked as not secure, with no warning in the way", "failure=none" in front(state)
          and "Not secure" in address(state), state)

    # A site that demands HTTPS (HSTS) gets no such leniency, typed bare or not.
    typed(f"{STRICT_HOST}/page/demanding")
    state = wink.wait("a site that demands HTTPS is stopped at its bad certificate, even typed bare",
                      lambda s: "failure=-202" in front(s) and "passable=false strict=true" in front(s), timeout=10)
    check("and nothing was asked of it in the clear", plainly(STRICT_HOST) == [], plainly(STRICT_HOST))

    # A site that does have HTTPS is never asked in the clear.
    wink.run(f"navigate https://{SECURE_HOST}/page/first")
    wink.wait("(a site with HTTPS: its test certificate has to be accepted by hand", lambda s: "failure=-202" in front(s))
    wink.run("certificate-visit")
    wink.wait(" which it now is)", lambda s: active(s) == "Page first" and "loading=false" in front(s))
    typed(f"{SECURE_HOST}/page/typed")
    state = wink.wait("a typed name whose site has HTTPS opens over HTTPS",
                      lambda s: active(s) == "Page typed" and "loading=false" in front(s))
    check("and nothing was asked of it in the clear", plainly(SECURE_HOST) == []
          and front(state).endswith(f"https://{SECURE_HOST}/page/typed"), (plainly(SECURE_HOST), front(state)))

    # Certificate warnings, several in a row. After a refused certificate the
    # engine used to ask a Google server, in the clear, whether the Wi-Fi
    # wants a sign-in, and to hold every warning that followed another within
    # twenty seconds back for three, waiting to hear. The question is switched
    # off, and the engine made to forget it ever wanted to ask.
    took = []
    for n in range(1, 5):
        began = time.time()
        wink.run(f"navigate https://{UNSIGNED_HOST}/page/w{n}")
        wink.wait(f"warning {n} of four in a row", lambda s: "failure=-202" in front(s) and front(s).endswith(f"/page/w{n}"), timeout=8)
        took.append(round(time.time() - began, 1))
    check("each within two seconds", max(took) < 2.0, took)
    typed(f"{PLAIN_HOST}/page/onward")
    wink.wait("an address typed over a warning goes there", lambda s: active(s) == "Page onward" and "failure=none" in front(s))
    time.sleep(1.0)
    others = sorted({name for _, name, _ in Site.seen if "gstatic" in name or "google" in name})
    check("and nobody else was asked anything about the network", others == [], others)
    with open(os.path.join(WORK, "wink.log"), errors="replace") as f:
        refused = [line.split("[wink] ", 1)[1].strip() for line in f if "[wink] preference" in line]
    check("the engine took every setting Wink gives it", refused == [], refused)



@section
def click_ids(wink, web, secure):
    """A page comes without the click identifiers ad networks add to links to follow a person from site to site (fbclid, gclid…), as in Safari, Firefox and Brave, even by way of a redirect; campaign tags and the rest stay, and everything stays with the shield down."""
    def echoed(query):
        return lambda s: active(s) == f"Echo {query}" and "loading=false" in front(s)

    def shown(state):
        return front(state).rsplit(" ", 1)[1]

    wink.run(f"open {web}/echo?a=1&fbclid=IwAR0x&b=2#part")
    state = wink.wait("a click identifier never reaches the site", echoed("a=1&b=2"))
    check("nor the address: the rest of it is as written", shown(state) == f"{web}/echo?a=1&b=2#part", shown(state))
    wink.run(f"navigate {web}/echo?gclid=Cj0K&utm_source=news&MSCLKID=9")
    state = wink.wait("whatever the network, and the case it's written in; campaign tags stay", echoed("utm_source=news"))
    wink.run(f"navigate {web}/bounce?to=" + urllib.parse.quote(f"{web}/echo?id=7&ttclid=E.C.P"))
    state = wink.wait("one added on the way, by a redirect, comes out there", echoed("id=7"))
    check("(the page's address has none either)", shown(state) == f"{web}/echo?id=7", shown(state))
    wink.run("gesture var a = document.createElement('a'); a.href = '/echo?k=2&_hsenc=p2ANqtz'; document.body.append(a); a.click(); 1")
    wink.wait("a link the page itself leads to, too", echoed("k=2"))
    wink.run(f"navigate {web}/echo?fbclid=")
    state = wink.wait("an address with nothing else in its query loses the question mark", echoed("-"))
    check("(as written, without it)", shown(state) == f"{web}/echo", shown(state))

    wink.run("shields off")
    wink.run(f"navigate {web}/echo?fbclid=IwAR0x")
    wink.wait("with the shield down for the site, its address is left alone", echoed("fbclid=IwAR0x"))
    wink.run("shields on")
    wink.run(f"navigate {web}/echo?fbclid=IwAR0x&x=1")
    wink.wait("(and with it up again, taken out again)", echoed("x=1"))
    wink.run("address", f"address-type {PLAIN_HOST}/echo?fbclid=IwAR0x&k=1", "address-key enter")
    state = wink.wait("a name typed with one is tried over HTTPS first and then plainly, without it all the way", echoed("k=1"))
    check("(as plain http, the site having nothing else)", shown(state) == f"http://{PLAIN_HOST}/echo?k=1", shown(state))
    wink.run("close")


@section
def menubar(wink, web, secure):
    """The menu bar offers what a Mac browser's does, and greys out what can't be done."""
    def menu(name):
        return wink.output("menu " + name, "menubar.txt").splitlines()

    def find(state):
        return (lines(window(state), "find ") or [""])[0]

    wink.run(f"open {web}/page/menu-one")
    wink.wait("a page", lambda s: active(s) == "Page menu-one" and "loading=false" in front(s))
    wink.run(f"navigate {web}/page/menu-two")
    wink.wait("and one after it", lambda s: active(s) == "Page menu-two" and "back=true forward=false" in front(s)
              and "loading=false" in front(s))

    file, edit, view, helps = menu("File"), menu("Edit"), menu("View"), menu("Help")
    check("File opens files, saves the page, exports a PDF, shares and prints",
          all(title in file for title in ("Open File…", "Save Page As…", "Export as PDF…", "Share…", "Print…")), file)
    shared = wink.output("menu-pick File | Share…", "shared.txt").splitlines()
    check("File › Share… shares the page in front, its title for a subject, from the address bar",
          shared[:2] == [f"link {web}/page/menu-two", "subject: Page menu-two"] and shared[2:3] != []
          and shared[2].startswith("from: address bar at "), shared)
    check("Edit searches for what is selected", "Use Selection for Find" in edit and "Find Next" in edit, edit)
    check("View shows a page's source", "View Page Source" in view, view)
    check("Help leads to the guide, the shortcuts, privacy and a place to report problems",
          helps == ["Wink Help", "Keyboard Shortcuts", "What Wink Keeps Private", "-", "Report a Problem…"], helps)
    for name in ("File", "Edit", "View", "Window", "Help"):
        commands = [title.replace(" (off)", "") for title in menu(name) if title != "-" and not title.startswith("[")]
        check(f"{name} lists each command once", len(commands) == len(set(commands)),
              sorted(title for title in set(commands) if commands.count(title) > 1))

    past = menu("History")
    check("with a page behind and none ahead, Back is on and Forward is off", "Back" in past and "Forward (off)" in past, past[:3])
    check("Stop is off when nothing is loading", "Stop (off)" in view and "Reload Page" in view, view)
    wink.run("open ")
    wink.wait("a new, empty tab", lambda s: active(s) == "New Tab")
    file, view, past = menu("File"), menu("View"), menu("History")
    check("with no page there is nothing to print, save, export, reload or look into",
          all(title + " (off)" in file for title in ("Save Page As…", "Export as PDF…", "Share…", "Print…"))
          and all(title + " (off)" in view for title in ("Reload Page", "View Page Source", "Zoom In", "Developer Tools")), (file, view))
    check("or to go back to", "Back (off)" in past and "Forward (off)" in past, past[:3])
    check("while a new tab or window is always on offer", "New Tab" in file and "New Window" in file and "Close Tab" in file, file)
    wink.run("close")
    wink.wait("(the empty tab is closed again)", lambda s: active(s) == "Page menu-two")

    # One command, two shortcuts: the menu lists it once, and the hidden pair of keys works.
    # (The key presses are system events as the Mac makes them for a key, never posted: they are
    # offered to this Wink's menu bar alone. With Shift the Mac calls the Tab key "back tab".)
    def press(keys):
        return wink.output("menu-key " + keys, "menukey.txt")

    wink.run(f"open {web}/page/menu-three")
    wink.wait("a second tab", lambda s: active(s) == "Page menu-three" and "loading=false" in front(s))
    listed = named(menu("Window"))
    check("the Window menu lists tab switching once", "Select Next Tab" in listed and "Next Tab" not in listed
          and "Previous Tab" not in listed, listed)
    answer = press("tab ctrl shift")
    check("the menu bar takes ⌃⇧⇥, which the Mac sends as a back tab", answer == "taken=true character=U+0019", answer)
    wink.wait("and it goes to the tab before, though the menu doesn't show it", lambda s: active(s) == "Page menu-two")
    answer = press("tab ctrl")
    check("the menu bar takes ⌃⇥, a plain tab", answer == "taken=true character=U+0009", answer)
    wink.wait("and it goes to the next", lambda s: active(s) == "Page menu-three")
    wink.run("select-title Page menu-three", "close", "select-title Page menu-two")
    wink.wait("(the second tab is closed again)", lambda s: active(s) == "Page menu-two" and "Page menu-three" not in titles(s))

    # Export as PDF, already told where (the panel that asks is the Mac's own).
    target = os.path.join(WORK, "exported.pdf")
    answer = wink.output("export-pdf " + target, "pdf.txt", timeout=30)
    with open(target, "rb") as f:
        head = f.read(5)
    check("Export as PDF writes the page as a PDF", "succeeded=true" in answer and head == b"%PDF-"
          and os.path.getsize(target) > 2000, answer)
    check("named after the page", answer.endswith("name=Page menu-two.pdf"), answer)

    # Save Page As, already told where: one file that holds the page, which Open File shows again.
    wink.run(f"navigate {web}/keep")
    wink.wait("a page with a picture and a style of its own", lambda s: active(s) == "Keep me" and "loading=false" in front(s))
    check("File › Save Page As…", "Save Page As…" in named(menu("File")), menu("File"))
    archive = os.path.join(WORK, "kept page.mhtml")
    answer = wink.output("save-page " + archive, "savepage.txt", timeout=30)
    with open(archive, "rb") as f:
        kept = f.read()
    check("writes the page as one web archive file (MHTML, as Chrome's Single File)", "succeeded=true" in answer
          and kept.startswith(b"From: <Saved by Blink>") and b"Subject: Keep me" in kept, (answer, kept[:300]))
    check("with its picture in it", f"Content-Location: {web}/pixel.png".encode() in kept)
    check("named after the page", answer.endswith("name=Keep me.mhtml"), answer)
    pictures = Site.hits.get("/pixel.png", 0)
    wink.run("open-file " + archive)
    state = wink.wait("Open File shows the kept page again", lambda s: active(s) == "Keep me" and "loading=false" in front(s)
                      and front(s).rsplit(" ", 1)[-1].startswith("file:///"))
    shown = wink.evaluate("(document.getElementById('pic').naturalWidth > 0) + ' ' + getComputedStyle(document.querySelector('h1')).color")
    check("picture and style and all, from the file and not the network", shown == "ok true rgb(1, 2, 3)"
          and Site.hits.get("/pixel.png", 0) == pictures, (shown, Site.hits.get("/pixel.png", 0), pictures))
    wink.run("close")
    wink.wait("(the kept page's tab closed)", lambda s: active(s) == "Keep me" and "file:///" not in front(s))

    # Open File, already chosen.
    local = os.path.join(WORK, "local page.html")
    with open(local, "wb") as f:
        f.write(page("A Local Page"))
    wink.run("open-file " + local)
    state = wink.wait("Open File shows a file from this Mac in a tab", lambda s: active(s) == "A Local Page" and "loading=false" in front(s))
    check("at its file address", front(state).rsplit(" ", 1)[-1].startswith("file:///") and "local%20page.html" in front(state), front(state))
    wink.run("close")

    # Use Selection for Find, then Find Next and Find Previous.
    wink.run(f"navigate {web}/needles")
    wink.wait("a page that says a word three times", lambda s: active(s) == "Haystack" and "loading=false" in front(s))
    wink.evaluate("(() => { const text = document.getElementById('hay').firstChild, range = document.createRange();"
                  " range.setStart(text, 0); range.setEnd(text, 6); getSelection().removeAllRanges();"
                  " getSelection().addRange(range); return String(getSelection()) })()")
    wink.run("menu-pick Edit | Use Selection for Find")
    wink.wait("Use Selection for Find takes the selected word", lambda s: "query=needle " in find(s))
    board = wink.output("find-board", "findboard.txt")
    check("and shares it the way Mac apps share what Find looks for", board == "text=needle", board)
    wink.run("menu-pick Edit | Find Next")
    wink.wait("Find Next goes to the one after the selection, and shows the count", lambda s: "visible=true query=needle match=2/3" in find(s))
    wink.run("menu-pick Edit | Find Next")
    wink.wait("then the next", lambda s: "match=3/3" in find(s))
    wink.run("menu-pick Edit | Find Previous")
    wink.wait("and Find Previous goes back one", lambda s: "match=2/3" in find(s))
    wink.run("escape")

    wink.run("menu-pick View | View Page Source")
    state = wink.wait("View Page Source opens the source in a tab next to the page",
                      lambda s: front(s).endswith(f"view-source:{web}/needles"))
    check("the bar says it is the source", f"view-source:{web}/needles" in address(state), address(state))
    check("whose own source can't be asked for again", "View Page Source (off)" in menu("View"), menu("View"))
    wink.run("reload")
    time.sleep(1.0)
    state = wink.wait("reloaded, it is still the source", lambda s: front(s).endswith(f"view-source:{web}/needles")
                      and "loading=false" in front(s))
    wink.run("close")

    # Real clicks on a link in a page, with and without ⌘: once the page has drawn, and the link is where they go.
    wink.run(f"navigate {web}/links")
    state = wink.wait("a page with a link", lambda s: active(s) == "Links" and "loading=false" in front(s))
    drawn = wink.evaluate("Promise.race([new Promise(done => requestAnimationFrame(() => requestAnimationFrame(() => done('drawn')))), "
                          "new Promise(done => setTimeout(() => done('no frame'), 3000))])")
    there = wink.evaluate("document.elementFromPoint(140, 315)?.textContent")
    check("(the page has drawn, and the link is where the clicks go)", drawn == "ok drawn" and there == "ok linked", (drawn, there))
    time.sleep(0.5)
    frame = (lines(window(state), "root=") or [""])[0].split("content={{")[1].split("}")[0].split(", ")
    x, y = int(float(frame[0])) + 140, int(float(frame[1])) + 315
    before = len(lines(window(state), "tab "))
    wink.run(f"click {x} {y} cmd")
    state = wink.wait("a ⌘-click opens the link in a tab behind this one",
                      lambda s: len(lines(window(s), "tab ")) == before + 1 and "Page linked" in titles(s) and active(s) == "Links")
    wink.run(f"click {x} {y}")
    wink.wait("and a plain click follows it here", lambda s: active(s) == "Page linked" and "back=true" in front(s))



@section
def edit_menu(wink, web, secure):
    """Edit › Paste and Match Style (⌥⇧⌘V), Delete, Spelling and Grammar, Substitutions, Transformations and Speech reach a page, as in Safari and Chrome, and Wink's own text fields too. (Nothing is pasted or read aloud, and no panel is shown: the clipboard and the Mac's voice and panels are the user's.)"""
    def target(item):
        return wink.output(f"menu-target {item}", "target.txt")

    def choose(item):  # chosen there, as the menu would
        return wink.output(f"menu-do {item}", "target.txt")

    def shown(field):  # the field's words, and those selected
        return wink.evaluate(f"document.getElementById('{field}').textContent + ' | ' + getSelection().toString()").strip().removeprefix("ok ")

    def write(field, text):  # as typed, which gives the page the engine's text focus, as a key window does
        wink.run(f"eval document.getElementById('{field}').focus(); 1")
        time.sleep(0.3)
        wink.run("cdp Input.insertText " + json.dumps({"text": text}))
        eventually(lambda: shown(field).startswith(text))

    def pick(field, start, end):  # those letters, double-clicked: the engine is told of a selection only when a person makes one
        where = (f"(() => {{ const r = document.createRange(), t = document.getElementById('{field}').firstChild; r.setStart(t, {start}); "
                 f"r.setEnd(t, {end}); const b = r.getBoundingClientRect(); return Math.round(b.left + b.width / 2) + ',' + Math.round(b.top + b.height / 2); }})()")
        readings = [wink.evaluate(where)]
        eventually(lambda: readings.append(wink.evaluate(where)) or readings[-1] == readings[-2], timeout=5)
        px, py = (int(part) for part in readings[-1].strip().removeprefix("ok ").split(","))
        frame = (lines(window(wink.state()), "root=") or [""])[0].split("content={{")[1].split("}")[0].split(", ")
        wink.run(f"click {int(float(frame[0])) + px} {int(float(frame[1])) + py} 2")

    wink.run(f"open {web}/spell")
    wink.wait("(a page with a place to write)", lambda s: active(s) == "Spell" and "loading=false" in front(s))
    eventually(lambda: wink.evaluate("document.visibilityState") == "ok visible")
    wink.run("focus-page", "eval document.getElementById('note').focus(); 1")
    check("(the page has the focus)", eventually(lambda: "focused=RenderWidgetHostViewCocoa" in target("Edit | Paste")),
          target("Edit | Paste"))
    answer = target("Edit | Paste and Match Style")
    check("Paste and Match Style reaches the page, and can be chosen", "target=RenderWidgetHostViewCocoa valid=true" in answer, answer)
    answer = target("Edit | Speech | Start Speaking")
    check("Start Speaking reaches the page", "target=RenderWidgetHostViewCocoa valid=true" in answer, answer)
    answer = target("Edit | Speech | Stop Speaking")
    check("Stop Speaking waits until something is being read", "target=RenderWidgetHostViewCocoa valid=false" in answer, answer)
    answer = target("Edit | Spelling and Grammar | Show Spelling and Grammar")
    check("Show Spelling and Grammar (⌘:) reaches the page (never chosen here: the Mac's Spelling panel would show)",
          "target=RenderWidgetHostViewCocoa valid=true" in answer and answer.endswith(" key=cmd+:"), answer)
    answer = target("Edit | Spelling and Grammar | Check Document Now")
    check("Check Document Now is ⌘;, and reaches the page", "target=RenderWidgetHostViewCocoa valid=true" in answer
          and answer.endswith(" key=cmd+;"), answer)
    for item in ("Smart Quotes", "Smart Dashes", "Text Replacement"):
        answer = target(f"Edit | Substitutions | {item}")
        check(f"Substitutions › {item} reaches the page", "target=RenderWidgetHostViewCocoa valid=true" in answer, answer)

    write("note", "hello wonderful world")
    pick("note", 6, 15)
    check("(a word picked with a double-click)", eventually(lambda: shown("note") == "hello wonderful world | wonderful"), shown("note"))
    answer = choose("Edit | Transformations | Make Upper Case")
    check("Transformations › Make Upper Case reaches the page", "target=RenderWidgetHostViewCocoa valid=true done=true" in answer, answer)
    check("and makes the picked word upper case, still picked",
          eventually(lambda: shown("note") == "hello WONDERFUL world | WONDERFUL"), shown("note"))
    choose("Edit | Undo")
    check("Undo puts it back", eventually(lambda: shown("note").startswith("hello wonderful world |")), shown("note"))
    choose("Edit | Select All")
    choose("Edit | Transformations | Capitalize")
    check("Capitalize starts each word with a capital", eventually(lambda: shown("note").startswith("Hello Wonderful World |")),
          shown("note"))
    choose("Edit | Transformations | Make Lower Case")
    check("and Make Lower Case undoes that", eventually(lambda: shown("note").startswith("hello wonderful world |")), shown("note"))
    pick("note", 6, 15)
    eventually(lambda: shown("note").endswith("| wonderful"))
    answer = choose("Edit | Delete")
    check("Delete reaches the page", "target=RenderWidgetHostViewCocoa valid=true done=true" in answer, answer)
    check("and takes the picked word away, and nothing else",
          eventually(lambda: shown("note").split("|")[0].split() == ["hello", "world"]), shown("note"))

    write("fine", "this is a recieve test ")
    wink.evaluate("getSelection().collapse(document.getElementById('fine').firstChild, 0)")
    choose("Edit | Spelling and Grammar | Check Document Now")
    check("Check Document Now picks the next word spelled wrong", eventually(lambda: shown("fine").endswith("| recieve")),
          shown("fine"))

    before = "state=on" in target("Edit | Substitutions | Smart Quotes")
    answer = choose("Edit | Substitutions | Smart Quotes")
    check("Smart Quotes, chosen, is ticked the other way", f"state={'off' if before else 'on'}" in answer, answer)
    with open(os.path.join(APP, "Contents", "Info.plist"), "rb") as f:
        domain = plistlib.load(f)["CFBundleIdentifier"]
    kept = lambda: subprocess.run(["defaults", "read", domain, "WebAutomaticQuoteSubstitutionEnabled"],
                                  capture_output=True, text=True).stdout.strip()
    check("which Wink keeps as its own setting, not the Mac's", eventually(lambda: kept() == ("0" if before else "1")), kept())
    answer = choose("Edit | Substitutions | Smart Quotes")
    check("and chosen again, it is as it was", f"state={'on' if before else 'off'}" in answer, answer)

    wink.evaluate("document.activeElement.blur(); getSelection().removeAllRanges()")
    answer = eventually(lambda: "valid=false" in target("Edit | Transformations | Make Upper Case")) and target("Edit | Transformations | Make Upper Case")
    check("with nowhere to write, there is nothing to make upper case", "valid=false" in str(answer), answer)

    wink.run("address")
    check("(the address bar has the focus)", eventually(lambda: "focused=NSTextView" in target("Edit | Paste")), target("Edit | Paste"))
    answer = target("Edit | Paste and Match Style")
    check("Paste and Match Style works in Wink's own text fields too", "target=NSTextView" in answer, answer)
    answer = target("Edit | Speech | Start Speaking")
    check("and so does Start Speaking", "target=NSTextView" in answer, answer)
    answers = [target(f"Edit | {item}") for item in ("Delete", "Spelling and Grammar | Check Document Now", "Substitutions | Smart Quotes",
                                                      "Transformations | Make Upper Case")]
    check("and Delete, Check Document Now, Substitutions and Transformations",
          all("target=NSTextView valid=true" in answer for answer in answers), answers)
    wink.run("address-key escape")
    wink.run("close")

@section
def otherapps(wink, web, secure):
    """Links that belong to another app: a click on a well-known kind goes to the Mac, anything else asks first, and the page stays."""
    # (A hidden Wink opens nothing on this Mac: what it would have handed over lands in a file,
    # and which app opens which kind of link is for the test to say, not for what is installed here.)
    def opened():
        try:
            with open(os.path.join(DEBUG, "opened.txt")) as f:
                return f.read()
        except OSError:
            return ""

    def forget():
        if os.path.exists(os.path.join(DEBUG, "opened.txt")):
            os.remove(os.path.join(DEBUG, "opened.txt"))

    def asked(state):
        return lines(window(state), "prompt ")

    def click(name):
        wink.run(f"gesture document.getElementById('{name}').click()")

    def here(state):
        return active(state).startswith("Apps") and "failure=none" in front(state) and front(state).endswith("/apps")

    def afresh():
        """The page loaded anew: nothing clicked in it, nothing asked by it."""
        wink.run(f"navigate {web}/page/between")
        wink.wait("(another page)", lambda s: active(s) == "Page between" and "loading=false" in front(s))
        wink.run(f"navigate {web}/apps")
        wink.wait("(the page afresh)", lambda s: active(s) == "Apps" and "loading=false" in front(s))

    def goes(link, mark):
        """The page goes to `link` by itself, with no click; its title says when it did."""
        wink.evaluate(f"setTimeout(() => {{ document.title = 'Apps {mark}'; location.href = '{link}' }}, 50); 1")
        wink.wait(f"(the page went by itself: {mark})", lambda s: active(s) == f"Apps {mark}")

    def quiet(label, seconds=1.0):
        """Nothing asked, nothing opened, and the page as it was."""
        time.sleep(seconds)
        state = wink.state()
        check(label, not asked(state) and opened() == "" and here(state), [asked(state), opened(), front(state)])

    def answer(how):
        wink.run(how)
        wink.wait(f"({how})", lambda s: not asked(s))

    wink.run(f"open {web}/apps", "other-app wink-test-chat=Chatty", "other-app shell=Shelly", "other-app mailto=Postbox")
    state = wink.wait("a page with links to other apps", lambda s: active(s) == "Apps" and "loading=false" in front(s))
    tabs = len(titles(state))

    forget()
    click("mail")
    check("a click on a mail link goes to the Mac's mail app at once", eventually(lambda: opened() == "mailto:ada@example.com?subject=Hello"), opened())
    state = wink.state()
    check("without a question, and the page stays as it was", not asked(state) and here(state), [asked(state), front(state)])

    forget()
    click("chat")
    state = wink.wait("a link to any other app asks first, naming the app and showing the link",
                      lambda s: len(asked(s)) == 1 and "title=127.0.0.1 wants to open Chatty |" in asked(s)[0]
                      and "wink-test-chat://room/7" in asked(s)[0])
    check("nothing is opened meanwhile, and the page stays", opened() == "" and here(state), [opened(), front(state)])
    click("chat")
    time.sleep(0.5)
    check("one question at a time", len(asked(wink.state())) == 1, asked(wink.state()))
    answer("deny")
    quiet("Don't Open opens nothing", 0.5)
    click("chat")
    wink.wait("another click asks again", lambda s: len(asked(s)) == 1)
    answer("accept")
    check("Open hands the link to that app", eventually(lambda: opened() == "wink-test-chat://room/7"), opened())
    check("and the page is still there", here(wink.state()), front(wink.state()))

    # Kinds that go nowhere.
    forget()
    click("nobody")
    quiet("a kind of link no app on this Mac opens does nothing, and the page stays")
    click("shell")
    quiet("a kind that reaches into the Mac is never handed over, whatever app claims it")

    # However the link is come by: a new tab, the server sending the browser on, a real click.
    click("newtab")
    state = wink.wait("a link to another app that wants a new tab asks too", lambda s: len(asked(s)) == 1 and "room/8" in asked(s)[0])
    check("and no empty tab is opened for it", len(titles(state)) == tabs and here(state), titles(state))
    answer("deny")
    click("sent")
    state = wink.wait("a page whose server sends the browser on to another app asks as well",
                      lambda s: len(asked(s)) == 1 and "room/10" in asked(s)[0])
    check("and the page that was there stays", here(state), front(state))
    answer("deny")
    state = wink.state()
    frame = (lines(window(state), "root=") or [""])[0].split("content={{")[1].split("}")[0].split(", ")
    x, y = int(float(frame[0])) + 140, int(float(frame[1])) + 315
    wink.run(f"click {x} {y}")
    wink.wait("a real click on the link asks", lambda s: len(asked(s)) == 1 and "room/7" in asked(s)[0])
    answer("deny")
    wink.run(f"click {x} {y} cmd")
    state = wink.wait("a ⌘-click on it asks too", lambda s: len(asked(s)) == 1 and "room/7" in asked(s)[0])
    check("and opens no tab for it", len(titles(state)) == tabs and here(state), titles(state))
    answer("deny")
    offered = wink.output("context-menu #chat", "menu.txt").splitlines()
    check("a right-click on it offers to open or copy it, and no tab, window or download",
          offered[:3] == ["Open Link", "Copy Link", "-"] and not [item for item in offered if "Tab" in item or "Window" in item or "Download" in item],
          offered)
    wink.run("context-menu #chat | Open Link")
    wink.wait("Open Link asks, as a click does", lambda s: len(asked(s)) == 1 and "room/7" in asked(s)[0])
    answer("deny")

    # An address the browser itself was given (typed, a bookmark) that a server sends on to another app.
    forget()
    wink.run(f"navigate {web}/to-chat")
    state = wink.wait("an address whose server sends the browser on to another app asks",
                      lambda s: len(asked(s)) == 1 and "title=127.0.0.1 wants to open Chatty |" in asked(s)[0] and "room/10" in asked(s)[0])
    check("the page that was there stays, under its own address", here(state), front(state))
    answer("deny")
    wink.run(f"navigate {web}/to-chat")
    wink.wait("given again, it asks again", lambda s: len(asked(s)) == 1 and "room/10" in asked(s)[0])
    answer("accept")
    check("and Open hands the link over", eventually(lambda: opened() == "wink-test-chat://room/10"), opened())
    forget()
    wink.run(f"navigate {web}/to-mail")
    check("one that leads to the mail app starts the mail at once", eventually(lambda: opened() == "mailto:lin@example.com"), opened())
    state = wink.state()
    check("with no question, and the page stays under its own address", not asked(state) and here(state), [asked(state), front(state)])
    forget()
    wink.run(f"open {web}/to-chat")
    state = wink.wait("in a tab opened for such an address, the question is asked there",
                      lambda s: len(asked(s)) == 1 and "room/10" in asked(s)[0] and len(titles(s)) == tabs + 1)
    answer("accept")
    check("Open hands the link over", eventually(lambda: opened() == "wink-test-chat://room/10"), opened())
    wink.wait("and the tab, with nothing else to show, is gone again", lambda s: len(titles(s)) == tabs and here(s))
    forget()
    wink.run(f"navigate {web}/to-nobody")
    state = wink.wait("an address that leads to an app nobody has is a page that didn't load, and says so",
                      lambda s: "failure=-302" in front(s) and "loading=false" in front(s))
    check("nothing was asked or opened for it", not asked(state) and opened() == "", [asked(state), opened()])
    wink.run("back")
    wink.wait("and Back returns to the page", lambda s: here(s) and "loading=false" in front(s))

    # A page that goes there by itself, with no click: it may ask, once, and opens nothing unasked.
    afresh()
    forget()
    goes("wink-test-chat://room/9", "one")
    wink.wait("a page going to another app by itself may ask", lambda s: len(asked(s)) == 1 and "room/9" in asked(s)[0])
    answer("deny")
    goes("wink-test-chat://room/9", "two")
    quiet("and not a second time")
    afresh()
    goes("mailto:grace@example.com", "mail")
    state = wink.wait("by itself, a page can't even start a mail: that is asked too",
                      lambda s: len(asked(s)) == 1 and "title=127.0.0.1 wants to open Postbox |" in asked(s)[0])
    check("nothing is opened before the answer", opened() == "", opened())
    answer("accept")
    check("Open starts the mail", eventually(lambda: opened() == "mailto:grace@example.com"), opened())

    # A site with no HTTPS gets a second try in the clear, which is Wink's own doing. It stands for
    # whoever asked for the first try: a page that went by itself is still a page that went by itself.
    afresh()
    forget()
    goes(f"http://{LONE_HOST}/to-mail", "onward")
    state = wink.wait("a page that goes by itself to a site without HTTPS, and is sent on to the mail app, has that asked",
                      lambda s: len(asked(s)) == 1 and "wants to open Postbox |" in asked(s)[0], timeout=20)
    check("and nothing is opened before the answer", opened() == "", opened())
    answer("deny")
    state = wink.wait("(nothing opened, and the page stays)", lambda s: opened() == "" and here(s) and "loading=false" in front(s))
    check("with nothing to go forward to: the try that failed was no page of the tab's", "forward=false" in front(state)
          and wink.output("history-menu forward", "history.txt").strip() == "(empty)", front(state))
    click("onward")
    check("a click on a link that ends the same way starts the mail at once", eventually(lambda: opened() == "mailto:lin@example.com"), opened())
    state = wink.state()
    check("with no question, and the page stays", not asked(state) and here(state), [asked(state), front(state)])
    forget()
    wink.run(f"navigate http://{LONE_HOST}/to-mail")
    check("and so does that address when the browser is given it", eventually(lambda: opened() == "mailto:lin@example.com"), opened())
    state = wink.state()
    check("with no question either", not asked(state) and here(state), [asked(state), front(state)])

    # A tab nobody is looking at gets nowhere with such a link.
    afresh()
    forget()
    # (The page waits for the test's word, so that it goes only once it is behind. Whether a page of this
    # hidden Wink counts as visible depends on what covers its unseen window on the screen: no test for that.)
    Site.signal.clear()
    wink.evaluate("fetch('/signal').then(() => { document.title = 'Apps behind'; location.href = 'wink-test-chat://room/12' }); 1")
    wink.run(f"open {web}/page/in-front")
    wink.wait("another tab in front", lambda s: active(s) == "Page in-front" and "loading=false" in front(s))
    Site.signal.set()
    wink.wait("(the page behind went by itself)", lambda s: "Apps behind" in titles(s), 30)
    time.sleep(1.0)
    state = wink.state()
    check("a tab in the background can't ask, and opens nothing", not asked(state) and opened() == ""
          and active(state) == "Page in-front", [asked(state), opened(), active(state)])
    wink.run("close")
    wink.wait("(back on the page)", lambda s: active(s).startswith("Apps"))
    wink.run("close")


@section
def popups(wink, web, secure):
    """A window a page opens by itself is held back, the address bar says so, and it can still be opened or its site let through."""
    def held(state):
        found = lines(window(state), "popups held=")
        return found[0] if found else ""

    def listed(state):
        return held(state).split("held=", 1)[-1].split(" allowed=", 1)[0]

    wink.run(f"open {web}/opens")
    state = wink.wait("a page that opens a window by itself gets none", lambda s: active(s) == "Opens none" and "loading=false" in front(s))
    tabs = titles(state)
    check("no tab came of it", "Page popped" not in tabs, tabs)
    state = wink.wait("the window is held back, and the address bar has it", lambda s: listed(s) == f'["{web}/page/popped"]')
    check("the site isn't one let through", "allowed=false" in held(state) and "for good=[]" in held(state), held(state))

    wink.run("gesture document.getElementById('b').click()")
    wink.wait("a click still opens its window, in a tab", lambda s: active(s) == "Page clicked" and "Clicked got" in titles(s))
    wink.run("close")
    state = wink.wait("(back on the page)", lambda s: active(s) == "Clicked got")
    check("and that one was not held back", listed(state) == f'["{web}/page/popped"]', held(state))

    wink.evaluate("window.open('/page/second'); window.open('/page/second'); window.open(''); 1")
    state = wink.wait("more of them join the list: each address once, a blank window too",
                      lambda s: listed(s) == f'["{web}/page/popped", "{web}/page/second", ""]')
    before = len(titles(state))
    wink.run(f"popup-open {web}/page/second")
    state = wink.wait("Open shows a held-back window after all, in a tab next to its page",
                      lambda s: active(s) == "Page second" and "loading=false" in front(s))
    check("right after its page", titles(state).index("Page second") == titles(state).index("Clicked got") + 1
          and len(titles(state)) == before + 1, titles(state))
    wink.run("close")
    state = wink.wait("(back on the page)", lambda s: active(s) == "Clicked got")
    check("and it leaves the list", listed(state) == f'["{web}/page/popped", ""]', held(state))

    wink.run(f"navigate {web}/page/elsewhere")
    wink.wait("another page starts with nothing held back", lambda s: active(s) == "Page elsewhere" and listed(s) == "[]")

    # What Chromium guards next to this stays guarded: a frame from another site
    # can't send the whole page elsewhere with no click. (Chromium keeps both
    # under one setting; Wink took over only the windows.)
    Site.hits.pop("/caught", None)
    wink.run(f"navigate {web}/frames")
    wink.wait("(a page holding a frame from another site)", lambda s: active(s) == "Frames" and "loading=false" in front(s))
    check("a frame from another site can't send the whole page elsewhere with no click",
          eventually(lambda: Site.hits.get("/caught", 0) > 0), sorted(Site.hits))
    time.sleep(0.5)
    state = wink.state()
    check("the page stays where it was", active(state) == "Frames" and "/page/hijacked" not in Site.hits, [active(state), sorted(Site.hits)])
    wink.run(f"navigate {web}/page/elsewhere")
    wink.wait("(elsewhere again)", lambda s: active(s) == "Page elsewhere" and "loading=false" in front(s))

    # The site let through: its windows open, as the page's own.
    wink.run("popups-allow on")
    state = wink.wait("the site can be let through for good", lambda s: 'allowed=true for good=["127.0.0.1"]' in held(s))
    before = len(titles(state))
    wink.run(f"navigate {web}/opens")
    state = wink.wait("then its page gets the window it opens by itself",
                      lambda s: "Opens got" in titles(s) and "Page popped" in titles(s))
    check("in one new tab, with nothing held back", len(titles(state)) == before + 1 and listed(state) == "[]", [titles(state), held(state)])
    wink.run("select-title Page popped")
    wink.wait("(the new tab in front)", lambda s: active(s) == "Page popped")
    wink.run("close")
    wink.wait("(closed)", lambda s: "Page popped" not in titles(s))
    wink.run("select-title Opens got")
    wink.wait("(its page in front)", lambda s: active(s) == "Opens got")
    wink.run(f"navigate {web}/page/elsewhere")
    wink.wait("(elsewhere)", lambda s: active(s) == "Page elsewhere" and "loading=false" in front(s))

    # A private window: letting a site through there is not written down.
    wink.run("popups-allow off")
    wink.wait("and stopped again", lambda s: "allowed=false for good=[]" in held(s))
    wink.run(f"private {web}/opens")
    wink.wait("in a private window the window is held back too",
              lambda s: "front=true private=true" in s and active(s) == "Opens none" and listed(s) == f'["{web}/page/popped"]')
    wink.run("popups-allow on")
    wink.wait("let through there, the site is not written down", lambda s: "allowed=true for good=[]" in held(s))
    wink.run("reload")
    wink.wait("and its windows open, there", lambda s: "Opens got" in titles(s) and "Page popped" in titles(s))
    wink.run("close-window")
    wink.wait("(the private window closed)", lambda s: "private=true" not in s)
    wink.wait("an ordinary window still holds them back", lambda s: "allowed=false for good=[]" in held(s))

    # For good means across a restart.
    wink.run("popups-allow on")
    wink.wait("(let through once more)", lambda s: 'for good=["127.0.0.1"]' in held(s))
    wink.relaunch()
    wink.run(f"open {web}/page/after")
    wink.wait("after a restart the site is still let through",
              lambda s: active(s) == "Page after" and 'allowed=true for good=["127.0.0.1"]' in held(s), timeout=25)
    wink.run("popups-allow off")
    wink.wait("until it is taken off the list", lambda s: "allowed=false for good=[]" in held(s))
    wink.run("close")


@section
def dialogs(wink, web, secure):
    """What a page asks (alert, confirm, prompt, "leave?") is a card of its own tab, never a system alert on the window."""
    def card(state):  # the card on top, as the state tells it
        return (lines(window(state), "prompt ") or [""])[0]

    def waiting(state):  # which pages wait for an answer, and which were told to keep quiet
        return (lines(window(state), "page questions") or [""])[0]

    def keys(state):  # who has the keyboard
        found = [line.split("first responder=", 1)[1].split(" ", 1)[0] for line in lines(window(state), "first responder=")]
        return found[0] if found else ""

    def panels(state):  # a system alert would be a window of its own, on the screen
        return [line for line in lines(state, "window ") if "class=NSWindow" not in line and "class=BrowserWindow" not in line
                and "visible=true" in line]

    def later(script):  # the page does this in a moment (the command that says so has to return first)
        wink.evaluate(f"setTimeout(() => {{ {script} }}, 30); 1")

    def asks(label, text):
        return wink.wait(label, lambda s: f"message={text} |" in card(s))

    def behind(script):  # the page does this once the test says so: by then another tab is in front
        Site.signal.clear()
        wink.evaluate(f"fetch('/signal').then(() => {{ {script} }}); 1")

    wink.run(f"open {web}/page/talks")
    wink.wait("(a page)", lambda s: active(s) == "Page talks" and "loading=false" in front(s))

    # An alert.
    later("alert('Saved.'); document.title = 'alert done'")
    state = asks("a page's alert is a card in the window", "Saved.")
    check("it says who is talking, and has its one button",
          "title=127.0.0.1 says |" in card(state) and 'buttons=["OK"]' in card(state), card(state))
    check("no system alert goes up", not panels(state), panels(state))
    check("the page waits for the answer", 'waiting=["Page talks"]' in waiting(state) and active(state) == "Page talks", waiting(state))
    check("the keys are the card's", keys(state) == "PromptHostView", keys(state))
    wink.run("return")
    wink.wait("Return answers, and the page goes on", lambda s: active(s) == "alert done" and not card(s) and "waiting=[]" in waiting(s))
    wink.wait("the keys go to the page", lambda s: keys(s) == "RenderWidgetHostViewCocoa")
    later("alert('Again.'); document.title = 'second alert done'")
    state = asks("(another alert)", "Again.")
    check("with the page's keys, the card takes them again", keys(state) == "PromptHostView", keys(state))
    wink.run("escape")
    wink.wait("Escape answers an alert too", lambda s: active(s) == "second alert done" and not card(s))

    # A confirm. From its second question on, a page can be told to keep quiet.
    later("document.title = 'said ' + confirm('Really?')")
    state = asks("a confirm asks", "Really?")
    check("with Cancel and OK, and a way to silence a page that keeps asking",
          'buttons=["Silence This Page", "Cancel", "OK"]' in card(state), card(state))
    wink.run("escape")
    wink.wait("Escape is Cancel", lambda s: active(s) == "said false" and not card(s))
    later("document.title = 'said ' + confirm('Really?')")
    asks("(asked again)", "Really?")
    wink.run("return")
    wink.wait("Return is OK", lambda s: active(s) == "said true" and not card(s))

    # A prompt.
    later("document.title = 'named ' + prompt('Your name?', 'nobody')")
    state = asks("a prompt asks", "Your name?")
    check("with a line to fill in", 'fields=["Your answer"]' in card(state), card(state))
    wink.run("prompt-button OK")
    wink.wait("the line starts with what the page suggested", lambda s: active(s) == "named nobody" and not card(s))
    later("document.title = 'named ' + prompt('Your name?', 'nobody')")
    asks("(asked again)", "Your name?")
    wink.run("prompt-fill Lin", "return")
    wink.wait("what was typed is the answer, and Return gives it", lambda s: active(s) == "named Lin" and not card(s))
    wink.wait("after which the keys are the page's", lambda s: keys(s) == "RenderWidgetHostViewCocoa")
    later("document.title = 'named ' + prompt('Your name?', 'nobody')")
    asks("(and again)", "Your name?")
    wink.run("prompt-button Cancel")
    wink.wait("Cancel is no answer at all", lambda s: active(s) == "named null" and not card(s))

    # A page can say megabytes; the card can't show them.
    later("alert('x'.repeat(5000)); document.title = 'long done'")
    state = wink.wait("(a very long message)", lambda s: "message=xxxx" in card(s))
    check("a very long message is cut short", len(card(state)) < 900 and "…" in card(state), len(card(state)))
    wink.run("prompt-button OK")
    wink.wait("(answered)", lambda s: active(s) == "long done" and not card(s))

    # Silence.
    later("document.title = 'again ' + confirm('Once more?')")
    asks("(asked once more)", "Once more?")
    wink.run("prompt-button Silence This Page")
    state = wink.wait("Silence This Page answers no", lambda s: active(s) == "again false" and not card(s))
    check("and the page is told to keep quiet", 'silenced=["again false"]' in waiting(state), waiting(state))
    later("alert('noise'); document.title = 'quiet ' + confirm('still?') + ' ' + prompt('and?')")
    state = wink.wait("whatever it asks then is answered no at once", lambda s: active(s) == "quiet false null")
    check("and nothing is shown", not card(state) and "waiting=[]" in waiting(state), [card(state), waiting(state)])
    wink.run("reload")
    wink.wait("(the page afresh)", lambda s: active(s) == "Page talks" and "loading=false" in front(s))
    later("alert('Hello again.'); document.title = 'spoke again'")
    state = asks("loaded afresh, it may speak again", "Hello again.")
    check("as a page asking for the first time", 'buttons=["OK"]' in card(state) and "silenced=[]" in waiting(state),
          [card(state), waiting(state)])
    wink.run("prompt-button OK")
    wink.wait("(answered)", lambda s: active(s) == "spoke again" and not card(s))

    # A tab behind: it waits its turn, and takes nobody's attention.
    behind("alert('From behind.'); document.title = 'behind done'")
    wink.run(f"open {web}/page/in-front")
    wink.wait("(another tab in front)", lambda s: active(s) == "Page in-front" and "loading=false" in front(s))
    Site.signal.set()
    wink.wait("a tab behind that asks is marked as waiting", lambda s: 'waiting=["spoke again"]' in waiting(s))
    time.sleep(0.5)
    state = wink.state()
    check("it stays behind, with no card over another page", not card(state) and active(state) == "Page in-front",
          [card(state), active(state)])
    wink.run(f"navigate {web}/page/still-usable")
    wink.wait("the tab in front goes on being used", lambda s: active(s) == "Page still-usable" and "loading=false" in front(s))
    wink.run("select-title spoke again")
    asks("the card shows when its tab is in front", "From behind.")
    wink.run("select-title Page still-usable")
    state = wink.wait("and goes with its tab when another is", lambda s: active(s) == "Page still-usable" and not card(s))
    check("its page still waiting", 'waiting=["spoke again"]' in waiting(state), waiting(state))
    wink.run("select-title spoke again")
    asks("(back to it)", "From behind.")
    wink.run("prompt-button OK")
    wink.wait("answered there, the page goes on", lambda s: active(s) == "behind done" and "waiting=[]" in waiting(s))

    # Going elsewhere takes the page's question along: the address bar, Back and Reload go on working while a page asks.
    def left(title):
        return lambda s: active(s) == title and "loading=false" in front(s) and not card(s) and "waiting=[]" in waiting(s)

    later("alert('Before you go.')")
    asks("(a question)", "Before you go.")
    wink.run(f"navigate {web}/page/next")
    wink.wait("going elsewhere takes the page's question along", left("Page next"))
    later("alert('And now?')")
    asks("(the next page asks)", "And now?")
    wink.run("back")
    wink.wait("so does going back", lambda s: "/page/talks" in front(s) and "loading=false" in front(s)
              and not card(s) and "waiting=[]" in waiting(s))
    wink.evaluate("document.title = 'asked to wait'; 1")
    later("alert('Wait.')")
    asks("(a question)", "Wait.")
    wink.run("reload")
    wink.wait("and so does reloading", left("Page talks"))

    # A page that would ask for ever holds nobody: it can be left for another site, and closed like any other.
    later("for (;;) alert('You can never leave.')")
    state = asks("(a page that would ask for ever)", "You can never leave.")
    wink.run("prompt-button OK")
    wink.wait("(it asks again at once)", lambda s: "Silence This Page" in card(s))
    wink.run(f"navigate http://{THIRD_HOST}:{WEB_PORT}/page/away")
    wink.wait("a page that asks for ever can be left for another site", left("Page away"))
    wink.run(f"navigate {web}/page/talks")
    wink.wait("(back on the page)", left("Page talks"))
    later("document.title = 'never done'; for (;;) alert('You can never leave.')")
    asks("(asking for ever again)", "You can never leave.")
    wink.run("prompt-button OK")
    wink.wait("(and again)", lambda s: "Silence This Page" in card(s))
    wink.run("prompt-button Silence This Page")
    wink.wait("silenced, it asks on unseen", lambda s: not card(s) and 'silenced=["never done"]' in waiting(s))
    time.sleep(1.0)  # (each of its questions now gets its "no" a little late, so that asking costs it time)
    state = wink.state()
    check("and stays unseen", not card(state) and "waiting=[]" in waiting(state), [card(state), waiting(state)])
    wink.run("close")
    state = wink.wait("it can be closed like any other tab",
                      lambda s: "never done" not in titles(s) and not card(s) and "silenced=[]" in waiting(s))
    check("another tab is in front", active(state) == "Page still-usable", active(state))

    # Leaving a page that says it has something unsaved. (A page gets to ask only once the user has touched it.)
    wink.run(f"open {web}/unsaved")
    wink.wait("(a page with something unsaved)", lambda s: active(s) == "Unsaved" and "loading=false" in front(s))
    wink.run("gesture document.title = 'Unsaved draft'")
    wink.wait("(touched)", lambda s: active(s) == "Unsaved draft")
    wink.run("close")
    state = wink.wait("closing such a page asks first", lambda s: "title=Leave this page? |" in card(s))
    check("in Wink's own words, with Stay and Leave",
          "message=Changes you made may not be saved. |" in card(state) and 'buttons=["Stay", "Leave"]' in card(state), card(state))
    check("the tab is in front again, with its question", active(state) == "Unsaved draft", active(state))
    check("and no system alert goes up for this either", not panels(state), panels(state))
    check("the keys are the card's", keys(state) == "PromptHostView", lines(window(state), "first responder="))
    wink.run("escape")
    wink.wait("Escape is Stay", lambda s: not card(s) and active(s) == "Unsaved draft")
    time.sleep(2.0)  # (past the moment a tab that didn't close used to be brought back)
    state = wink.state()
    check("the page stays, in front", active(state) == "Unsaved draft" and not card(state), [active(state), card(state)])
    wink.run("reload")
    state = wink.wait("reloading it asks in words of its own", lambda s: "title=Reload this page? |" in card(s))
    check("with Cancel and Reload", 'buttons=["Cancel", "Reload"]' in card(state), card(state))
    wink.run("prompt-button Cancel")
    wink.wait("Cancel keeps the page as it is", lambda s: not card(s) and active(s) == "Unsaved draft")
    wink.run("reload")
    wink.wait("(asked again)", lambda s: "title=Reload this page? |" in card(s))
    wink.run("return")
    wink.wait("Return reloads", lambda s: active(s) == "Unsaved" and "loading=false" in front(s) and not card(s))
    wink.run("gesture document.title = 'Unsaved draft'")
    wink.wait("(touched again)", lambda s: active(s) == "Unsaved draft")
    wink.run(f"navigate {web}/page/elsewhere")
    wink.wait("going elsewhere asks as well", lambda s: "title=Leave this page? |" in card(s))
    wink.run("prompt-button Stay")
    wink.wait("Stay stays", lambda s: not card(s) and active(s) == "Unsaved draft" and "loading=false" in front(s))
    before = len(titles(wink.state()))
    wink.run("close")
    wink.wait("(closing it once more)", lambda s: "title=Leave this page? |" in card(s))
    wink.run("prompt-button Leave")
    state = wink.wait("Leave closes the tab", lambda s: "Unsaved draft" not in titles(s) and len(titles(s)) == before - 1 and not card(s))
    check("and the tab next to it comes to the front", active(state) == "Page still-usable", [active(state), titles(state)])

    # A frame from another site can ask too. The card doesn't lend it the name in the address bar.
    Site.hits.pop("/shouted", None)
    wink.run(f"open {web}/speaks")
    state = asks("a frame from another site gets its card", "From a frame elsewhere.")
    check("under its own name, not the page's", f"title=An embedded page from {FRAME_HOST} says |" in card(state), card(state))
    check("(its script waits meanwhile)", "/shouted" not in Site.hits, sorted(Site.hits))
    wink.run("prompt-button OK")
    check("answered, the frame goes on", eventually(lambda: Site.hits.get("/shouted", 0) > 0), sorted(Site.hits))
    wink.run("close")

    # Nor can that frame borrow the page's name by asking through a frame of its own that has no address.
    for kind in ("srcdoc", "blank", "data"):
        wink.run(f"open {web}/speaks-through/{kind}")
        state = asks(f"a frame with no address of its own gets its card ({kind})", "From a frame with no address.")
        check("and not under the name in the address bar", "title=An embedded page" in card(state), card(state))
        wink.run("prompt-button OK")
        wink.wait("(answered)", lambda s: not card(s))
        wink.run("close")


@section
def crashed(wink, web, secure):
    """A page whose process dies says so and comes back with Reload; one stuck in a script can still be left or closed."""
    def fallen(state):  # the pages marked as crashed
        return (lines(window(state), "page questions") or [""])[0].split(" crashed=", 1)[-1].split(" ended=", 1)[0]

    wink.run(f"open http://{THIRD_HOST}:{WEB_PORT}/page/steady")
    wink.wait("(a page)", lambda s: active(s) == "Page steady" and "loading=false" in front(s))
    wink.run(f"open {web}/page/falls")
    wink.wait("(and one from another site)", lambda s: active(s) == "Page falls" and "loading=false" in front(s))
    # Chromium's own address for this ends the page's process, as a crash would (and writes no crash report).
    wink.run('cdp Page.navigate {"url":"chrome://kill"}')
    state = wink.wait("a page whose process died is marked as stopped", lambda s: fallen(s) == '["Page falls"]')
    check("its tab stays where it was, with its address", active(state) == "Page falls" and "/page/falls" in front(state), front(state))
    wink.run("reload")
    wink.wait("Reload brings the page back", lambda s: fallen(s) == "[]" and active(s) == "Page falls" and "loading=false" in front(s))
    answer = wink.evaluate("document.title + ' / ' + (1 + 1)")
    check("and it works again", answer == "ok Page falls / 2", answer)
    wink.run("select-title Page steady")
    wink.wait("(the other tab)", lambda s: active(s) == "Page steady")
    answer = wink.evaluate("document.title + ' / ' + (1 + 1)")
    check("the other tab never noticed", answer == "ok Page steady / 2", answer)
    wink.run("close")

    # A page stuck in a script takes nothing in, but its tab isn't lost: another site still loads in it, and it closes.
    wink.wait("(back on the first)", lambda s: active(s) == "Page falls")
    wink.evaluate("setTimeout(() => { document.title = 'stuck'; for (;;) {} }, 30); 1")
    wink.wait("(a page stuck in a script)", lambda s: active(s) == "stuck")
    wink.run(f"navigate http://{THIRD_HOST}:{WEB_PORT}/page/out")
    wink.wait("a page stuck in a script can be left for another site",
              lambda s: active(s) == "Page out" and "loading=false" in front(s), timeout=25)
    wink.evaluate("setTimeout(() => { document.title = 'stuck again'; for (;;) {} }, 30); 1")
    wink.wait("(stuck again)", lambda s: active(s) == "stuck again")
    wink.run("close")
    wink.wait("and its tab can be closed", lambda s: "stuck again" not in titles(s), timeout=25)


@section
def stuck(wink, web, secure):
    """A page stuck in a script makes way once its tab is sent elsewhere; a page that is only slow is waited for."""
    def card(state):
        return (lines(window(state), "prompt ") or [""])[0]

    def fallen(state):  # the pages marked as crashed
        return (lines(window(state), "page questions") or [""])[0].split(" crashed=", 1)[-1].split(" ended=", 1)[0]

    def stick(title):  # the page in front starts a script that never ends
        wink.evaluate(f"setTimeout(() => {{ document.title = '{title}'; for (;;) {{}} }}, 30); 1")
        wink.wait(f"({title})", lambda s: active(s) == title)

    marks, cards = set(), set()  # what showed on the way: tabs marked as crashed, cards

    def there(title):
        def test(state):
            marks.add(fallen(state))
            cards.add(card(state))
            return active(state) == title and "loading=false" in front(state)
        return test

    for name in ("one", "two", "three"):
        wink.run(("open " if name == "one" else "navigate ") + f"{web}/page/{name}")
        wink.wait(f"(page {name})", there(f"Page {name}"))
    count = ended(wink.state())
    marks.clear()

    # Reload, an address on the same site, Back and a page picked from the Back list all need the page's own
    # process to take the new page in. A page stuck in a script never does: its process is ended, and what was
    # asked for is asked again.
    stick("stuck")
    wink.run("reload")
    state = wink.wait("a page stuck in a script is reloaded all the same", there("Page three"), timeout=40)
    answer = wink.evaluate("document.title + ' / ' + (1 + 1)")
    check("and works again", answer == "ok Page three / 2", answer)
    check("its process was ended for that, which doesn't show as a crash",
          ended(state) == count + 1 and marks == {"[]"}, f"{ended(state)} {marks}")
    stick("stuck again")
    wink.run(f"navigate {web}/page/four")
    state = wink.wait("it makes way for an address on its own site", there("Page four"), timeout=40)
    check("with the way back still there", "back=true" in front(state), front(state))
    stick("stuck a third time")
    wink.run("back")
    wink.wait("for Back", there("Page three"), timeout=40)
    stick("stuck a fourth time")
    wink.run("history-pick back 1")
    state = wink.wait("and for a page further back, picked from the list", there("Page one"), timeout=40)
    check("each time by ending that one process", ended(state) == count + 4 and marks == {"[]"}, f"{ended(state)} {marks}")

    # A page that asks in a loop holds its tab the same way.
    wink.evaluate("setTimeout(() => { document.title = 'asking'; for (;;) alert('You can never leave.') }, 30); 1")
    wink.wait("(a page that asks for ever)", lambda s: active(s) == "asking" and "You can never leave." in card(s))
    cards.clear()
    wink.run(f"navigate {web}/page/five")
    state = wink.wait("a page that asks for ever makes way too", there("Page five"), timeout=40)
    check("with no further card on the way", cards == {""} and ended(state) == count + 5, f"{cards} {ended(state)}")

    # Stuck in something that is no script (Chromium's own address for it hangs the page's process).
    wink.run('cdp Page.navigate {"url":"chrome://hang"}')
    time.sleep(2)
    wink.run("reload")
    state = wink.wait("so does a page stuck outside any script", there("Page five"), timeout=40)
    # (The tab still has the page's title from before the hang, and isn't loading for a moment before
    # the new process loads it again: a slow Mac can ask the page then, before its title is back.)
    answers = []
    check("which works again as well", eventually(lambda: answers.append(wink.evaluate("document.title + ' / ' + (1 + 1)"))
                                                  or answers[-1] == "ok Page five / 2", 20) and marks == {"[]"},
          f"{answers[-3:]} {marks}")
    count = ended(state)

    # Stop means stop.
    stick("stuck and stopped")
    wink.run("reload")
    wink.run("stop")
    time.sleep(7)
    state = wink.state()
    check("after Stop the page is left as it is", active(state) == "stuck and stopped" and ended(state) == count,
          f"{active(state)} {ended(state)}")
    wink.run("reload")
    state = wink.wait("until Reload is asked for again", there("Page five"), timeout=40)
    check("(one more process ended)", ended(state) == count + 1, str(ended(state)))
    count = ended(state)

    # A page that is only busy for a while gets its word in soon enough, and is waited for.
    wink.evaluate("setTimeout(() => { document.title = 'busy'; const end = Date.now() + 2500; while (Date.now() < end) {} }, 30); 1")
    wink.wait("(a page busy for a couple of seconds)", lambda s: active(s) == "busy")
    wink.run("reload")
    state = wink.wait("a page that is only busy for a while is waited for", there("Page five"), timeout=40)
    check("and is not ended", ended(state) == count, str(ended(state) - count))

    # A window a page opened shares that page's process: stuck together, they go together, and the one
    # nobody asked about says that it stopped.
    wink.run(f"open {web}/opens")
    wink.wait("(a page that opens a window at a click)", lambda s: active(s) == "Opens none" and "loading=false" in front(s))
    wink.run("gesture document.getElementById('b').click()")
    wink.wait("(and its window, in a tab)", lambda s: active(s) == "Page clicked" and "Clicked got" in titles(s) and "loading=false" in front(s))
    stick("stuck with company")
    wink.run("reload")
    state = wink.wait("a stuck page that shares its process is reloaded as well", there("Page clicked"), timeout=40)
    check("the page it shared the process with says that it stopped", fallen(state) == '["Clicked got"]' and ended(state) == count + 1,
          f"{fallen(state)} {ended(state) - count}")
    wink.run("select-title Clicked got")
    wink.wait("(that one)", lambda s: active(s) == "Clicked got")
    wink.run("reload")
    wink.wait("and comes back with Reload", lambda s: fallen(s) == "[]" and active(s) == "Opens none" and "loading=false" in front(s))
    wink.run("close")
    wink.wait("(closed)", lambda s: "Opens none" not in titles(s))
    wink.run("select-title Page clicked")
    wink.wait("(the other)", lambda s: active(s) == "Page clicked")
    wink.run("close")
    wink.wait("(closed too)", lambda s: "Page clicked" not in titles(s))
    wink.run("select-title Page five")
    state = wink.wait("(back on the first tab)", lambda s: active(s) == "Page five")
    count = ended(state)

    # None of that is for a page that is merely slow to come: the page being left answers, or there is none.
    wink.run(f"navigate {web}/slow/same")
    wink.wait("a page that is only slow to come is waited for", there("Slow same"), timeout=60)
    wink.run(f"open {web}/slow/new")
    wink.wait("in a new tab too", there("Slow new"), timeout=60)
    wink.run('cdp Page.navigate {"url":"chrome://kill"}')
    wink.wait("(its process dies)", lambda s: fallen(s) == '["Slow new"]')
    wink.run("reload")
    state = wink.wait("and after a crash", lambda s: fallen(s) == "[]" and active(s) == "Slow new" and "loading=false" in front(s),
                      timeout=60)
    check("no process was ended for any of them", ended(state) == count, str(ended(state)))
    stick("stuck before a slow page")
    marks.clear()
    wink.run(f"navigate {web}/slow/after")
    state = wink.wait("a stuck page makes way for a slow one", there("Slow after"), timeout=60)
    check("which is then waited for like any other", ended(state) == count + 1 and marks == {"[]"}, f"{ended(state)} {marks}")
    # A page from another site comes from another process, which is at it already: nothing is asked for twice.
    hits = Site.hits.get("/slow/elsewhere", 0)
    stick("stuck before a slow page elsewhere")
    wink.run(f"navigate http://{THIRD_HOST}:{WEB_PORT}/slow/elsewhere")
    state = wink.wait("and for a slow one on another site", there("Slow elsewhere"), timeout=60)
    check("which is asked for once", Site.hits.get("/slow/elsewhere", 0) == hits + 1 and marks == {"[]"},
          f"{Site.hits.get('/slow/elsewhere', 0) - hits} {ended(state) - count} {marks}")
    wink.run("close")
    wink.wait("(that tab closed)", lambda s: active(s) == "Slow same")
    wink.run("close")
    wink.wait("(and the other)", lambda s: "Slow same" not in titles(s))


@section
def spelling(wink, web, secure):
    """A word spelled wrong, right-clicked, offers its fixes first, from the Mac's own spelling checker."""
    wink.run(f"open {web}/spell")
    wink.wait("(a page to write in)", lambda s: active(s) == "Spell" and "loading=false" in front(s))

    def write(field, text):  # as typed: the word is checked once it is finished
        wink.run(f"eval document.getElementById('{field}').focus(); 1")
        time.sleep(0.3)
        wink.run('cdp Input.insertText {"text": "' + text + '"}')

    def menu(field):  # its right-click menu (never "Learn Spelling": that would teach this Mac's own dictionary)
        return wink.output("context-menu #" + field, "menu.txt").splitlines()

    def text(field):
        return wink.output(f"eval document.getElementById('{field}').textContent", "eval.txt").strip().removeprefix("ok ")

    def spelling():  # Edit › Spelling and Grammar › Check Spelling While Typing, as listed there
        return [item for item in wink.output("menu Edit | Spelling and Grammar", "menubar.txt").splitlines()
                if item.startswith("Check Spelling While Typing")]

    if "Check Spelling While Typing (on)" not in spelling():  # (left off by a run that stopped halfway)
        wink.run("menu-pick Edit | Spelling and Grammar | Check Spelling While Typing")
    check("Edit › Spelling and Grammar › Check Spelling While Typing is ticked",
          spelling() == ["Check Spelling While Typing (on)"], spelling())
    write("note", "recieve ")
    if not eventually(lambda: menu("note")[:1] == ["receive"], 8):
        # (The Mac's spelling service, woken for the run's first word, can answer before it is ready, and the
        # engine asks again only when the text changes: as typing on would, the word is written again, once.)
        wink.run("eval document.getElementById('note').textContent = ''; 1")
        write("note", "recieve ")
        eventually(lambda: menu("note")[:1] == ["receive"], 15)
    listed = menu("note")
    check("a word spelled wrong, right-clicked, offers its fixes first", listed[:1] == ["receive"], listed)
    check("then Learn Spelling, and then the editing commands",
          "Learn Spelling" in listed and "Cut" in listed and listed.index("Learn Spelling") < listed.index("Cut"), listed)
    check("each part set apart once", all(not (a == b == "-") for a, b in zip(listed, listed[1:]))
          and listed[-1] != "-", listed)
    wink.run("context-menu #note | receive")
    check("picking a fix puts it in the word's place", eventually(lambda: text("note") == "receive"), text("note"))

    write("fine", "receive ")
    time.sleep(2.0)  # (longer than a wrong word took to be marked)
    listed = menu("fine")
    check("a word spelled right has nothing of the kind",
          "Undo" in listed and "Learn Spelling" not in listed
          and all(item == "-" or item.startswith(("Look Up “", "Translate “")) for item in listed[:listed.index("Undo")]),
          listed)

    # Wink reads English, French and German here (WINK_DEBUG_LANGUAGES). The engine's own guesses
    # were English ones only: none for this word, and "fender, fencer" for the French one.
    write("german", "Schmeterling ")
    eventually(lambda: menu("german")[:1] == ["Schmetterling"])
    listed = menu("german")
    check("a German word spelled wrong gets its German fix", listed[:1] == ["Schmetterling"], listed)
    wink.run("context-menu #german | Schmetterling")
    check("which, picked, takes the word's place", eventually(lambda: text("german") == "Schmetterling"), text("german"))
    write("french", "fenetre ")
    eventually(lambda: menu("french")[:1] == ["fenêtre"])
    listed = menu("french")
    check("a French one its French fixes, accents and all", listed[:1] == ["fenêtre"] and "fender" not in listed, listed)

    wink.run("menu-pick Edit | Spelling and Grammar | Check Spelling While Typing")
    check("chosen, it is no longer ticked", spelling() == ["Check Spelling While Typing"], spelling())
    time.sleep(1.0)
    write("later", "recieve ")
    time.sleep(2.0)
    listed = menu("later")
    check("with Check Spelling While Typing turned off, no word is marked", "receive" not in listed
          and "Learn Spelling" not in listed, listed)
    wink.run("menu-pick Edit | Spelling and Grammar | Check Spelling While Typing")
    write("again", "recieve ")
    check("turned on again, words are checked as before", eventually(lambda: menu("again")[:1] == ["receive"]), menu("again"))

    wink.run(f"private {web}/spell")
    wink.wait("(a private window to write in)", lambda s: "front=true private=true" in s and active(s) == "Spell"
              and "loading=false" in front(s))
    write("note", "recieve ")
    check("a private window checks spelling too", eventually(lambda: menu("note")[:1] == ["receive"]), menu("note"))
    wink.run("menu-pick Edit | Spelling and Grammar | Check Spelling While Typing")
    time.sleep(1.0)
    write("fine", "recieve ")
    time.sleep(2.0)
    listed = menu("fine")
    check("and the setting reaches it while it is open", "receive" not in listed and "Learn Spelling" not in listed, listed)
    wink.run("menu-pick Edit | Spelling and Grammar | Check Spelling While Typing")
    wink.run("close-window")
    wink.wait("(the private window is closed)", lambda s: "private=true" not in s and active(s) == "Spell")
    check("and nobody was asked about any of it: no spelling service, no dictionary fetched", EAR.heard == [], EAR.heard)
    wink.run("navigate https://redirector.gvt1.com/ear")
    check("(where it would have been heard)", eventually(lambda: "redirector.gvt1.com" in EAR.heard), EAR.heard)
    wink.run("close")


@section
def private(wink, web, secure):
    """A private window's tabs are offered in that window and in no other."""
    def rows(typed):
        wink.run("address", "address-type " + typed)
        found = wink.wait(f"suggestions for “{typed}”", lambda s: "rows=[]" not in address(s) and "dropdown=hidden" not in address(s))
        listed = address(found).split(" rows=[", 1)[1].split("] dropdown=", 1)[0]
        wink.run("address-key escape")
        return listed

    wink.run(f"open {web}/page/keep-usual")
    wink.wait("an ordinary tab", lambda s: active(s) == "Page keep-usual" and "loading=false" in front(s))
    wink.run(f"open {web}/page/other")
    wink.wait("and another in front of it", lambda s: active(s) == "Page other" and "loading=false" in front(s))
    wink.run(f"private {web}/page/keep-secret")
    wink.wait("a private window", lambda s: "front=true private=true" in s and active(s) == "Page keep-secret"
              and "loading=false" in front(s))
    wink.run(f"open {web}/page/aside")
    wink.wait("with a second tab in front", lambda s: active(s) == "Page aside" and "loading=false" in front(s))

    listed = rows("keep")
    check("the private window offers its own tab", "tab:Page keep-secret" in listed, listed)
    check("and none of the other windows'", "keep-usual" not in listed, listed)
    wink.run("window 0")
    wink.wait("the ordinary window in front", lambda s: "front=true private=false" in s)
    listed = rows("keep")
    check("the ordinary window offers its own tab", "tab:Page keep-usual" in listed, listed)
    check("and nothing from the private window", "secret" not in listed, listed)
    listed = rows("secret")
    check("not even when asked for by name", "keep-secret" not in listed.replace("search:secret", ""), listed)
    wink.run("window 1")
    wink.wait("the private window in front", lambda s: "front=true private=true" in s)
    wink.run("close-window")
    wink.wait("and closed", lambda s: "private=true" not in s)


@section
def reader(wink, web, secure):
    """Reader shows a page's article alone, runs nothing of the page's, and leaves the page as it was."""
    def shown(state):  # the line of the tab in front, Reader on or not
        title = active(state)
        for line in lines(window(state), "tab "):
            if f" title={title} owner=" in line:
                return line
        return ""

    def mode(state):  # the tab in front: Reader "on", "available", or "-"
        line = shown(state)
        return line.split(" reader=", 1)[1].split(" ", 1)[0] if " reader=" in line else ""

    def keys(state):  # whose the keys are: "page", "reader", "chrome"…
        found = [line.split(" of=", 1)[1].split(" ", 1)[0] for line in lines(window(state), "first responder=")]
        return found[0] if found else ""

    def item():  # the View menu's Reader item, as it would open
        return [entry for entry in wink.output("menu View", "menubar.txt").splitlines() if "Reader" in entry]

    def button(state):  # the address bar's Reader button: "x,y,show|hide" (where a real click goes), or ""
        found = [part.split("=", 1)[1] for line in lines(window(state), "buttons ") for part in line.split() if part.startswith("Reader=")]
        return found[0] if found else ""

    def press(state):  # a real click on the Reader button
        x, y, _ = button(state).split(",")
        wink.run(f"click {x} {y}")

    def info():
        return wink.output("reader-info", "reader.txt")

    def read(script):  # runs in Reader's page
        return wink.output("reader-eval " + script.replace("\n", " "), "eval.txt").removeprefix("ok ")

    def leaks():
        return [path for _, _, path in Site.seen if path.startswith("/leak")]

    def asked(path):
        return [seen for _, _, seen in Site.seen if seen == path]

    def find(state):
        return (lines(window(state), "find ") or [""])[0]

    def link(href):  # the middle of its first line, scrolled into sight: where in Reader's page, and where in the window
        where = read("(() => { const a = [...document.links].find(a => a.getAttribute('href') === '" + href + "'); "
                     "a.scrollIntoView({block: 'center'}); const r = a.getClientRects()[0]; "
                     "return Math.round(r.left + r.width / 2) + ',' + Math.round(r.top + r.height / 2); })()").split(",")
        frame = (lines(window(wink.state()), "root=") or [""])[0].split("content={{")[1].split("}")[0].split(", ")
        page_x, page_y = int(where[0]), int(where[1])
        return page_x, page_y, int(float(frame[0])) + page_x, int(float(frame[1])) + page_y

    def there(page_x, page_y):  # which link a click at that place in Reader's page lands on
        return read(f"document.elementFromPoint({page_x}, {page_y})?.closest('a')?.getAttribute('href')")

    def drawn():  # Reader's page has drawn a frame since (a click before that lands on nothing)
        return read("Promise.race([new Promise(r => requestAnimationFrame(() => requestAnimationFrame(() => r('drawn')))),"
                    " new Promise(r => setTimeout(() => r('no frame'), 3000))])")

    def tabs_here(state):  # the front window's tabs, by their ids (earlier sections leave tabs of the same names)
        return {line.split()[1] for line in lines(window(state), "tab ")}

    tabs_before = tabs_here(wink.state())

    # A page that is no article: no Reader for it.
    wink.run(f"open {web}/page/plain")
    wink.wait("a page that is no article", lambda s: active(s) == "Page plain" and "loading=false" in shown(s))
    time.sleep(2.5)  # (past the second look, for pages that build themselves)
    state = wink.state()
    check("has no Reader", mode(state) == "-", shown(state))
    check("View › Show Reader is greyed out for it", item() == ["Show Reader (off)"], item())
    check("and the address bar has no Reader button", button(state) == "", lines(window(state), "buttons "))

    # An article.
    wink.run(f"navigate {web}/article")
    state = wink.wait("an article's page offers Reader", lambda s: active(s) == "The Quiet Harbour | Tidewater Journal"
                      and mode(s) == "available")
    check("View › Show Reader is there for it", item() == ["Show Reader"], item())
    check("and so is the address bar's Reader button", button(state).endswith(",show"), lines(window(state), "buttons "))
    wink.evaluate("window.mark = 'kept'; scrollTo(0, 120); 1")
    # The keys to the page: a real click on a bare spot in it.
    frame = (lines(window(state), "root=") or [""])[0].split("content={{")[1].split("}")[0].split(", ")
    width, height = (float(number) for number in (lines(window(state), "root=") or [""])[0].split("content={{")[1]
                     .split("}, {", 1)[1].split("}")[0].split(", "))
    spot_x, spot_y = int(width) - 30, int(height) - 30
    check("(a bare spot on the page)", wink.evaluate(f"document.elementFromPoint({spot_x}, {spot_y})?.closest('a, button, input') ?? 'bare'")
          == "ok bare")
    wink.run(f"click {int(float(frame[0])) + spot_x} {int(float(frame[1])) + spot_y}")
    state = wink.wait("(the keys are the page's)", lambda s: keys(s) == "page")
    # The page's own script, watching every look into the page that goes through its own world.
    wink.evaluate("window.looks = 0; for (const kind of [Document.prototype, Element.prototype]) { const own = kind.querySelectorAll; "
                  "kind.querySelectorAll = function () { window.looks++; return own.apply(this, arguments) } } 1")
    wink.run("menu-pick View | Show Reader")
    state = wink.wait("View › Show Reader shows Reader", lambda s: mode(s) == "on")
    shown_info = info()
    check("Reader is over the page, in this window, and the page hides behind it",
          shown_info.startswith("on profile=same private=false window=own hidden=false ") and " page-hidden=true " in shown_info
          and int(shown_info.split(" above=", 1)[1].split(">", 1)[0]) > int(shown_info.split(">", 1)[1].split(" ", 1)[0]), shown_info)
    check("the menu item is now Hide Reader", item() == ["Hide Reader"], item())
    check("and the button, filled now, hides it", button(state).endswith(",hide"), lines(window(state), "buttons "))
    check("Reader read the page in Wink's own world of it: the page's script saw nothing of that",
          wink.evaluate("window.looks + ',' + window.mark") == "ok 0,kept", wink.evaluate("window.looks + ',' + window.mark"))
    check("Reader's page is up", eventually(lambda: read("document.readyState") == "complete", 10), read("document.readyState"))
    wink.wait("the keys, in the page before, are Reader's now", lambda s: keys(s) == "reader")

    # What Reader shows: the article, all of it, and nothing else of the page.
    check("its title, without the site's name after it", read("document.querySelector('h1').textContent") == "The Quiet Harbour")
    check("its site", read("document.querySelector('.site').textContent") == "Tidewater Journal")
    details = read("document.querySelector('.details').textContent")
    check("who wrote it, when, and how long it takes to read", details.startswith("By Mara Lind · ") and "2026" in details
          and details.endswith(" · 1 min read"), details)
    text = read("document.querySelector('.content').textContent")
    check("the article's words, headings, list, quote and code",
          all(part in text for part in (ARTICLE_TEXT[0][:60], ARTICLE_TEXT[1][:60], ARTICLE_TEXT[2][:60], ARTICLE_TEXT[3][:60],
                                       "Low tide", "Rope, tarred and coiled", "never needs winding", "high water 06:42",
                                       "Boats at rest by the north wall.")), text[:300])
    check("and nothing from around it: menu, advert, sidebar, comments, footer, share box, what was hidden",
          not [part for part in ("Sport", "Sponsored", "Most read", "Leave a comment", "Tidewater Journal", "marmalade",
                                 "Share this story", "Loading") if part in text], text)
    check("the title and the author once, at the top, not again in the article",
          read("[...document.querySelectorAll('.content h2')].map(h => h.textContent).join('|')") == "Low tide"
          and "Mara Lind" not in text, text[:200])
    check("its pictures, the lazy one too, and not the one-pixel counter",
          read("[...document.images].map(i => i.getAttribute('src') + ' ' + i.alt).join('|')")
          == f"{web}/picture/harbour.png Boats at rest|{web}/picture/lazy.png Nets drying",
          read("[...document.images].map(i => i.getAttribute('src')).join('|')"))
    check("which it asks for itself: the lazy one, never asked for by the page", eventually(lambda: asked("/picture/lazy.png") != []),
          [asked("/picture/lazy.png"), info()])
    check("(this site is on this Mac: Reader's page is let reach it, as the page itself could)", " asked=256" in info(), info())
    check("Reader's page is Wink's own, at an address no page can link to, and a secure one",
          read("location.protocol + ' ' + isSecureContext") == "wink-reader: true", read("location.href"))
    check("its links, to pages; a script's link is only its words",
          read("[...document.links].map(a => a.getAttribute('href')).join('|')") == f"{web}/page/onward|{web}/page/elsewhere"
          and "a script link" in text, read("[...document.links].map(a => a.getAttribute('href')).join('|')"))
    check("words that read like markup stay words", "onerror=\"fetch('/leak/text')\"" in text
          and read("document.querySelectorAll('.content img').length") == "2", text[:400])
    check("no script, frame, template, form or handler in Reader's page",
          read("document.querySelectorAll('script, iframe, template, form, object, embed').length + ',' + "
               "[...document.querySelectorAll('*')].filter(e => [...e.attributes].some(a => a.name.startsWith('on'))).length") == "0,0")
    check("and a policy that lets none run, should one ever get in",
          "default-src 'none'" in read("document.querySelector('meta[http-equiv=Content-Security-Policy]').content"))
    read(f"new Image().src = '{web}/picture/beacon.png'; 'sent'")
    check("(a picture asked for from Reader's page does reach the site)", eventually(lambda: asked("/picture/beacon.png") != []))
    sent = [(referer, cookie) for path, referer, cookie in Site.pictures if path in ("/picture/lazy.png", "/picture/beacon.png")]
    check("and the site isn't told where its pictures are shown, nor who by: no Referer, no cookie",
          sent and all(sent_with == (None, None) for sent_with in sent)
          and any(path == "/picture/harbour.png" and cookie == "tide=high" for path, _, cookie in Site.pictures),
          Site.pictures[-5:])
    read("(() => { const s = document.createElement('script'); "
         f"s.textContent = \"new Image().src = '{web}/leak/inline-script'\"; document.body.append(s); "
         f"const d = document.createElement('div'); d.innerHTML = '<img src=\"{web}/bare/404\" "
         f"onerror=\"this.src = \\'{web}/leak/handler\\'\">'; document.body.append(d); return 'put in'; }})()")
    time.sleep(1.5)
    check("a script or a handler put into Reader's page doesn't run", leaks() == [], leaks())

    # Find looks in what is on show.
    wink.run("find lighthouse", "menu-pick Edit | Find Next")
    state = wink.wait("Find in Reader counts Reader's words", lambda s: "visible=true query=lighthouse match=" in find(s)
                      and find(s).endswith("/2"))

    # Leaving Reader: the page, as it was.
    press(state)
    state = wink.wait("a click on the button hides Reader, and the page is back",
                      lambda s: mode(s) == "available" and " hidden=false " in shown(s))
    check("as it was: not loaded again, scrolled where it was", wink.evaluate("window.mark + ',' + scrollY") == "ok kept,120",
          wink.evaluate("window.mark + ',' + scrollY"))
    wink.wait("the keys are the page's again", lambda s: keys(s) == "page")
    check("no Reader left anywhere", info() == "off", info())
    wink.wait("Find, still open, now counts the page's words", lambda s: "visible=true query=lighthouse" in find(s) and find(s).endswith("/4"))
    wink.run("find-close")
    state = wink.wait("(Find closed)", lambda s: "find visible=false" in find(s))

    # Links in Reader.
    press(state)
    wink.wait("the button shows Reader again", lambda s: mode(s) == "on")
    check("(its page is up)", eventually(lambda: read("document.readyState") == "complete", 10))
    tabs = len(titles(wink.state()))
    page_x, page_y, x, y = link(f"{web}/page/elsewhere")
    check("(Reader has drawn, and the link is where the click goes)", drawn() == "drawn"
          and there(page_x, page_y) == f"{web}/page/elsewhere", (page_x, page_y, there(page_x, page_y)))
    wink.run(f"click {x} {y} cmd")
    state = wink.wait("a ⌘-click on a link in Reader opens it in a tab behind",
                      lambda s: len(titles(s)) == tabs + 1 and "Page elsewhere" in titles(s))
    check("and Reader stays", mode(state) == "on" and active(state) == "The Quiet Harbour | Tidewater Journal", shown(state))
    page_x, page_y, x, y = link(f"{web}/page/onward")
    check("(drawn again, and that link is where this click goes)", drawn() == "drawn"
          and there(page_x, page_y) == f"{web}/page/onward", (page_x, page_y, there(page_x, page_y)))
    wink.run(f"click {x} {y}")
    state = wink.wait("a click on a link in Reader takes the tab there, and Reader goes",
                      lambda s: active(s) == "Page onward" and mode(s) == "-" and "loading=false" in shown(s))
    check("in the same tab", len(titles(state)) == tabs + 1, titles(state))
    check("Reader is gone", info() == "off", info())
    wink.run("menu-pick History | Back")
    wink.wait("Back is the article again, and Reader is there for it", lambda s: active(s) == "The Quiet Harbour | Tidewater Journal"
              and mode(s) == "available")

    # The page going elsewhere by itself takes Reader with it.
    wink.run("menu-pick View | Show Reader")
    wink.wait("Reader once more", lambda s: mode(s) == "on")
    wink.evaluate("setTimeout(() => { location.href = '/page/away' }, 50); 1")
    wink.wait("the page leaving by itself ends Reader", lambda s: active(s) == "Page away" and mode(s) == "-")
    check("and nothing of it is left", info() == "off", info())

    # A page that puts its article up a moment after loading.
    wink.run(f"navigate {web}/late-article")
    wink.wait("a page that writes its article in later", lambda s: active(s) == "Late Harbour" and "loading=false" in shown(s))
    wink.wait("is offered Reader once the article is there", lambda s: mode(s) == "available", timeout=8)

    # A tab with Reader on, moved to a window of its own and back.
    wink.run("menu-pick View | Show Reader")
    wink.wait("Reader for it", lambda s: mode(s) == "on")
    windows = len(lines(wink.state(), "browser window:"))
    wink.run("menu-pick Window | Move Tab to New Window")
    state = wink.wait("moved to a window of its own", lambda s: len(lines(s, "browser window:")) == windows + 1 and mode(s) == "on")
    moved = info()
    check("Reader goes along, over its page, in the new window", moved.startswith("on profile=same private=false window=own hidden=false ")
          and " page-hidden=true " in moved, moved)
    check("and still answers there", read("document.querySelector('h1').textContent") == "Late Harbour")
    wink.run("menu-pick Window | Merge All Windows")
    state = wink.wait("and merged back", lambda s: len(lines(s, "browser window:")) == windows)
    wink.run("select-title Late Harbour")
    state = wink.wait("(in front again)", lambda s: active(s) == "Late Harbour")
    check("Reader is still on, in this window", mode(state) == "on" and info().startswith("on profile=same private=false window=own hidden=false "),
          info())

    # Put to sleep, a tab takes its Reader down with its page.
    wink.run("select-title Page elsewhere")
    wink.wait("(another tab in front)", lambda s: active(s) == "Page elsewhere")
    wink.run("sleep-now Late Harbour")
    state = wink.wait("a tab put to sleep with Reader on", lambda s: [line for line in lines(window(s), "tab ")
                                                                    if " title=Late Harbour " in line and "asleep=true" in line])
    check("has no Reader any more", [line for line in lines(window(state), "tab ") if " title=Late Harbour " in line
                                     and " reader=- " in line], lines(window(state), "tab "))

    # A private window's Reader is private too.
    wink.run(f"private {web}/article")
    wink.wait("an article in a private window", lambda s: "front=true private=true" in s and mode(s) == "available")
    wink.run("menu-pick View | Show Reader")
    wink.wait("Reader there", lambda s: mode(s) == "on")
    private_info = info()
    check("is the private window's own, with its profile", private_info.startswith("on profile=same private=true "), private_info)
    wink.run("close-window")
    wink.wait("(the private window closed)", lambda s: "private=true" not in s)

    # An article from out on the web gets no way into this Mac through Reader
    # (this name is only mapped to the test's server here, as any name could be).
    lazy_before = [host for _, host, path in Site.seen if path == "/picture/lazy.png"]
    wink.run(f"open http://{THIRD_HOST}:{WEB_PORT}/article")
    wink.wait("an article from a site out on the web", lambda s: active(s) == "The Quiet Harbour | Tidewater Journal"
              and f"{THIRD_HOST}:{WEB_PORT}/article" in shown(s) and mode(s) == "available")
    wink.run("menu-pick View | Show Reader")
    wink.wait("Reader for it", lambda s: mode(s) == "on")
    check("Chromium asks before Reader's page reaches this Mac, and Wink says no: the pictures stay out",
          eventually(lambda: read("[...document.images].every(i => i.complete) && "
                                  "[...document.images].map(i => i.naturalWidth).join(',')") == "0,0") and " asked=256" in info(),
          [read("[...document.images].map(i => i.complete + ' ' + i.naturalWidth).join('|')"), info()])
    check("and the site on this Mac is never even asked",
          [host for _, host, path in Site.seen if path == "/picture/lazy.png"] == lazy_before, Site.seen[-6:])

    check("nothing in all this asked for anything it shouldn't have", leaks() == [], leaks())
    for title in ("Page elsewhere", "Late Harbour", "The Quiet Harbour | Tidewater Journal"):  # (the last of each name: this section's)
        wink.run(f"select-title {title}", "close")
    wink.wait("(this section's tabs closed, and only those)", lambda s: tabs_here(s) == tabs_before)


@section
def tabdrag(wink, web, secure):
    """A tab dragged by its row: along its list, to another window's list, onto another window, or out into a window of its own."""
    # (No real drag: one would take the Mac's own mouse. "tab-drag" has a row hand over its tab as SwiftUI asks it to,
    # "tab-drop" brings it over a row through AppKit's drop methods, as a drag does, and "tab-drag-end" ends the drag
    # where nothing took it in, as AppKit tells Wink. Which of Wink's windows is under the pointer then, AppKit says,
    # and this hidden copy's windows, see-through, are under no pointer: "over=n" says it for it.)
    def menu(name):
        return wink.output(f"menu {name}", "menubar.txt").splitlines()

    def count(state):
        return state.count("browser window:")

    def blocks(state):  # each window's part of the state, in the order "window n" counts them
        return ["browser window:" + block for block in ("\n" + state).split("\nbrowser window:")[1:]]

    def tabs_of(block):
        return [line.split(" title=", 1)[1].split(" owner=", 1)[0] for line in lines(block, "tab ")]

    def index(state, title):  # the window that holds the tab of that title
        return next(i for i, block in enumerate(blocks(state)) if f" title={title} owner=" in block)

    def frame(block):  # a window's frame: x, y (from the screen's bottom), width, height
        found = re.search(r" frame=\{\{([-\d.]+), ([-\d.]+)\}, \{([-\d.]+), ([-\d.]+)\}\}", block.splitlines()[0])
        return tuple(float(n) for n in found.groups()) if found else None

    def dragging(state):  # the tab being dragged, or "-"
        found = lines(state, "tab drag ")
        return found[0].split(" dragged=", 1)[1] if found else ""

    def drag(title):
        wink.run(f"tab-drag {title}")
        wink.wait(f"(dragging {title})", lambda s: dragging(s) == title)

    def let_go(where):
        wink.run(f"tab-drag-end {where}")
        return wink.wait("(the drag over)", lambda s: dragging(s) == "-")

    def kept():
        return wink.evaluate("window.kept").strip()

    def placed(point, size, grab=(70, 96)):  # where a window for a tab let go of at `point` goes: on the screen, the tab
        vx, vy, vw, vh = visible                # under the pointer, held where it was held (else where the sidebar's rows are)
        w, h = min(size[0], vw), min(size[1], vh)
        x, y = point[0] - grab[0], point[1] + grab[1] - size[1]
        return (min(max(x, vx), vx + vw - w), min(max(y, vy), vy + vh - h), w, h)

    state = wink.state()
    found = re.search(r"^screen frame=\{\{0, 0\}, .*? visible=\{\{([-\d.]+), ([-\d.]+)\}, \{([-\d.]+), ([-\d.]+)\}\}", state, re.M)
    visible = tuple(float(n) for n in found.groups()) if found else (0, 0, 1440, 900)
    before, tabs_before = count(state), {line.split()[1] for line in lines(window(state), "tab ")}
    gone = after(menu("History"), "[Recently Closed]")

    wink.run(f"new-window {web}/page/drag-a")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and active(s) == "Page drag-a"
              and "loading=false" in front(s))
    for name in ("drag-b", "drag-c", "drag-d"):
        wink.run(f"open {web}/page/{name}")
        wink.wait(f"(a tab: {name})", lambda s, name=name: active(s) == f"Page {name}" and "loading=false" in front(s))
    wink.run("window-frame {{200, 150}, {900, 640}}")  # (room around it on any screen)
    state = wink.wait("(the window a size that leaves room around it)", lambda s: frame(window(s)) == (200, 150, 900, 640))
    check("Wink hears where a tab's drag ends, and keeps its picture from sliding back to the row first",
          "tab drag listening=true steady=true " in state, lines(state, "tab drag"))

    # What a row hands over.
    kinds = wink.output("tab-drag Page drag-b", "dragtypes.txt").split()
    check("a tab's drag carries Wink's own kind of thing, and only that: dropped in a page or another app, it is nothing there",
          kinds == ["app.wink.browser.tab"], kinds)

    # Along its own list.
    dropped = wink.output("tab-drop Page drag-a", "drop.txt")
    state = wink.wait("dropped on a row of its own list, a tab goes before that row",
                      lambda s: titles(s) == ["Page drag-b", "Page drag-a", "Page drag-c", "Page drag-d"])
    check("(the row takes it, as a move)", dropped == "entered=16 updated=16 taken=true", dropped)
    state = let_go("40 40")
    check("and when the drag ends there, nothing more happens: no window", count(state) == before + 1
          and titles(state) == ["Page drag-b", "Page drag-a", "Page drag-c", "Page drag-d"], (count(state), titles(state)))

    # Given up, or let go of over its own window.
    drag("Page drag-c")
    state = let_go("300 300 held")
    check("a drag given up (Esc, the button still down) leaves the tab where it was",
          count(state) == before + 1 and titles(state) == ["Page drag-b", "Page drag-a", "Page drag-c", "Page drag-d"],
          (count(state), titles(state)))
    drag("Page drag-c")
    state = let_go(f"500 400 over={index(state, 'Page drag-c')}")
    check("a tab let go of over its own window, where no list took it, stays where it was",
          count(state) == before + 1 and titles(state) == ["Page drag-b", "Page drag-a", "Page drag-c", "Page drag-d"],
          (count(state), titles(state)))

    # Out of Wink: a window of its own, there.
    wink.run("select-title Page drag-d")
    wink.wait("(the last tab in front)", lambda s: active(s) == "Page drag-d")
    wink.evaluate("window.kept = 'still here'; 1")
    point = (int(visible[0]) + 300, int(visible[1] + visible[3]) - 150)
    drag("Page drag-d")
    wink.run("tab-drag-began 250 670")  # (held 50 in and 120 down from the top left of its window, at 200, 150 + 640)
    let_go(f"{point[0]} {point[1]}")
    state = wink.wait("let go of outside Wink, a tab goes into a window of its own, in front",
                      lambda s: count(s) == before + 2 and titles(s) == ["Page drag-d"])
    check("there: as big as the window it left, the tab under the pointer, held where it was held",
          frame(window(state)) == placed(point, (900, 640), (50, 120)), (point, frame(window(state)), placed(point, (900, 640), (50, 120))))
    check("its page is the very same, not loaded again", kept() == "ok still here", kept())
    check("the window it left keeps its other tabs", tabs_of(blocks(state)[index(state, "Page drag-a")])
          == ["Page drag-b", "Page drag-a", "Page drag-c"], tabs_of(blocks(state)[index(state, "Page drag-a")]))

    # Onto another of Wink's windows.
    wink.run(f"window {index(state, 'Page drag-a')}")
    wink.wait("(the first window in front again)", lambda s: "Page drag-a" in titles(s))
    drag("Page drag-c")
    let_go(f"300 300 over={index(state, 'Page drag-d')}")
    state = wink.wait("let go of over another of Wink's windows, a tab joins it, after its tabs, and that window comes to the front",
                      lambda s: titles(s) == ["Page drag-d", "Page drag-c"] and active(s) == "Page drag-c")
    check("the window it left keeps its other tabs", tabs_of(blocks(state)[index(state, "Page drag-a")])
          == ["Page drag-b", "Page drag-a"], tabs_of(blocks(state)[index(state, "Page drag-a")]))

    # Onto another window's list.
    wink.run(f"window {index(state, 'Page drag-a')}")
    wink.wait("(the first window in front again)", lambda s: "Page drag-a" in titles(s))
    drag("Page drag-a")
    wink.run(f"window {index(state, 'Page drag-d')}")
    wink.wait("(the other window in front)", lambda s: titles(s) == ["Page drag-d", "Page drag-c"])
    dropped = wink.output("tab-drop Page drag-d", "drop.txt")
    state = wink.wait("dropped on a row of another window's list, a tab goes into that window, before that row, in front",
                      lambda s: titles(s) == ["Page drag-a", "Page drag-d", "Page drag-c"] and active(s) == "Page drag-a")
    check("(that list takes it in, as a move)", dropped == "entered=16 updated=16 taken=true", dropped)
    state = let_go("40 40")
    check("and when the drag ends, nothing more happens: no window", count(state) == before + 2, count(state))
    check("the window it left keeps its last tab", tabs_of(blocks(state)[index(state, "Page drag-b")]) == ["Page drag-b"],
          tabs_of(blocks(state)[index(state, "Page drag-b")]))

    # A window's only tab takes its window along.
    wink.run(f"window {index(state, 'Page drag-b')}")
    wink.wait("(the window with one tab in front)", lambda s: titles(s) == ["Page drag-b"])
    corner = (int(visible[0]) + 5, int(visible[1]) + 5)
    drag("Page drag-b")
    let_go(f"{corner[0]} {corner[1]}")
    state = wink.wait("let go of outside Wink, a window's only tab takes its window there",
                      lambda s: titles(s) == ["Page drag-b"] and frame(window(s)) == placed(corner, (900, 640)))
    check("all of it on the screen, there in its corner, and no window more",
          count(state) == before + 2 and frame(window(state))[:2] == (visible[0], visible[1]), (count(state), frame(window(state))))

    # The last tab out: its window goes, closing nothing.
    drag("Page drag-b")
    wink.run(f"window {index(state, 'Page drag-d')}")
    wink.wait("(the other window in front)", lambda s: titles(s) == ["Page drag-a", "Page drag-d", "Page drag-c"])
    dropped = wink.output("tab-drop Page drag-c", "drop.txt")
    state = wink.wait("dropped on another window's list, a window's last tab goes there, and its window goes",
                      lambda s: count(s) == before + 1 and titles(s) == ["Page drag-a", "Page drag-d", "Page drag-b", "Page drag-c"])
    let_go("40 40")
    check("the window that went isn't listed as a closed one: nothing was closed",
          after(menu("History"), "[Recently Closed]") == gone, after(menu("History"), "[Recently Closed]"))

    # Private and ordinary tabs stay apart.
    wink.run(f"private {web}/page/drag-p")
    wink.wait("(a private window)", lambda s: "front=true private=true" in s and active(s) == "Page drag-p" and "loading=false" in front(s))
    wink.run(f"open {web}/page/drag-q")
    state = wink.wait("(with a second tab)", lambda s: active(s) == "Page drag-q" and "loading=false" in front(s))
    ordinary = ["Page drag-a", "Page drag-d", "Page drag-b", "Page drag-c"]
    drag("Page drag-q")
    state = let_go(f"300 300 over={index(state, 'Page drag-d')}")
    check("a private tab let go of over an ordinary window stays in its private window",
          tabs_of(blocks(state)[index(state, "Page drag-p")]) == ["Page drag-p", "Page drag-q"]
          and tabs_of(blocks(state)[index(state, "Page drag-d")]) == ordinary, [tabs_of(block) for block in blocks(state)])
    drag("Page drag-q")
    wink.run(f"window {index(state, 'Page drag-d')}")
    wink.wait("(the ordinary window in front)", lambda s: titles(s) == ordinary)
    dropped = wink.output("tab-drop Page drag-d", "drop.txt")
    state = let_go("40 40 held")
    check("and an ordinary window's list doesn't take it in", "taken=false" in dropped
          and tabs_of(blocks(state)[index(state, "Page drag-p")]) == ["Page drag-p", "Page drag-q"]
          and titles(state) == ordinary, (dropped, [tabs_of(block) for block in blocks(state)]))
    drag("Page drag-d")
    state = let_go(f"300 300 over={index(state, 'Page drag-p')}")
    check("nor does an ordinary tab go into a private window", titles(state) == ordinary
          and tabs_of(blocks(state)[index(state, "Page drag-p")]) == ["Page drag-p", "Page drag-q"], [tabs_of(block) for block in blocks(state)])

    # A tab whose page is asking something stays where its question is.
    wink.run("select-title Page drag-d")
    wink.wait("(that tab in front)", lambda s: active(s) == "Page drag-d")
    wink.evaluate("setTimeout(() => { alert('Wait for me.'); document.title = 'answered' }, 30); 1")
    wink.wait("its page asks something", lambda s: "message=Wait for me. |" in s)
    drag("Page drag-d")
    state = let_go("40 40")
    check("while it waits for an answer, a tab let go of outside Wink stays where it is", count(state) == before + 2
          and titles(state) == ordinary, (count(state), titles(state)))
    wink.run("return")
    wink.wait("(answered)", lambda s: "message=Wait for me. |" not in s and "answered" in titles(s))

    # The strip at the top: the same.
    wink.run("tabs top")
    wink.wait("(the tabs in a strip at the top)", lambda s: "Page drag-c" in titles(s))
    time.sleep(0.5)  # (its rows laid out)
    drag("Page drag-c")
    dropped = wink.output("tab-drop Page drag-a", "drop.txt")
    check("(a tab of the strip takes it, as a move)", dropped == "entered=16 updated=16 taken=true", dropped)
    state = wink.wait("in the strip at the top too, a tab dropped on a tab goes before it",
                      lambda s: titles(s) == ["Page drag-c", "Page drag-a", "answered", "Page drag-b"])
    let_go("40 40")
    wink.run("tabs left")

    for title in ("Page drag-p", "Page drag-a"):
        wink.run(f"window {index(wink.state(), title)}", "close-window")
        wink.wait("(this section's window closed)", lambda s, title=title: f" title={title} owner=" not in s)
    state = wink.wait("(this section's windows closed, and only those)", lambda s: count(s) == before
                      and {line.split()[1] for line in lines(window(s), "tab ")} == tabs_before)
    check("no card is left over in any window", not lines(state, "prompt "), lines(state, "prompt "))

@section
def linkdrop(wink, web, secure):
    """Links, words and files dropped on the tab list: on a tab, there; off the tabs, in a new tab."""
    # (As with tabs, no real drag: "link-drop" brings a drag carrying them over a row, or the New Tab row, and lets go.)
    def count(state):
        return state.count("browser window:")

    def tab_line(state, title):
        found = [line for line in lines(window(state), "tab ") if f" title={title} owner=" in line]
        return found[-1] if found else ""

    def tab_ids(state):
        return [line.split()[1] for line in lines(window(state), "tab ")]

    def drop(where, what):
        return wink.output(f"link-drop {where} {what}", "drop.txt")

    before = count(wink.state())
    wink.run(f"new-window {web}/page/drop-a")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and active(s) == "Page drop-a"
              and "loading=false" in front(s))
    wink.run(f"open {web}/page/drop-b")
    state = wink.wait("(and a second tab, in front)", lambda s: active(s) == "Page drop-b" and "loading=false" in front(s))
    first = tab_ids(state)[0]

    # A link on a tab.
    dropped = drop("Page drop-a", f"url {web}/page/drop-c")
    state = wink.wait("a link dropped on a tab goes there, in that tab, now in front",
                      lambda s: active(s) == "Page drop-c" and titles(s) == ["Page drop-c", "Page drop-b"] and "loading=false" in front(s))
    check("(the row takes it, as a copy)", dropped == "entered=1 updated=1 taken=true", dropped)
    check("the same tab: what it showed before is a step back", tab_ids(state)[0] == first and "back=true" in front(state),
          (tab_ids(state), front(state)))

    # Off the tabs.
    drop("new", f"url {web}/page/drop-d")
    wink.wait("a link dropped off the tabs (on the New Tab row) opens in a new tab at the end, in front",
              lambda s: active(s) == "Page drop-d" and titles(s) == ["Page drop-c", "Page drop-b", "Page drop-d"])

    # Words, as typed in the address bar.
    drop("Page drop-b", f"text 127.0.0.1:{WEB_PORT}/page/drop-e")
    wink.wait("words dropped on a tab are taken as typed: an address goes there",
              lambda s: active(s) == "Page drop-e" and titles(s) == ["Page drop-c", "Page drop-e", "Page drop-d"])
    drop("Page drop-e", "text   paper \t lanterns ")  # (the driver takes a command a line: no line break in one)
    state = wink.wait("and other words are a search, on the search engine (here it goes nowhere: the test's resolver)",
                      lambda s: " https://duckduckgo.com/?q=paper%20lanterns" in s and len(titles(s)) == 3)
    wink.run("back")
    wink.wait("(back to the page it showed)", lambda s: active(s) == "Page drop-e" and "loading=false" in front(s))

    # (Files of the Mac's, for below.)
    page_one, page_two = os.path.join(WORK, "dropped-one.html"), os.path.join(WORK, "dropped-two.html")
    for path, title in ((page_one, "Dropped one"), (page_two, "Dropped two")):
        with open(path, "w") as f:
            f.write(f"<!doctype html><title>{title}</title><p>{title}, from the Mac.")

    # What isn't a web page or a file: refused.
    for what in ("url data:text/html,<title>Planted</title>", "url javascript:document.title='Planted'",
                 "url file:///etc/hosts", "url chrome://settings", "text data:text/html,<title>Planted</title>",
                 "text file:///etc/hosts", "text view-source:" + web + "/page/drop-e"):
        drop("Page drop-e", what)
    time.sleep(1.5)
    state = wink.state()
    check("a link to data:, javascript:, a file's address or one of Chromium's pages isn't taken, as a link or as words:"
          " the tab stays as it was", titles(state) == ["Page drop-c", "Page drop-e", "Page drop-d"] and active(state) == "Page drop-e"
          and tab_line(state, "Page drop-e").endswith(f"/page/drop-e"), (titles(state), tab_line(state, "Page drop-e")))
    dropped = drop("new", f"pagefile {page_one}")
    time.sleep(1.5)
    state = wink.state()
    check("nor a page's link to a file of the Mac's (Chromium gives it the file's kind too): from a page, it is a link,"
          " not a file dropped", titles(state) == ["Page drop-c", "Page drop-e", "Page drop-d"], (dropped, titles(state)))

    # Files of the Mac's.
    drop("new", f"file {page_one}")
    wink.wait("a file of the Mac's dropped off the tabs opens in a new tab (dropped as Finder gives it, by reference)",
              lambda s: active(s) == "Dropped one" and tab_line(s, "Dropped one").endswith(" file://" + os.path.realpath(page_one)))
    drop("Page drop-c", f"file {page_one} | {page_two}")
    state = wink.wait("several dropped on a tab open in new tabs after it, the first in front",
                      lambda s: active(s) == "Dropped one" and titles(s)[:3] == ["Page drop-c", "Dropped one", "Dropped two"])
    check("and the tab they were dropped on stays as it was", tab_line(state, "Page drop-c").endswith("/page/drop-c"),
          tab_line(state, "Page drop-c"))

    # The address bar, at rest: in the tab in front.
    dropped = drop("address", f"url {web}/page/drop-i")
    wink.wait("a link dropped on the address bar goes there, in the tab in front",
              lambda s: active(s) == "Page drop-i" and titles(s)[:3] == ["Page drop-c", "Page drop-i", "Dropped two"])
    check("(the bar takes it, as a copy)", dropped == "entered=1 updated=1 taken=true", dropped)
    dropped = drop("address", "url javascript:document.title='Planted'")
    time.sleep(1)
    state = wink.state()
    check("the bar refuses what the tabs refuse", dropped.endswith("taken=false") and active(state) == "Page drop-i"
          and "Planted" not in titles(state), (dropped, titles(state)))

    # A tab whose page is asking something takes nothing.
    wink.run("select-title Page drop-d")
    wink.wait("(that tab in front)", lambda s: active(s) == "Page drop-d")
    wink.evaluate("setTimeout(() => { alert('Wait for me.'); document.title = 'answered' }, 30); 1")
    wink.wait("its page asks something", lambda s: "message=Wait for me. |" in s)
    dropped = drop("Page drop-d", f"url {web}/page/drop-f")
    time.sleep(1)
    state = wink.state()
    check("while it waits for an answer, a tab takes no link dropped on it", dropped.endswith("taken=false")
          and tab_line(state, "Page drop-d").endswith("/page/drop-d") and "Page drop-f" not in titles(state), (dropped, titles(state)))
    wink.run("return")
    wink.wait("(answered)", lambda s: "message=Wait for me. |" not in s and "answered" in titles(s))

    # The strip at the top: the same.
    wink.run("tabs top")
    wink.wait("(the tabs in a strip at the top)", lambda s: "Page drop-c" in titles(s))
    time.sleep(0.5)  # (its tabs laid out)
    drop("Page drop-c", f"url {web}/page/drop-g")
    wink.wait("in the strip too, a link dropped on a tab goes there", lambda s: active(s) == "Page drop-g"
              and titles(s)[0] == "Page drop-g")
    drop("new", f"url {web}/page/drop-h")
    wink.wait("and one dropped on the new tab button opens in a new tab at the end", lambda s: active(s) == "Page drop-h"
              and titles(s)[-1] == "Page drop-h")
    drop("address", f"url {web}/page/drop-j")
    wink.wait("and the address bar in the top bar takes one too, in the tab in front",
              lambda s: active(s) == "Page drop-j" and titles(s)[-1] == "Page drop-j")
    wink.run("tabs left")

    # A private window: in its own tabs.
    wink.run(f"private {web}/page/drop-p")
    wink.wait("(a private window)", lambda s: "front=true private=true" in s and active(s) == "Page drop-p" and "loading=false" in front(s))
    drop("new", f"url {web}/page/drop-q")
    wink.wait("in a private window, what is dropped opens in a private tab of its own",
              lambda s: "front=true private=true" in s and titles(s) == ["Page drop-p", "Page drop-q"])

    wink.run("close-window")
    wink.wait("(the private window closed)", lambda s: "private=true" not in s and count(s) == before + 1)
    wink.run(f"window {before}", "close-window")
    state = wink.wait("(this section's windows closed, and only those)", lambda s: count(s) == before)
    check("no card is left over in any window", not lines(state, "prompt "), lines(state, "prompt "))

@section
def zoom(wink, web, secure):
    """Page zoom: kept per site, shown in the address bar, a click back to actual size, and there after a relaunch."""
    other = web.replace("127.0.0.1", "localhost")  # another site, on the same server

    def count(state):
        return state.count("browser window:")

    def zoom_of(state, title):
        found = [line for line in lines(window(state), "tab ") if f" title={title} owner=" in line]
        return found[-1].split(" zoom=", 1)[1].split()[0] if found else "?"

    def chip(state):
        found = lines(window(state), "zoom chip=")
        return found[0].split("zoom chip=", 1)[1].split(" notice=", 1)[0] if found else "?"

    def notice(state):
        found = lines(window(state), "zoom chip=")
        return found[0].split(" notice=", 1)[1].split(" kept=", 1)[0] if found else "?"

    def kept(state):
        """The sites the everyday profile keeps a zoom for."""
        found = lines(window(state), "zoom chip=")
        listed = found[0].split(" kept=[", 1)[1].rsplit("]", 1)[0] if found else "?"
        return listed.split(",") if listed else []

    def menu():
        return [line for line in wink.output("menu View", "menubar.txt").splitlines() if "Zoom" in line or "Actual" in line]

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    before = count(wink.state())
    wink.run(f"new-window {web}/page/zoom-a")
    state = wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and loaded("Page zoom-a")(s))
    check("a page starts at actual size, and the bar shows no zoom", zoom_of(state, "Page zoom-a") == "100" and chip(state) == "-",
          (zoom_of(state, "Page zoom-a"), chip(state)))
    check("at actual size, View › Actual Size can't be chosen; Zoom In and Zoom Out can",
          menu() == ["Actual Size (off)", "Zoom In", "Zoom Out"], menu())

    wink.run("menu-pick View | Zoom In")
    wink.wait("View › Zoom In: a step bigger (110%), and the bar says so",
              lambda s: zoom_of(s, "Page zoom-a") == "110" and chip(s).startswith("110% at="))
    check("(now Actual Size can be chosen)", menu() == ["Actual Size", "Zoom In", "Zoom Out"], menu())
    taken = wink.output("menu-chars + cmd shift", "menukey.txt")
    wink.wait("⌘+ zooms in too (with Shift, where + is over =)", lambda s: zoom_of(s, "Page zoom-a") == "125")
    check("(the menu took it)", taken.startswith("taken=true"), taken)
    wink.output("menu-chars = cmd", "menukey.txt")
    wink.wait("and so does ⌘=", lambda s: zoom_of(s, "Page zoom-a") == "150" and chip(s).startswith("150% "))
    wink.output("menu-chars - cmd", "menukey.txt")
    wink.wait("⌘- zooms out a step", lambda s: zoom_of(s, "Page zoom-a") == "125" and chip(s).startswith("125% "))

    # Per site.
    wink.run(f"open {web}/page/zoom-b")
    wink.wait("another page of the site, in a new tab, has the site's zoom",
              lambda s: loaded("Page zoom-b")(s) and zoom_of(s, "Page zoom-b") == "125" and chip(s).startswith("125% "))
    wink.run(f"open {other}/page/zoom-c")
    wink.wait("a page of another site is at actual size", lambda s: loaded("Page zoom-c")(s) and zoom_of(s, "Page zoom-c") == "100"
              and chip(s) == "-")
    wink.run("select-title Page zoom-a", "menu-pick View | Zoom Out")
    wink.wait("a zoom in one tab of a site is the zoom of every tab of it", lambda s: active(s) == "Page zoom-a"
              and zoom_of(s, "Page zoom-a") == "110" and zoom_of(s, "Page zoom-b") == "110" and zoom_of(s, "Page zoom-c") == "100")

    # The bar's zoom: a click goes back to actual size.
    state = wink.state()
    at = chip(state).split(" at=", 1)[1].split(",")
    wink.run(f"click {at[0]} {at[1]}")
    state = wink.wait("a click on the zoom in the bar goes back to actual size, for the site",
                      lambda s: zoom_of(s, "Page zoom-a") == "100" and zoom_of(s, "Page zoom-b") == "100" and chip(s) == "-")
    check("and the click doesn't start editing the address", "address editing=false" in window(state),
          lines(window(state), "address editing="))

    # The ends.
    wink.run(*["menu-pick View | Zoom In"] * 9)
    wink.wait("Zoom In stops at 500%", lambda s: zoom_of(s, "Page zoom-a") == "500")
    check("(and can't be chosen there)", menu() == ["Actual Size", "Zoom In (off)", "Zoom Out"], menu())
    wink.run("menu-pick View | Actual Size", *["menu-pick View | Zoom Out"] * 7)
    wink.wait("Zoom Out stops at 25%", lambda s: zoom_of(s, "Page zoom-a") == "25" and chip(s).startswith("25% "))
    check("(and can't be chosen there)", menu() == ["Actual Size", "Zoom In", "Zoom Out (off)"], menu())
    wink.run("menu-pick View | Actual Size")
    wink.wait("(back to actual size)", lambda s: zoom_of(s, "Page zoom-a") == "100")

    # With the bar off screen.
    wink.run("sidebar", "menu-pick View | Zoom In")
    wink.wait("with the sidebar (and its bar) hidden, the zoom shows a moment in the status bubble",
              lambda s: "sidebar=false" in window(s).splitlines()[0] and notice(s) == "Zoom 110%")
    wink.wait("and goes", lambda s: notice(s) == "-", timeout=5)
    wink.run("sidebar")
    wink.wait("(the sidebar back, and the zoom in its bar)", lambda s: "sidebar=true" in window(s).splitlines()[0]
              and chip(s).startswith("110% "))

    # Private windows.
    wink.run(f"private {web}/page/zoom-p")
    wink.wait("a private window starts from the site's zoom", lambda s: "front=true private=true" in s and loaded("Page zoom-p")(s)
              and zoom_of(s, "Page zoom-p") == "110")
    wink.run("menu-pick View | Zoom Out")
    wink.wait("(zoomed out there)", lambda s: "front=true private=true" in s and zoom_of(s, "Page zoom-p") == "100")
    wink.run("close-window")
    state = wink.wait("(the private window closed)", lambda s: "private=true" not in s and count(s) == before + 1)
    check("and its zoom stays in it: the site's tabs here are as they were", zoom_of(state, "Page zoom-a") == "110"
          and chip(state).startswith("110% "), (zoom_of(state, "Page zoom-a"), chip(state)))

    # Reader's own zoom: the same for every article, and not the site's.
    def readers(state):  # the zoom of each tab showing Reader (its page's view is hidden, so front() won't find it)
        return [line.split(" zoom=", 1)[1].split()[0] for line in lines(window(state), "tab ") if " reader=on " in line]

    wink.run(f"open {web}/article")
    wink.wait("(an article, at its site's zoom, with Reader offered)", lambda s: " reader=available zoom=110 " in front(s))
    wink.run("menu-pick View | Show Reader")
    wink.wait("Reader starts at a zoom of its own (actual size), not the site's", lambda s: readers(s) == ["100"]
              and chip(s) == "-")
    wink.run("menu-pick View | Zoom In", "menu-pick View | Zoom In")
    state = wink.wait("Zoom In in Reader zooms Reader", lambda s: readers(s) == ["125"] and chip(s).startswith("125% "))
    zoomed = wink.output("reader-eval getComputedStyle(document.documentElement).zoom", "eval.txt")
    check("(Reader's page, in place)", zoomed == "ok 1.25", zoomed)
    check("and leaves the site's zoom as it was", zoom_of(state, "Page zoom-a") == "110", zoom_of(state, "Page zoom-a"))
    wink.run("menu-pick View | Hide Reader")
    wink.wait("with Reader closed, the page is at its site's zoom again", lambda s: " reader=available zoom=110 " in front(s)
              and chip(s).startswith("110% "))
    wink.run("menu-pick View | Show Reader")
    wink.wait("the next Reader page starts at Reader's zoom", lambda s: readers(s) == ["125"])
    written = wink.output("reader-html", "reader.html")
    check("(written into the page, so it never shows at actual size first)", 'style="zoom: 1.25"' in written, written[:300])
    wink.run(f"open {other}/article")
    wink.wait("(another article, on another site)", lambda s: " reader=available " in front(s) and "localhost" in front(s))
    wink.run("menu-pick View | Show Reader")
    wink.wait("(Reader there too, at Reader's zoom)", lambda s: readers(s) == ["125", "125"])
    wink.run("menu-pick View | Zoom Out")
    wink.wait("a zoom in one Reader page is every Reader page's", lambda s: readers(s) == ["110", "110"])
    wink.run("close")
    wink.wait("(that tab closed)", lambda s: readers(s) == ["110"] and "localhost:" not in active(s))

    # Kept for next time.
    wink.relaunch()
    wink.wait("(Wink again, its windows back)", lambda s: count(s) == before + 1)
    wink.run(f"window {before}", f"open {web}/page/zoom-e")
    wink.wait("after a relaunch, the site is still zoomed", lambda s: loaded("Page zoom-e")(s) and zoom_of(s, "Page zoom-e") == "110"
              and chip(s).startswith("110% "))
    wink.run("menu-pick View | Actual Size")
    wink.wait("(the site back at actual size)", lambda s: zoom_of(s, "Page zoom-e") == "100" and chip(s) == "-")
    wink.run(f"navigate {web}/article")
    wink.wait("(the article again)", lambda s: " reader=available " in front(s))
    wink.run("menu-pick View | Show Reader")
    wink.wait("and Reader's zoom is still Reader's", lambda s: readers(s) == ["110"] and chip(s).startswith("110% "))
    wink.run("menu-pick View | Actual Size")
    wink.wait("(Reader back at actual size)", lambda s: readers(s) == ["100"] and chip(s) == "-")
    try:
        with open(os.path.join(WORK, "home", "Profiles", "Default", "Preferences")) as file:
            saved = json.load(file).get("partition", {}).get("per_host_zoom_levels", {})
    except (OSError, ValueError) as error:
        saved = {"(unread)": str(error)}
    hosts = sorted(host for partition in saved.values() if isinstance(partition, dict) for host in partition)
    check("the profile kept the zoomed site, and nothing of Reader's one-off addresses", hosts == ["127.0.0.1"], saved)

    # Forgotten with the rest of a site's data.
    wink.run("menu-pick View | Hide Reader", f"navigate {web}/page/zoom-f")
    wink.wait("(a page of the site)", lambda s: loaded("Page zoom-f")(s) and " reader=-" in front(s))
    wink.run("menu-pick View | Zoom In")
    wink.wait("the profile keeps the sites with a zoom, and only them", lambda s: zoom_of(s, "Page zoom-f") == "110"
              and kept(s) == ["127.0.0.1"])
    wink.run(f"open {other}/page/zoom-g")
    wink.wait("(a page of another site)", loaded("Page zoom-g"))
    wink.run("menu-pick View | Zoom Out")
    wink.wait("(zoomed out, and kept too)", lambda s: zoom_of(s, "Page zoom-g") == "90" and kept(s) == ["127.0.0.1", "localhost"])
    wink.run("select-title Page zoom-f", "forget-site")
    wink.wait("Forget This Site forgets the site's zoom, and its page goes back to actual size",
              lambda s: kept(s) == ["localhost"] and zoom_of(s, "Page zoom-f") == "100" and zoom_of(s, "Page zoom-g") == "90")
    wink.run("select-title Page zoom-g", f"navigate {web}/page/zoom-h")
    wink.wait("(no tab shows the other site now)", lambda s: loaded("Page zoom-h")(s)
              and not [line for line in lines(window(s), "tab ") if "localhost" in line and " asleep=false " in line])
    wink.run("clear-data")
    wink.wait("Clear Browsing Data forgets every site's zoom", lambda s: kept(s) == [])
    wink.run(f"navigate {other}/page/zoom-i")
    wink.wait("and a site no tab was showing then comes back at actual size, though Chromium still held its zoom",
              lambda s: loaded("Page zoom-i")(s) and zoom_of(s, "Page zoom-i") == "100" and chip(s) == "-" and kept(s) == [])
    wink.run(f"window {before}", "close-window")
    wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before)


@section
def keys(wink, web, secure):
    """Wink's own keys stay Wink's: a page that swallows every key press can't keep you in it, and gets the rest first."""
    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def flag(state, name):  # sidebar=, fullscreen= of the window in front
        head = window(state).splitlines()[:1]
        return head[0].split(f" {name}=", 1)[1].split()[0] if head else "?"

    def press(keys):
        """A key press as the window in front gets one from the Mac; which menu item it set off at once, if any."""
        reply = wink.output("key " + keys, "key.txt")
        return reply.split(" item=", 1)[1].split(" characters=", 1)[0] if " item=" in reply else reply

    def seen(want=None, timeout=5):
        """The key presses the page in front saw ("M" ⌘, "C" ⌃, "A" ⌥, "S" ⇧, then the key), once they are `want`."""
        deadline = time.time() + timeout
        while True:
            answer = wink.evaluate("JSON.stringify(window.keys || null)")
            got = json.loads(answer[3:]) if answer.startswith("ok ") else answer
            if want is None or got == want or time.time() > deadline:
                return got
            time.sleep(0.2)

    def bar_open(state):
        return any("class=CommandBarPanel" in line and "visible=true" in line for line in lines(state, "window "))

    before = count(wink.state())
    wink.run(f"new-window {web}/page/first")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and loaded("Page first")(s))
    wink.run(f"open {web}/keys")
    state = wink.wait("a page that keeps every key press it sees from Wink", loaded("Keys 0"))
    wink.run(f"window {before}", "focus-page")
    sidebar = flag(state, "sidebar")

    check("⌘S (Wink's Toggle Sidebar) goes to the page first: a web app with its own ⌘S keeps it",
          press("s cmd") == "" and seen(["Ms"]) == ["Ms"], seen())
    time.sleep(0.5)
    check("(and the sidebar stays as it was)", flag(wink.state(), "sidebar") == sidebar, flag(wink.state(), "sidebar"))
    check("⌘T is Wink's before the page's: New Tab", press("t cmd") == "New Tab")
    wink.wait("its bar opens", bar_open)
    check("and the page never saw it", seen() == ["Ms"], seen())
    wink.run("hide-commandbar")
    wink.wait("(the bar put away)", lambda s: not bar_open(s))
    check("⌃⇥ too: Next Tab", press("tab ctrl") == "Next Tab")
    wink.wait("the next tab comes in front", lambda s: active(s) == "Page first")
    wink.run("select-title Keys 1", "focus-page")
    wink.wait("(back to the page)", lambda s: active(s) == "Keys 1")
    check("(which never saw ⌃⇥)", seen() == ["Ms"], seen())
    check("⌥⌘→ as well, Chrome's key for it", press("right cmd alt") == "Next Tab by Arrow Key")
    wink.wait("(the next tab in front)", lambda s: active(s) == "Page first")
    check("and ⌥⌘← for the tab before", press("left cmd alt") == "Previous Tab by Arrow Key")
    wink.wait("(the page's tab in front again)", lambda s: active(s) == "Keys 1")
    wink.run("focus-page")
    check("(which never saw ⌥⌘→)", seen() == ["Ms"], seen())
    check("⌘W: Close Tab, however the page tries to keep it", press("w cmd") == "Close Tab")
    wink.wait("the page's tab closes", lambda s: titles(s) == ["Page first"])
    check("⇧⌘T: Reopen Closed Tab", press("t cmd shift") == "Reopen Closed Tab")
    wink.wait("and it comes back", lambda s: titles(s) == ["Page first", "Keys 0"] and loaded("Keys 0")(s))

    wink.run("focus-page", "gesture document.documentElement.requestFullscreen()")
    wink.wait("the page goes fullscreen", lambda s: flag(s, "fullscreen") == "true")
    check("in page fullscreen (a game, a video) the page gets ⌘W first, as in Chrome",
          press("w cmd") == "" and seen(["Mw"]) == ["Mw"], seen())
    time.sleep(0.5)
    check("(and keeps it)", titles(wink.state()) == ["Page first", "Keys 1"], titles(wink.state()))
    wink.run("escape")
    wink.wait("but not Esc: it leaves fullscreen, whatever the page does", lambda s: flag(s, "fullscreen") == "false")

    wink.run(f"navigate {web}/keys-through")
    wink.wait("a page that lets key presses through", loaded("Keys 0"))
    wink.run("focus-page")
    sidebar = flag(wink.state(), "sidebar")
    press("s cmd")
    check("⌘S reaches it first...", seen(["Ms"]) == ["Ms"], seen())
    wink.wait("...and Wink after it: the sidebar toggles", lambda s: flag(s, "sidebar") != sidebar)
    press("s cmd")
    wink.wait("(and back)", lambda s: flag(s, "sidebar") == sidebar)

    wink.run(f"navigate {web}/keys")
    wink.wait("(the page that keeps key presses again)", loaded("Keys 0"))
    wink.run("focus-page", "key q cmd")
    try:
        wink.process.wait(15)
    except subprocess.TimeoutExpired:
        pass
    check("⌘Q quits Wink, whatever the page does", wink.process.poll() is not None)
    if wink.process.poll() is None:
        wink.quit()
    wink.start()
    wink.wait("(Wink again, with this section's window back)", lambda s: count(s) == before + 1)
    wink.run(f"window {before}", "close-window")
    wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before and "title=Keys" not in s)


@section
def handoff(wink, web, secure):
    """Handoff: the page in front is on offer to the user's other devices (never a private window's), and one handed over opens here."""
    port = web.rsplit(":", 1)[1]

    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def offered(state):
        found = lines(state, "handoff offered=")
        return found[0].split("handoff offered=", 1)[1].split(" advertised=", 1)[0] if found else "?"

    def advertised(state):
        found = lines(state, "handoff offered=")
        return found[0].rsplit(" advertised=", 1)[1] if found else "?"

    def windows(state):
        """Each browser window in the app's order: (private, its tabs' titles)."""
        found = []
        for line in (line.strip() for line in state.splitlines()):
            if line.startswith("browser window:"):
                found.append((" private=true " in line + " ", []))
            elif line.startswith("tab ") and " title=" in line and found:
                found[-1][1].append(line.split(" title=", 1)[1].split(" owner=", 1)[0])
        return found

    def hand(address):
        return wink.output("continue-activity " + address, "handoff.txt")

    before = count(wink.state())
    wink.run(f"new-window {web}/page/hand-a")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and loaded("Page hand-a")(s))
    wink.wait("the page in front is on offer to the user's other devices", lambda s: offered(s) == f"{web}/page/hand-a")
    check("(though a hidden Wink puts nothing out there)", advertised(wink.state()) == "false", advertised(wink.state()))
    wink.run(f"navigate {web}/page/hand-b")
    wink.wait("the offer follows the page", lambda s: loaded("Page hand-b")(s) and offered(s) == f"{web}/page/hand-b")
    wink.run(f"open {web}/page/hand-c")
    wink.wait("and the tab in front", lambda s: loaded("Page hand-c")(s) and offered(s) == f"{web}/page/hand-c")
    wink.run("select-title Page hand-b")
    wink.wait("(the first tab in front again)", lambda s: active(s) == "Page hand-b" and offered(s) == f"{web}/page/hand-b")
    wink.run(f"navigate http://name:secret@127.0.0.1:{port}/page/hand-d")
    wink.wait("an address with a name and password in it is offered without them",
              lambda s: loaded("Page hand-d")(s) and offered(s) == f"{web}/page/hand-d")
    local = os.path.join(WORK, "hand page.html")
    with open(local, "wb") as f:
        f.write(page("Hand Local"))
    wink.run("open-file " + local)
    wink.wait("a file from this Mac is not offered (no other device could reach it)", lambda s: loaded("Hand Local")(s) and offered(s) == "-")
    wink.run("close")
    wink.wait("(its tab closed, and the page in front is on offer again)",
              lambda s: offered(s) == {"Page hand-c": f"{web}/page/hand-c", "Page hand-d": f"{web}/page/hand-d"}.get(active(s)))

    answer = hand(f"{web}/page/handed")
    check("Wink takes a page handed over from another device", answer == "taken=true", answer)
    wink.wait("it opens in a tab, in front", lambda s: loaded("Page handed")(s) and offered(s) == f"{web}/page/handed")
    answer = hand(f"other {web}/page/not-handed")
    time.sleep(1)
    check("but no activity of another kind", answer == "taken=false" and "Page not-handed" not in wink.state(), answer)

    wink.run(f"private {web}/page/hand-secret")
    wink.wait("a private window in front offers nothing", lambda s: "front=true private=true" in s and loaded("Page hand-secret")(s)
              and offered(s) == "-")
    answer = hand(f"{web}/page/handed-again")
    wink.wait("and a page handed over while it is in front opens in an everyday window",
              lambda s: answer == "taken=true" and any("Page handed-again" in titles for private, titles in windows(s) if not private)
              and not any("Page handed-again" in titles for private, titles in windows(s) if private))
    wink.run("close-window")
    wink.wait("(the private window closed)", lambda s: count(s) == before + 1 and "Page hand-secret" not in s)
    state = wink.state()
    where = [index for index, (private, titles) in enumerate(windows(state)) if "Page handed-again" in titles]
    for index in where:
        wink.run(f"window {index}", "select-title Page handed-again", "close")
    wink.wait("(the page handed over closed)", lambda s: "Page handed-again" not in s)
    wink.run(f"window {before}", "close-window")
    wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before and "Page hand-" not in s)


@section
def traces(wink, web, secure):
    """What the profile keeps of the sites visited, and that Forget This Site and Clear Browsing Data take it."""
    port = web.rsplit(":", 1)[1]
    one, two = (f"http://{host}:{port}" for host in TRACE_HOSTS)
    sub = f"http://sub.{TRACE_HOSTS[0]}:{port}"  # (another origin of the first site, which only Wink's history knows of)
    home = os.path.join(WORK, "home")
    icon = os.path.join(home, "State", "Favicons", TRACE_HOSTS[0] + ".png")
    mark = ("(async () => { document.cookie = 'marker=before; Max-Age=3600; Path=/';"
            " localStorage.setItem('marker', 'before'); sessionStorage.setItem('marker', 'before');"
            " const db = await new Promise(done => { const o = indexedDB.open('notes', 1);"
            " o.onupgradeneeded = () => o.result.createObjectStore('notes'); o.onsuccess = () => done(o.result); });"
            " await new Promise(done => { const t = db.transaction('notes', 'readwrite');"
            " t.objectStore('notes').put('before', 'marker'); t.oncomplete = done; });"
            " db.close(); return 'marked'; })()")
    read = ("(async () => { const db = await new Promise(done => { const o = indexedDB.open('notes', 1);"
            " o.onupgradeneeded = () => o.result.createObjectStore('notes'); o.onsuccess = () => done(o.result); });"
            " const kept = await new Promise(done => { const r = db.transaction('notes').objectStore('notes').get('marker');"
            " r.onsuccess = () => done(r.result === undefined ? null : r.result); }); db.close();"
            " return [document.cookie.includes('marker=before'), localStorage.getItem('marker'),"
            " sessionStorage.getItem('marker'), kept].map(String).join(' '); })()")
    marked, gone = "ok true before before before", "ok false null null null"  # (cookie, local, session, IndexedDB)

    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def naming():
        """The profile's files that name either site, in what they hold or in their path: {file: [sites]}."""
        found = {}
        for folder, _, files in os.walk(home):
            for name in files:
                path = os.path.join(folder, name)
                relative = os.path.relpath(path, home)
                try:
                    with open(path, "rb") as file:
                        data = file.read()
                except OSError:
                    continue
                hits = [host for host in TRACE_HOSTS if host.encode() in data or host in relative]
                if hits:
                    found[relative] = hits
        return found

    def listed(state, kind):
        """The sites Chromium keeps a record of, of a kind ("engagement", "zoom")."""
        line = (lines(state, "site records ") or [""])[0]
        if f" {kind}=[" not in line:
            return ["?"]
        inside = line.split(f" {kind}=[", 1)[1].split("]", 1)[0]
        return inside.split(",") if inside else []

    state = wink.state()
    check("Chromium keeps no history of its own: Wink's is the only one",
          "chromium-history=off" in (lines(state, "site records ") or [""])[0], lines(state, "site records "))
    before = count(state)
    wink.run(f"new-window {one}/busy/uno-a")
    wink.wait("(a window of this section's own, on a site that leaves a cookie, storage and a script)",
              lambda s: count(s) == before + 1 and loaded("Busy uno-a ready")(s))
    wink.run("menu-pick View | Zoom In", f"navigate {one}/busy/uno-b")
    wink.wait("(another of its pages: the script a second time, which the engine keeps compiled)", loaded("Busy uno-b ready"))
    wink.run(f"open {two}/page/dos")
    wink.wait("(and another site, reached over plain http once HTTPS failed)", loaded("Page dos"))
    # (That first load, after the HTTPS try, isn't a visit to Chromium's engagement count: the next page is.)
    wink.run(f"navigate {two}/page/dos-b")
    wink.wait("(another page of it)", loaded("Page dos-b"))
    wink.wait("Chromium keeps a record of how much each site was used, and of a site's zoom",
              lambda s: set(TRACE_HOSTS) <= set(listed(s, "engagement")) and TRACE_HOSTS[0] in listed(s, "zoom"))

    # At rest.
    wink.quit()
    found = naming()
    check("at rest, Wink's history names both sites (as it should, until it is cleared)",
          any(path.startswith("State/history.sqlite") and len(hosts) == 2 for path, hosts in found.items()), found)
    kinds = ("Cookies", "Local Storage", "Session Storage", "IndexedDB", "Code Cache", "State/Favicons")
    missing = [kind for kind in kinds if not any(kind in path for path, hosts in found.items() if TRACE_HOSTS[0] in hosts)]
    check("what a site leaves is there to forget: a cookie, storage of three kinds, a script compiled, its icon",
          not missing, missing)
    check("and nothing of Chromium's own history names either site, nor its store of page addresses",
          not [path for path in found if path.startswith("Profiles/") and (os.path.basename(path).startswith(
              ("History", "Visited Links", "Top Sites", "Favicons")) or "segmentation_platform" in path)], found)
    wink.start()
    wink.wait("(Wink again, the section's window back)", lambda s: count(s) == before + 1)

    # Forget This Site: one site, every origin of it, and only it.
    wink.run(f"window {before}", "select-title Busy uno-b ready")
    wink.wait("(its page)", loaded("Busy uno-b ready"))
    wink.run(f"navigate {sub}/page/uno-sub")
    wink.wait("(a page at another origin of the site)", loaded("Page uno-sub"))
    check("(a cookie and storage of every kind marked there)", wink.evaluate(mark) == "ok marked")
    wink.run(f"navigate {one}/busy/uno-c")
    wink.wait("(and back at the first)", loaded("Busy uno-c ready"))
    check("(and here)", wink.evaluate(mark) == "ok marked")
    check("(each mark can be read back)", wink.evaluate(read) == marked, wink.evaluate(read))
    wink.run(f"open {one}/page/uno-closed")
    wink.wait("(one more page of the site)", loaded("Page uno-closed"))
    wink.run("close")
    wink.wait("(closed)", lambda s: "Page uno-closed" not in titles(s))
    check("(the History menu offers it back)", "Page uno-closed" in wink.output("menu History", "menubar.txt"))
    wink.run("select-title Busy uno-c ready")
    wink.wait("(the site's page in front)", loaded("Busy uno-c ready"))
    asked = Site.hits.get("/busy.js", 0)
    check("(the page marked as about to be forgotten)", wink.evaluate("document.title = 'Forgetting'") == "ok Forgetting")
    wink.run("forget-site")
    wink.wait("Forget This Site forgets how much the site was used, and its zoom; the other site's stay",
              lambda s: TRACE_HOSTS[0] not in listed(s, "engagement") and TRACE_HOSTS[0] not in listed(s, "zoom")
              and TRACE_HOSTS[1] in listed(s, "engagement"))
    wink.wait("and shows the page again", loaded("Busy uno-c ready"))
    check("the site's cookie and storage of every kind are gone", wink.evaluate(read) == gone, wink.evaluate(read))
    check("the cache no longer holds its files: the page asked for its script again", Site.hits.get("/busy.js", 0) > asked,
          (asked, Site.hits.get("/busy.js", 0)))
    wink.wait("its icon is no longer kept", lambda s: not os.path.exists(icon))
    menu = wink.output("menu History", "menubar.txt")
    check("the History menu has nothing of it left: not its pages, nor its closed tab", "uno" not in menu, menu)
    wink.run(f"navigate {sub}/page/uno-sub-again")
    wink.wait("(the site's other origin again)", loaded("Page uno-sub-again"))
    check("there too, the cookie and storage are gone (an origin only Wink's history knew of)",
          wink.evaluate(read) == gone, wink.evaluate(read))

    # Clear Browsing Data: everything, with no tab left on either site.
    wink.run(f"navigate {two}/busy/dos-c")
    wink.wait("(the other site leaves a cookie, storage and a script...)", loaded("Busy dos-c ready"))
    wink.run(f"navigate {two}/busy/dos-d")
    wink.wait("(...compiled, as its script came a second time)", loaded("Busy dos-d ready"))
    wink.run(f"window {before}", "close-window")
    wink.wait("(the section's window closed)", lambda s: count(s) == before
              and not [line for line in lines(s, "tab ") if any(host in line for host in TRACE_HOSTS)])
    wink.run("clear-data")
    wink.wait("Clear Browsing Data forgets every site's record", lambda s: not set(TRACE_HOSTS) & set(listed(s, "engagement") + listed(s, "zoom")))
    time.sleep(1)  # (the engine's caches are emptied after the question returns)
    wink.quit()
    found = naming()
    # Site storage goes at the next launch (clearing a site's storage writes its name into the storage's own log).
    later = tuple(f"Profiles/Default/{name}/" for name in ("Local Storage", "IndexedDB", "Service Worker", "Session Storage",
                                                           "Shared Storage", "File System", "WebStorage", "blob_storage"))
    left = sorted(path for path in found if not path.startswith(later))
    check("after Clear Browsing Data, no file in the profile names either site, the caches and Wink's history included "
          "(but the site storage the next launch removes)", not left, left)
    wink.start()
    wink.wait("(Wink again)", lambda s: count(s) == before)
    wink.quit()
    found = naming()
    check("nor after the next launch", not found, found)
    wink.start()
    wink.wait("(Wink again, for what comes next)", lambda s: count(s) == before)


@section
def clear_range(wink, web, secure):
    """Clear Browsing Data for a time (the last hour, today…), as Safari and Chrome offer it: what was visited, set or closed in that time goes, with the storage of the sites used in it; what came before stays, a cookie from before included unless a site changed it then."""
    port = web.rsplit(":", 1)[1]
    before, during, both = (f"http://{host}:{port}" for host in (BEFORE_HOST, DURING_HOST, BOTH_HOST))
    home = os.path.join(WORK, "home")
    read = ("(async () => { const db = await new Promise(done => { const o = indexedDB.open('notes', 1);"
            " o.onupgradeneeded = () => o.result.createObjectStore('notes'); o.onsuccess = () => done(o.result); });"
            " const kept = await new Promise(done => { const r = db.transaction('notes').objectStore('notes').get('last');"
            " r.onsuccess = () => done(r.result === undefined ? null : r.result); }); db.close();"
            " return [localStorage.getItem('seen'), kept].map(String).join(' '); })()")  # (what busy.js left: local, IndexedDB)

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def visited():  # the addresses in Wink's history
        try:
            with sqlite3.connect(f"file:{os.path.join(home, 'State', 'history.sqlite')}?mode=ro", uri=True) as db:
                return {url for (url,) in db.execute("SELECT url FROM visits")}
        except sqlite3.Error:
            return set()

    def cookies():  # the cookies kept for this section's sites, "host name": value
        answer = wink.output("cdp Network.getAllCookies", "cdp.txt")
        if not answer.startswith("ok "):
            return {"?": answer}
        return {f"{c['domain'].lstrip('.')} {c['name']}": c["value"] for c in json.loads(answer[3:]).get("cookies", [])
                if c["domain"].lstrip(".") in (BEFORE_HOST, DURING_HOST, BOTH_HOST)}

    def icon(host):
        return os.path.exists(os.path.join(home, "State", "Favicons", host + ".png"))

    def listed(state, kind):  # the sites Chromium keeps a record of, of a kind ("engagement", "zoom")
        line = (lines(state, "site records ") or [""])[0]
        if f" {kind}=[" not in line:
            return ["?"]
        inside = line.split(f" {kind}=[", 1)[1].split("]", 1)[0]
        return inside.split(",") if inside else []

    def closed():  # what History › Recently Closed offers
        return after(wink.output("menu History", "menubar.txt").splitlines(), "[Recently Closed]")

    def closing(name):  # a tab opened on a page, and closed
        wink.run(f"open {web}/page/{name}")
        wink.wait(f"(a tab on page {name})", loaded(f"Page {name}"))
        wink.run("close")
        wink.wait("(closed)", lambda s: f"Page {name}" not in titles(s))

    # Before the time to clear.
    wink.run(f"open {before}/busy/early")
    wink.wait("(a site used before the time to clear: a cookie of its own, storage, an icon)", loaded("Busy early ready"))
    wink.run("menu-pick View | Zoom In", f"navigate {before}/busy/early-b")
    wink.wait("(zoomed, and another page of it)", loaded("Busy early-b ready"))
    wink.run(f"navigate {both}/busy/first")
    wink.wait("(a site used then, and again in that time)", loaded("Busy first ready"))
    check("(with a cookie of its page's own, as a sign-in)",
          wink.evaluate("document.cookie = 'kept=1; Path=/'; document.cookie") == "ok visit=first; kept=1", wink.evaluate("document.cookie"))
    closing("closed-early")
    wink.wait("(Chromium keeps a record of the first site's use, and its zoom)",
              lambda s: BEFORE_HOST in listed(s, "engagement") and BEFORE_HOST in listed(s, "zoom"))
    time.sleep(1.5)
    start = time.time()
    time.sleep(1.5)

    # In it.
    wink.run(f"navigate {during}/busy/new")
    wink.wait("(after it began: a site first used in it)", loaded("Busy new ready"))
    wink.run("menu-pick View | Zoom In", f"navigate {during}/busy/new-b")
    wink.wait("(zoomed, and another page of it)", loaded("Busy new-b ready"))
    wink.run(f"navigate {both}/busy/again")
    wink.wait("(the site from before again, which sets its cookie again)", loaded("Busy again ready"))
    jar = wink.evaluate("document.cookie = 'kept=1; Path=/'; document.cookie = 'late=yes; Max-Age=3600; Path=/'; document.cookie")
    check("(which sets its own again unchanged, and one it never set before)",
          sorted(jar.removeprefix("ok ").split("; ")) == ["kept=1", "late=yes", "visit=again"], jar)
    closing("closed-late")
    wink.wait("(Chromium keeps a record of the new site's use, and its zoom)",
              lambda s: DURING_HOST in listed(s, "engagement") and DURING_HOST in listed(s, "zoom"))
    kept = {f"{BEFORE_HOST} visit": "early-b", f"{BOTH_HOST} kept": "1"}
    check("(every one of those cookies is kept, and each site's icon)",
          cookies() == {**kept, f"{DURING_HOST} visit": "new-b", f"{BOTH_HOST} visit": "again", f"{BOTH_HOST} late": "yes"}
          and all(icon(host) for host in (BEFORE_HOST, DURING_HOST, BOTH_HOST)), cookies())
    early = {f"{before}/busy/early", f"{before}/busy/early-b", f"{both}/busy/first", f"{web}/page/closed-early"}
    late = {f"{during}/busy/new", f"{during}/busy/new-b", f"{both}/busy/again", f"{web}/page/closed-late"}
    check("(and the history has all those pages)", early | late <= visited(), sorted(visited()))

    wink.run(f"clear-data since {start}")
    check("the pages visited in that time leave the history; the ones from before stay",
          eventually(lambda: not visited() & late) and early <= visited(), sorted(visited()))
    check("the cookies set in that time go, one a site changed then too, as in Chrome and Safari; the ones from before stay, "
          "one the site set again unchanged too", eventually(lambda: cookies() == kept), cookies())
    shown = closed()
    check("a tab closed in that time is no longer offered to reopen; one closed before is",
          "Page closed-early" in shown and "Page closed-late" not in shown, shown)
    state = wink.wait("Chromium's records of the sites used in that time go, and a zoom set in it",
                      lambda s: not {DURING_HOST, BOTH_HOST} & set(listed(s, "engagement")) and DURING_HOST not in listed(s, "zoom"))
    check("but not those of a site used only before, nor its zoom",
          BEFORE_HOST in listed(state, "engagement") and BEFORE_HOST in listed(state, "zoom"), lines(state, "site records "))
    check("the icon of a site nothing is left of goes; the others stay",
          eventually(lambda: not icon(DURING_HOST)) and icon(BEFORE_HOST) and icon(BOTH_HOST),
          [icon(host) for host in (BEFORE_HOST, DURING_HOST, BOTH_HOST)])
    wink.run(f"navigate {before}/page/check-before")
    wink.wait("(the site used only before)", loaded("Page check-before"))
    check("keeps its storage", wink.evaluate(read) == "ok /busy/early-b /busy/early-b", wink.evaluate(read))
    wink.run(f"navigate {during}/page/check-during")
    wink.wait("(the site first used in that time)", loaded("Page check-during"))
    check("keeps nothing: neither storage nor cookie",
          wink.evaluate(read) == "ok null null" and wink.evaluate("document.cookie") == "ok ",
          (wink.evaluate(read), wink.evaluate("document.cookie")))
    wink.run(f"navigate {both}/page/check-both")
    wink.wait("(the site used before and in that time)", loaded("Page check-both"))
    check("loses its storage, as in Chrome, but keeps the cookie it kept unchanged: still signed in",
          wink.evaluate(read) == "ok null null" and wink.evaluate("document.cookie") == "ok kept=1",
          (wink.evaluate(read), wink.evaluate("document.cookie")))

    # With no page of the profile open: a page made for it, never shown, asks the engine.
    time.sleep(1.5)
    start = time.time()
    time.sleep(1.5)
    wink.run(f"navigate {during}/busy/later")
    wink.wait("(the new site again, which keeps storage again)", loaded("Busy later ready"))
    check("(kept)", wink.evaluate(read) == "ok /busy/later /busy/later", wink.evaluate(read))
    while (windows := wink.state().count("browser window:")) > 0:
        wink.run("close-window")
        wink.wait("(a window closed)", lambda s: s.count("browser window:") < windows)
    wink.run(f"clear-data since {start}")
    wink.run(f"new-window {during}/page/check-later")
    wink.wait("(a window again, on that site)", loaded("Page check-later"))
    check("a time is cleared with no page of the profile open as well",
          eventually(lambda: wink.evaluate(read) == "ok null null"), wink.evaluate(read))

    # The question.
    def question():
        return dict(line.split("=", 1) for line in wink.output("clear-question", "clear.txt").splitlines() if "=" in line)

    asked = question()
    check("History › Clear Browsing Data… asks which time to clear, as Safari does, the last hour first",
          asked.get("choices") == "the last hour|today|today and yesterday|all history" and asked.get("chosen") == "the last hour"
          and asked.get("accessory") == "Clear:" and asked.get("buttons") == "Clear|Cancel", asked)
    check("and says that clearing all of it signs you out of every site", "signs you out of every site" in asked.get("info", ""), asked)
    now = time.localtime()
    midnight = time.mktime((now.tm_year, now.tm_mon, now.tm_mday, 0, 0, 0, 0, 0, -1))
    eve = time.mktime((now.tm_year, now.tm_mon, now.tm_mday - 1, 0, 0, 0, 0, 0, -1))
    starts = dict(part.split(":", 1) for part in asked.get("starts", "").split())
    check("each time starts where it says: an hour ago, at midnight, at midnight the day before; all of it, at none",
          abs(float(starts.get("hour", 0)) - (time.time() - 3600)) < 60 and float(starts.get("today", 0)) == midnight
          and float(starts.get("yesterday", 0)) == eve and starts.get("all") == "-", (starts, midnight, eve))
    wink.run("clear-data today")
    check("the time chosen is the one offered next", eventually(lambda: question().get("chosen") == "today"), question())
    wink.run("clear-data hour")
    check("(the last hour again)", eventually(lambda: question().get("chosen") == "the last hour"), question())
    wink.run("close")


@section
def highlight_links(wink, web, secure):
    """Copy Link with Highlight, in the right-click menu for selected words, as in Safari and Chrome: a link that opens the page on those words, highlighted, even when the words are on the page more than once."""
    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def copy(target):  # the right-click menu's Copy Link with Highlight, and what it copied
        before = wink.output("copied", "copied.txt")
        wink.run(f"context-menu {target} | Copy Link with Highlight")
        seen = [before]
        eventually(lambda: seen.append(wink.output("copied", "copied.txt")) or seen[-1] != before, 10)
        return seen[-1].removeprefix("text=").split(" types=")[0]

    def shows(element):  # whether the page has that element in view
        return wink.evaluate(f"(() => {{ const r = document.querySelector('{element}').getBoundingClientRect();"
                             " return r.top >= 0 && r.bottom <= innerHeight ? 'yes' : 'no'; })()") == "ok yes"

    def opens(link, element, title="Highlights"):  # the link, opened in a new tab, shows the element (and not the page's top)
        wink.run(f"open {link}")
        wink.wait("(the link, in a new tab)", lambda s: loaded(title)(s) and link in front(s).split())
        shown = eventually(lambda: shows(element) and not shows("h1"))
        where = wink.evaluate(f"JSON.stringify({{y: scrollY, top: Math.round(document.querySelector('{element}').getBoundingClientRect().top),"
                              " high: innerHeight, shown: document.visibilityState, page: location.href})")
        wink.run("close")
        wink.wait("(back to the page of words)", lambda s: loaded(title)(s) and ":~:" not in front(s))
        return shown, where

    wink.run(f"open {web}/highlight")
    wink.wait("(a page of words, some on it twice, far apart)", loaded("Highlights"))
    check("(the page's own scripts hide its selection and its find from anything that runs beside them)",
          wink.evaluate("String(window.getSelection()) + ' ' + window.find('fox')") == "ok null true")
    wink.evaluate("choose(document.querySelector('#pick'))")
    menu = wink.output("context-menu #pick", "menu.txt").splitlines()
    check("selected words offer Copy Link with Highlight, after Copy, as in Safari",
          "Copy" in menu and menu[menu.index("Copy") + 1:menu.index("Copy") + 2] == ["Copy Link with Highlight"], menu)
    scrolled = wink.evaluate("scrollY")
    link = copy("#pick")
    check("words that are on the page twice: the link adds the words after them, so it opens on this place, not the first",
          link == f"{web}/highlight#:~:text=quick%20brown%20fox,-naps.", link)
    check("the selection and the scroll are left as they were",
          wink.evaluate("selected()") == "ok quick brown fox" and wink.evaluate("scrollY") == scrolled,
          (wink.evaluate("selected()"), wink.evaluate("scrollY"), scrolled))
    check("the link opens the page on those words", *opens(link, "#pick"))

    wink.evaluate("choose(document.querySelector('#once'))")
    link = copy("#once")
    check("words found once: the link names them alone", link == f"{web}/highlight#:~:text=only%20here", link)
    check("(and opens on them)", *opens(link, "#once"))
    wink.evaluate("choose(document.querySelector('#part'), 2, 11)")
    link = copy("#part")
    check("part of a word is taken out to the whole word (a highlight starts and ends on a word's edge)",
          link == f"{web}/highlight#:~:text=nowhere%20else", link)
    wink.evaluate("span(document.querySelector('#from'), document.querySelector('#to'))")
    link = copy("#from")
    check("words over two blocks: the link names their first words and their last",
          link == f"{web}/highlight#:~:text=on%20this%20line,the%20next%20one", link)
    check("(and opens on them)", *opens(link, "#from"))
    chosen = wink.evaluate("choose(document.querySelector('#long'))")
    link = copy("#long")
    check("a long passage: its first words and its last, as many of the last as it takes to find its end and no earlier place",
          len(chosen) > 300 and link == f"{web}/highlight#:~:text=This%20passage%20is,to%20its%20last%20words", (len(chosen), link))
    check("(and opens on it)", *opens(link, "#long"))
    wink.evaluate("choose(document.querySelector('#twin'))")
    link = copy("#twin")
    check("words that are a whole block, there twice: the link names the last word of the block before, as a highlight reads"
          " words over the edges of blocks", link == f"{web}/highlight#:~:text=again.-,Twice%20the%20same.", link)
    check("(and opens on them, not on the first)", *opens(link, "#twin"))
    wink.evaluate("choose(document.querySelector('#cross'))")
    link = copy("#cross")
    check("...or the first words of the block after", link == f"{web}/highlight#:~:text=Same%20words%20here,-then%20another", link)
    check("(and opens on them, not on the first)", *opens(link, "#cross"))
    wink.evaluate("choose(document.querySelector('#alike'))")
    link = copy("#alike")
    state = wink.state()
    check("words with nothing beside them to tell them from the same words before: the page's own link, and Wink says so",
          link == f"{web}/highlight" and "notice=Link copied without the highlight" in state, (link, lines(window(state), "zoom chip")))

    wink.run(f"open {web}/highlight/panes")
    wink.wait("(the same words in a search field, in a pane that scrolls, in a closed details, and once more down the page;"
              " smooth scrolling)", loaded("Panes"))
    wink.evaluate("document.querySelector('#river').scrollIntoView({block: 'center', behavior: 'instant'})")
    wink.evaluate("choose(document.querySelector('#river'))")
    look = ("JSON.stringify([Math.round(scrollY), document.querySelector('#pane').scrollTop, document.querySelector('#closed').open,"
            " String(getSelection()), events, [search.selectionStart, search.selectionEnd]])")
    before = wink.evaluate(look)
    link = copy("#river")
    check("words also in a search field, a pane and a closed details (a highlight finds words in all three): the link tells"
          " them apart", 
          link == f"{web}/highlight/panes#:~:text=the%20river%20bends,-twice.", link)
    after = [wink.evaluate(look)]
    time.sleep(0.5)
    after.append(wink.evaluate(look))
    check("the page is left as it was, at once and after: its scroll and the pane's (no smooth scroll back), the details shut,"
          " the field's own selection",
          after == [before, before], (before, after))
    check("(and opens on them)", *opens(link, "#river", "Panes"))
    wink.run("close")


@section
def voiceover(wink, web, secure):
    """Wink's own controls as VoiceOver finds them: every button has a name, and never a picture's, and each tab is one button named by its title that selects it, with Close Tab among its actions, as in Safari, in the sidebar and in the tab strip. (Read through the driver, which turns the app's accessibility on for the moment, as VoiceOver does. Nothing asks a page: the engine would turn its own accessibility on for good.)"""
    def controls():
        return wink.output("ax", "ax.txt").splitlines()

    def named(name, listed):
        return [line for line in listed if line.startswith(f'button "{name}"')]

    wink.run(f"open {web}/page/alpha")
    wink.wait("(a page)", lambda s: active(s) == "Page alpha" and "loading=false" in front(s))
    wink.run(f"open {web}/page/beta")
    wink.wait("(another, in front)", lambda s: active(s) == "Page beta" and "loading=false" in front(s))
    listed = controls()
    buttons = [line for line in listed if line.startswith("button ")]
    check("(the window's buttons, as VoiceOver finds them)", len(buttons) >= 8, listed)
    nameless = [line for line in buttons if line.startswith('button ""') and " subrole=" not in line]
    check("every button has a name (the window's own three by theirs)", nameless == [], nameless)
    pictures = [line for line in buttons if re.match(r'button "[a-z0-9]+(\.[a-z0-9]+)+"', line)]
    check("and never a picture's", pictures == [], pictures)
    check("each tab is one button, named by its title, the one in front selected, with Close Tab among its actions",
          named("Page alpha", listed) == ['button "Page alpha" actions=Close Tab']
          and named("Page beta", listed) == ['button "Page beta" selected actions=Close Tab'], buttons)
    check("Reload is named, and so are Back and Forward",
          all(named(name, listed) for name in ("Reload", "Back", "Forward", "Toggle Sidebar")), buttons)
    check("and New Tab, Settings, the privacy shield (saying it is on) and the profile",
          named("New Tab", listed) and named("Settings", listed) and named("Profile", listed)
          and named("Privacy Protections", listed) == ['button "Privacy Protections" value="On"'], buttons)

    wink.run("winky-bar")
    time.sleep(0.5)
    listed = controls()
    check("Winky's bar, opened, has its send button named Ask", named("Ask", listed) == ['button "Ask"'],
          [line for line in listed if line.startswith("button ")])
    wink.run("winky-bar off")
    time.sleep(0.3)
    check("(and closed, it's gone)", not named("Ask", controls()))

    answer = wink.output("ax-do Page alpha | press", "axdo.txt")
    check("VoiceOver's press on a tab", answer == "done=true", answer)
    wink.wait("selects it", lambda s: active(s) == "Page alpha")
    answer = wink.output("ax-do Page beta | Close Tab", "axdo.txt")
    check("and its Close Tab action", answer == "done=true", answer)
    wink.wait("closes it", lambda s: "Page beta" not in titles(s) and "Page alpha" in titles(s))
    check("(the page, never asked, still answers)", wink.evaluate("document.title") == "ok Page alpha",
          wink.evaluate("document.title"))

    wink.run(f"open {web}/page/beta")
    wink.wait("(two tabs again)", lambda s: {"Page alpha", "Page beta"} <= set(titles(s)) and active(s) == "Page beta"
              and "loading=false" in front(s))
    wink.run("tabs top")
    wink.wait("(the tabs in a strip at the top)", lambda s: "Page beta" in titles(s))
    time.sleep(0.5)  # (its rows laid out)
    listed = controls()
    check("in the strip at the top too, each tab is one button named by its title, with Close Tab",
          named("Page alpha", listed) == ['button "Page alpha" actions=Close Tab']
          and named("Page beta", listed) == ['button "Page beta" selected actions=Close Tab'], listed)
    check("and New Tab, Back and Reload are named there",
          all(named(name, listed) for name in ("New Tab", "Back", "Reload")), listed)
    answer = wink.output("ax-do Page alpha | press", "axdo.txt")
    check("(a press there)", answer == "done=true", answer)
    wink.wait("selects one", lambda s: active(s) == "Page alpha")
    wink.run("mute")
    time.sleep(0.3)
    listed = controls()
    check("a muted tab says so after its name, and offers Unmute Tab among its actions",
          named("Page alpha", listed) == ['button "Page alpha" value="Muted" selected actions=Unmute Tab,Close Tab'],
          named("Page alpha", listed))
    wink.run("tabs left")
    wink.wait("(the tabs back in the sidebar)", lambda s: "sidebar=true" in window(s).splitlines()[0])
    wink.run("select-title Page beta", "pin")
    time.sleep(0.3)
    listed = controls()
    tabs = [line for line in listed if line.startswith(('button "Page alpha"', 'button "Page beta"'))]
    check("a pinned tab, a tile above the list, is one button named by its title too",
          tabs == ['button "Page beta" selected actions=Close Tab',
                   'button "Page alpha" value="Muted" actions=Unmute Tab,Close Tab'], tabs)
    wink.run("pin")
    for title in ("Page beta", "Page alpha"):
        wink.run(f"select-title {title}", "close")
        wink.wait(f"({title} closed)", lambda s, title=title: title not in titles(s))


@section
def mouse_buttons(wink, web, secure):
    """The mouse's other buttons, as in Chrome, Firefox and Arc: the middle button opens a link in a new tab behind, closes the tab it is pressed on (a row, a pinned tile, a tab along the top), and opens Back's or Forward's page in a new tab (as ⌘-click does, and ⇧⌘-click in front). A mouse's own Back and Forward buttons go back and forward over the page, unless the page keeps them, and over Wink's own parts of the window as well, where nothing answered them before. And the tab menu's Close Tabs Below (to the Right, along the top), read and chosen through the driver, as SwiftUI's menu draws the same items."""
    made = ("Page alpha", "Page beta", "Page gamma", "Page next", "Page one", "Page two", "Page three", "Page four")

    def origin():
        frame = (lines(window(wink.state()), "root=") or [""])[0].split("content={{")[1].split("}")[0].split(", ")
        return int(float(frame[0])), int(float(frame[1]))

    def in_page(selector, below=0):  # the middle of that element of the page in window points, or that much lower
        where = (f"(() => {{ const b = document.querySelector('{selector}').getBoundingClientRect(); "
                 f"return Math.round(b.left + b.width / 2) + ' ' + Math.round(b.top + b.height / 2); }})()")
        px, py = (int(part) for part in wink.evaluate(where).removeprefix("ok ").split())
        ox, oy = origin()
        return f"{ox + px} {oy + py + below}"

    def row(title):  # the middle of the tab's row, tile or tab along the top
        time.sleep(0.3)  # (laid out)
        return wink.output(f"tab-row {title}", "row.txt")

    def button(name):  # Back's or Forward's middle
        line = [l for l in window(wink.state()).splitlines() if l.strip().startswith("buttons ")][0]
        return " ".join(line.split(f"{name}=")[1].split(",")[:2])

    def menu(title):
        return wink.output(f"tab-menu {title}", "tabmenu.txt").splitlines()

    def reader(state):  # the tab in front's Reader: "on", "available" or "-" (its own line: "front" is Reader's view when on)
        found = [line.split(" reader=", 1)[1].split(" ", 1)[0] for line in lines(window(state), "tab ")
                 if f" title={active(state)} owner=" in line]
        return found[0] if found else ""

    sidebar = "120 700"  # low in the sidebar, under its tabs: Wink's own, not the page's

    # A tab with pages behind it.
    wink.run(f"open {web}/page/alpha")
    wink.wait("(a page)", lambda s: active(s) == "Page alpha" and "loading=false" in front(s))
    for name in ("beta", "gamma"):
        wink.run(f"navigate {web}/page/{name}")
        wink.wait(f"(then {name}, in the same tab)", lambda s, name=name: active(s) == f"Page {name}" and "loading=false" in front(s))

    wink.run(f"click {in_page('#next')} middle")
    wink.wait("the middle button on a link opens it in a new tab, behind this one",
              lambda s: "Page next" in titles(s) and active(s) == "Page gamma")

    blank = in_page("#next", below=150)
    wink.run(f"click {blank} back")
    wink.wait("a mouse's Back button over the page goes back", lambda s: active(s) == "Page beta" and "loading=false" in front(s))
    time.sleep(0.5)
    check("(one page back, not two)", active(wink.state()) == "Page beta", active(wink.state()))
    wink.run(f"click {blank} forward")
    wink.wait("and its Forward button forward", lambda s: active(s) == "Page gamma" and "loading=false" in front(s))
    wink.run(f"click {sidebar} back")
    wink.wait("over the sidebar, Back goes back too (nothing answered it there before)",
              lambda s: active(s) == "Page beta" and "loading=false" in front(s))
    wink.run(f"click {button('Back')} forward")
    wink.wait("and Forward, over the bar's own buttons", lambda s: active(s) == "Page gamma" and "loading=false" in front(s))
    time.sleep(0.5)
    check("(one page each time)", active(wink.state()) == "Page gamma", active(wink.state()))

    check("(a page keeping the Back button for itself)",
          wink.evaluate("addEventListener('mouseup', event => { if (event.button === 3) event.preventDefault() }); 1") == "ok 1")
    wink.run(f"click {blank} back")
    time.sleep(1.5)
    check("keeps it, as in Chrome", active(wink.state()) == "Page gamma", active(wink.state()))
    wink.run(f"click {sidebar} back")
    wink.wait("(over the sidebar it is Wink's)", lambda s: active(s) == "Page beta" and "loading=false" in front(s))

    # Over Reader's article, which has no pages of its own: the tab's, as ⌘[.
    wink.run(f"open {web}/page/plain")
    wink.wait("(another tab)", lambda s: active(s) == "Page plain" and "loading=false" in front(s))
    wink.run(f"navigate {web}/article")
    wink.wait("(an article after it)", lambda s: active(s) == "The Quiet Harbour | Tidewater Journal" and reader(s) == "available")
    wink.run("menu-pick View | Show Reader")
    wink.wait("(in Reader)", lambda s: reader(s) == "on")
    wink.run(f"click {blank} back")
    wink.wait("over Reader's article, Back takes the tab back, out of Reader, as ⌘[ does",
              lambda s: active(s) == "Page plain" and reader(s) != "on" and "loading=false" in front(s))
    wink.run("close")
    wink.wait("(that tab closed)", lambda s: "Page plain" not in titles(s))
    wink.run("select-title Page beta")
    wink.wait("(back to the first)", lambda s: active(s) == "Page beta")

    # Back's and Forward's pages in a new tab (this tab is at beta: alpha behind, gamma ahead).
    wink.run(f"click {button('Back')} middle")
    wink.wait("the middle button on Back opens the page behind in a new tab, behind this one, and this tab stays",
              lambda s: titles(s).count("Page alpha") == 1 and active(s) == "Page beta")
    wink.run(f"click {button('Forward')} cmd")
    wink.wait("⌘-click on Forward, the page ahead, the same way",
              lambda s: titles(s).count("Page gamma") == 1 and active(s) == "Page beta")
    wink.run(f"click {button('Back')} cmd shift")
    wink.wait("⇧⌘-click, in a new tab in front", lambda s: titles(s).count("Page alpha") == 2 and active(s) == "Page alpha")
    state = wink.wait("(where the first tab is still at beta, with a page behind it and one ahead)",
                      lambda s: "Page beta" in titles(s))
    wink.run("select-title Page beta")
    wink.wait("(it is)", lambda s: active(s) == "Page beta" and "back=true forward=true" in front(s))
    wink.run(f"click {sidebar} cmd")  # (a ⌘-click of no consequence: the last event AppKit has)
    count = len(titles(wink.state()))
    # (AppKit's button answers "false" to VoiceOver's press even as it presses: what it does is checked instead.)
    answer = wink.output("ax-do Back | press", "axdo.txt")
    check("(VoiceOver presses Back)", answer.startswith("done="), answer)
    wink.wait("and it just goes back, whatever click came last: no new tab",
              lambda s: active(s) == "Page alpha" and "loading=false" in front(s) and len(titles(s)) == count)
    answer = wink.output("ax-do Forward | press", "axdo.txt")
    check("(and Forward)", answer.startswith("done="), answer)
    wink.wait("(forward again, in place)", lambda s: active(s) == "Page beta" and "loading=false" in front(s)
              and len(titles(s)) == count)

    # The middle button on a tab.
    wink.run(f"click {row('Page next')} middle")
    wink.wait("the middle button on a tab closes it", lambda s: "Page next" not in titles(s))
    check("(the tab in front stays in front)", active(wink.state()) == "Page beta", active(wink.state()))
    wink.run(f"click {row('Page beta')} middle")
    wink.wait("on the tab in front too, and another comes to the front",
              lambda s: "Page beta" not in titles(s) and active(s) not in ("", "Page beta"))
    wink.run(f"click {row('Page gamma')}")
    wink.wait("a click on a tab still selects it: its middle button's place lets every other click through",
              lambda s: active(s) == "Page gamma")
    wink.run("pin")
    check("(pinned: its menu has no tabs below)", eventually(lambda: "Unpin" in menu("Page gamma"))
          and not any(item.startswith("Close Tabs") for item in menu("Page gamma")), menu("Page gamma"))
    wink.run(f"click {row('Page gamma')} middle")
    wink.wait("a pinned tab's tile closes the same way", lambda s: "Page gamma" not in titles(s))

    # Close Tabs Below.
    for name in ("one", "two", "three", "four"):
        wink.run(f"open {web}/page/{name}")
        wink.wait(f"(another tab: {name})", lambda s, name=name: active(s) == f"Page {name}" and "loading=false" in front(s))
    order = titles(wink.state())
    below = order[order.index("Page two") + 1:]
    wink.run("select-title Page four")
    wink.wait("(the last of them in front)", lambda s: active(s) == "Page four")
    items = menu("Page two")
    check("a tab's menu offers Close Tabs Below, before Close Tab", items[-2:] == ["Close Tabs Below", "Close Tab"], items)
    wink.run("tab-menu Page two | Close Tabs Below")
    state = wink.wait("which closes the tabs below it, and those only",
                      lambda s: not set(below) & set(titles(s)) and titles(s) == order[:order.index("Page two") + 1])
    check("and brings it to the front, as the one in front was among them", active(state) == "Page two", active(state))
    check("the last tab's menu still lists it, as one that can't be chosen", "Close Tabs Below (off)" in menu("Page two"),
          menu("Page two"))

    wink.run("tabs top")
    wink.wait("(the tabs along the top)", lambda s: "Page one" in titles(s))
    check("along the top, it's Close Tabs to the Right", "Close Tabs to the Right" in menu("Page one"), menu("Page one"))
    wink.run(f"click {row('Page one')} middle")
    wink.wait("and the middle button closes a tab there too", lambda s: "Page one" not in titles(s))
    wink.run("tabs left")
    wink.wait("(the tabs back in the sidebar)", lambda s: "sidebar=true" in window(s).splitlines()[0])

    for title in made:
        while (left := titles(wink.state()).count(title)):
            wink.run(f"select-title {title}", "close")
            wink.wait(f"({title} closed)", lambda s, title=title, left=left: titles(s).count(title) < left)


@section
def permissions(wink, web, secure):
    """What a site asks to use is answered "for this session only", as the card says: one answer per site for the
    profile, in all its windows, until Wink quits. (Chromium kept it for good, and from then on answered the site
    itself, after a relaunch too.) A private window's answers are its own; the privacy shield lists a site's and
    asks again; Forget This Site forgets them; and a site downloading several files by itself is asked about
    first, where it was refused without a word. MIDI devices are the kind asked for here: they need nothing of
    the Mac's own, no permission and no device."""
    other = web.replace("127.0.0.1", "localhost")  # another site, on the same server
    port = web.rsplit(":", 1)[1]
    ask = ("window.midi = 'asking'; navigator.requestMIDIAccess({sysex: true})"
           ".then(() => window.midi = 'granted', error => window.midi = 'denied ' + error.name); 1")
    query = "(async () => (await navigator.permissions.query({name: 'midi', sysex: true})).state)()"

    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def cards(state):  # the cards up, in every window
        return [line.split(" prompts=", 1)[1].split(" front=", 1)[0] for line in state.splitlines()
                if line.startswith("browser window:") and " prompts=" in line]

    def asking(title):
        return lambda s: any(f'"{title}"' in up for up in cards(s))

    def midi():
        return wink.evaluate("window.midi")

    def listed(host):  # the shield's list for that site, as the driver reads it
        return wink.output(f"permissions {host}", "permissions.txt").splitlines()

    def kept():  # what Chromium keeps of the answers
        return wink.output("permissions-kept", "kept.txt").splitlines()

    def several(prefix):  # the page downloads three files at once, by itself
        return wink.evaluate(f"for (const name of ['{prefix}1.txt', '{prefix}2.txt', '{prefix}3.txt']) {{ "
                             "const a = document.createElement('a'); a.href = URL.createObjectURL(new Blob([name])); "
                             "a.download = name; document.body.append(a); a.click(); } 1")

    def saved(prefix):
        return sorted(name for name in os.listdir(DOWNLOADS) if name.startswith(prefix)) if os.path.isdir(DOWNLOADS) else []

    before = count(wink.state())
    wink.run(f"new-window {web}/page/allow-a")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and loaded("Page allow-a")(s))
    check("(the page asks for MIDI devices)", wink.evaluate(ask) == "ok 1")
    wink.wait("a site asking to use something gets a card", asking("127.0.0.1 wants to control MIDI devices"))
    check("(the page waits for the answer)", midi() == "ok asking", midi())
    wink.run("accept")
    check("Allow lets it", eventually(lambda: midi() == "ok granted"), midi())
    check("the shield lists the answer", listed("127.0.0.1") == [f"http://127.0.0.1:{port}/ MIDI devices allowed"],
          listed("127.0.0.1"))
    check("(Chromium keeps it too, until Wink starts again)", f"midi_sysex http://127.0.0.1:{port},* 1" in kept(), kept())

    wink.run(f"new-window {web}/page/allow-b")
    wink.wait("(another window)", lambda s: count(s) == before + 2 and loaded("Page allow-b")(s))
    wink.evaluate(ask)
    check("in another window, the site has its answer: no card", eventually(lambda: midi() == "ok granted")
          and not any(up != "[]" for up in cards(wink.state())), (midi(), cards(wink.state())))
    wink.run("close-window")
    wink.wait("(that window closed)", lambda s: count(s) == before + 1)

    wink.run(f"window {before}", f"open {other}/page/deny-a")
    wink.wait("(another site)", loaded("Page deny-a"))
    wink.evaluate(ask)
    wink.wait("(it asks)", asking("localhost wants to control MIDI devices"))
    wink.run("deny")
    check("Don't Allow refuses it", eventually(lambda: midi() == "ok denied NotAllowedError"), midi())
    wink.evaluate(ask)
    check("and it is refused again, with no card", eventually(lambda: midi() == "ok denied NotAllowedError")
          and not any(up != "[]" for up in cards(wink.state())), (midi(), cards(wink.state())))
    check("the shield lists that too", listed("localhost") == [f"http://localhost:{port}/ MIDI devices blocked"],
          listed("localhost"))

    wink.run(f"private {web}/page/private-a")
    wink.wait("(a private window)", lambda s: count(s) == before + 2 and loaded("Page private-a")(s))
    wink.evaluate(ask)
    wink.wait("a private window asks for itself, though the site may use them in the everyday windows",
              asking("127.0.0.1 wants to control MIDI devices"))
    wink.run("deny")
    check("(refused there)", eventually(lambda: midi() == "ok denied NotAllowedError"), midi())
    check("its answers are its own", listed("127.0.0.1") == [f"http://127.0.0.1:{port}/ MIDI devices blocked"],
          listed("127.0.0.1"))
    wink.run("close-window")
    wink.wait("(the private window closed)", lambda s: count(s) == before + 1)
    wink.run(f"private {web}/page/private-b")
    wink.wait("(another private window, after that one)", lambda s: count(s) == before + 2 and loaded("Page private-b")(s))
    check("starts with no answers", listed("127.0.0.1") == ["none"], listed("127.0.0.1"))
    wink.evaluate(ask)
    wink.wait("and asks for itself again", asking("127.0.0.1 wants to control MIDI devices"))
    wink.run("deny")
    check("(refused there too)", eventually(lambda: midi() == "ok denied NotAllowedError"), midi())
    wink.run("close-window")
    wink.wait("(that one closed too)", lambda s: count(s) == before + 1)
    wink.run(f"window {before}")
    wink.wait("(back in this section's window)", loaded("Page deny-a"))
    check("and the everyday windows' answer is as it was",
          eventually(lambda: listed("127.0.0.1") == [f"http://127.0.0.1:{port}/ MIDI devices allowed"]), listed("127.0.0.1"))

    check("(a mark on the page)", wink.evaluate("window.mark = 'kept'; 1") == "ok 1")
    wink.run("ask-again")
    check("the shield's Ask Again loads the page again", eventually(lambda: wink.evaluate("window.mark ?? 'gone'") == "ok gone"))
    wink.wait("(loaded)", loaded("Page deny-a"))
    check("having forgotten the site's answers", listed("localhost") == ["none"], listed("localhost"))
    check("Chromium's too", not any(f" http://localhost:{port}," in line for line in kept()), kept())
    check("(the page sees it would be asked)", wink.evaluate(query) == "ok prompt", wink.evaluate(query))
    wink.evaluate(ask)
    wink.wait("so the site is asked again", asking("localhost wants to control MIDI devices"))
    wink.run("accept")
    check("(and let, this time)", eventually(lambda: midi() == "ok granted"), midi())

    check("(the page downloads three files at once, by itself)", several("several-b") == "ok 1")
    wink.wait("a site downloading several files by itself is asked about first (it was refused without a word)",
              asking("localhost wants to download several files"))
    check("(the first is through, and the others wait)", eventually(lambda: saved("several-b") == ["several-b1.txt"]),
          saved("several-b"))
    wink.run("deny")
    time.sleep(1.5)
    check("Don't Allow: the others never come", saved("several-b") == ["several-b1.txt"], saved("several-b"))
    check("(listed as such)", f"http://localhost:{port}/ Several downloads blocked" in listed("localhost"), listed("localhost"))
    wink.run(f"open {web}/page/several")
    wink.wait("(the first site again)", loaded("Page several"))
    several("several-a")
    wink.wait("(asked)", asking("127.0.0.1 wants to download several files"))
    wink.run("accept")
    check("Allow: all three come", eventually(lambda: saved("several-a") == ["several-a1.txt", "several-a2.txt", "several-a3.txt"]),
          saved("several-a"))

    wink.run("forget-site")
    check("Forget This Site forgets what the site was let use", eventually(lambda: listed("127.0.0.1") == ["none"]),
          listed("127.0.0.1"))
    check("in Chromium too, and only that site's", not any(f" http://127.0.0.1:{port}," in line for line in kept())
          and f"midi_sysex http://localhost:{port},* 1" in kept(), kept())

    wink.relaunch()
    wink.wait("(Wink again, its windows back)", lambda s: count(s) == before + 1)
    check("Wink starts again with no answer kept", kept() == ["none"], kept())
    wink.run(f"window {before}", f"open {other}/page/deny-b")
    wink.wait("(the other site again)", loaded("Page deny-b"))
    check("the site let use them before would be asked again", wink.evaluate(query) == "ok prompt", wink.evaluate(query))
    check("and the shield lists nothing", listed("localhost") == ["none"], listed("localhost"))

    wink.run("downloads-clear")
    wink.run(f"window {before}", "close-window")
    wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before)


def agent_bridge(name):
    """Wink's MCP bridge, as an agent would run it, talking to the copy under test: (the bridge, `call`), connected,
    or None. Only with the copy's socket there: without it, the bridge would open a Wink of its own. `call(method,
    params)` asks, on a thread of its own: (that thread, a dict that gets the answer as "reply")."""
    socket_path = os.path.join(WORK, "mcp.sock")
    check("(Wink's agent socket is there)", os.path.exists(socket_path), socket_path)
    if not os.path.exists(socket_path):
        return None
    env = dict(os.environ, WINK_MCP_SOCKET="mcp.sock", WINK_HOME=os.path.join(WORK, "home"), WINK_DEBUG_DIR=DEBUG,
               WINK_DEBUG_HEADLESS="1")
    env.pop("WINK_HEADLESS", None)
    bridge = subprocess.Popen([os.path.join(APP, "Contents", "MacOS", "wink-mcp")], cwd=WORK, env=env,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    sent = [0]

    def call(method, params):
        sent[0] += 1
        number, answer = sent[0], {}

        def exchange():
            bridge.stdin.write((json.dumps({"jsonrpc": "2.0", "id": number, "method": method, "params": params})
                                + "\n").encode())
            bridge.stdin.flush()
            for line in bridge.stdout:
                message = json.loads(line)
                if message.get("id") == number:
                    answer["reply"] = message
                    return
        asking = threading.Thread(target=exchange, daemon=True)
        asking.start()
        return asking, answer

    asking, answer = call("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                         "clientInfo": {"name": name, "version": "1"}})
    asking.join(20)
    check("(an agent connects)", "result" in answer.get("reply", {}), answer)
    bridge.stdin.write(b'{"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}}\n')
    bridge.stdin.flush()
    return bridge, call


def agent_said(answer):
    """The text of a tool's answer."""
    return "\n".join(part.get("text", "") for part in answer.get("reply", {}).get("result", {}).get("content", []))


@section
def waiting_cards(wink, web, secure):
    """A card for a tab behind (a sign-in, an app to open) waits for that tab to come to the front, as in Chrome and
    Safari, where Wink used to take you to the tab at once; the tab says it is waiting. A card goes with its tab when
    you look at another one, and comes back with it. A site's question goes when its page does, with no answer kept.
    (An agent's question still comes to the front: it has a time to be answered in.)"""
    other = web.replace("127.0.0.1", "localhost")  # another site, on the same server, never signed in to in this run
    ask = ("window.midi = 'asking'; navigator.requestMIDIAccess({sysex: true})"
           ".then(() => window.midi = 'granted', error => window.midi = 'denied ' + error.name); 1")
    later = ask.replace("navigator.requestMIDIAccess", "setTimeout(() => navigator.requestMIDIAccess").replace(
        "error.name); 1", "error.name), 1000); 1")

    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def shown(state):  # the cards on show in the window in front
        head = window(state).splitlines()[:1]
        return head[0].split(" prompts=", 1)[1].split(" front=", 1)[0] if head else "?"

    def waiting(state):  # the cards waiting for their tabs, in the window in front
        found = lines(window(state), "cards waiting=")
        return found[0].split("cards waiting=", 1)[1] if found else "?"

    def says_waiting(state, title):
        found = [line for line in lines(window(state), "tab ") if f" title={title} owner=" in line]
        return bool(found) and " waiting=true " in found[0]

    def midi():
        return wink.evaluate("window.midi")

    before = count(wink.state())
    wink.run(f"new-window {web}/page/front-a")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and loaded("Page front-a")(s))
    wink.run(f"open {other}/page/behind-b")
    wink.wait("(a second tab, of another site)", loaded("Page behind-b"))

    # A site asking to use something from a tab behind: the engine holds the question until the tab is in front.
    check("(it will ask in a moment)", wink.evaluate(later) == "ok 1")
    wink.run("select-title Page front-a")
    wink.wait("(the first tab in front)", loaded("Page front-a"))
    time.sleep(2.5)
    state = wink.state()
    check("a tab behind asking to use something leaves you where you are", active(state) == "Page front-a", active(state))
    check("with no card over the tab in front", shown(state) == "[]", shown(state))
    wink.run("select-title Page behind-b")
    state = wink.wait("brought to the front, its card is there", lambda s: active(s) == "Page behind-b"
                      and "localhost wants to control MIDI devices" in shown(s))
    check("(one card)", shown(state).count("wants to") == 1, shown(state))
    wink.run("select-title Page front-a")
    state = wink.wait("looking at another tab, the card goes with its tab",
                      lambda s: active(s) == "Page front-a" and shown(s) == "[]"
                      and "localhost wants to control MIDI devices" in waiting(s))
    check("and that tab says it is waiting", says_waiting(state, "Page behind-b"), lines(window(state), "tab "))
    check("(the tab in front doesn't)", not says_waiting(state, "Page front-a"), lines(window(state), "tab "))
    wink.run("select-title Page behind-b")
    state = wink.wait("and comes back with it", lambda s: active(s) == "Page behind-b"
                      and "localhost wants to control MIDI devices" in shown(s))
    check("(still one card)", shown(state).count("wants to") == 1, shown(state))
    check("(the page still waits for the answer)", midi() == "ok asking", midi())
    wink.run("deny")
    check("which it gets", eventually(lambda: midi() == "ok denied NotAllowedError"), midi())
    state = wink.wait("and nothing waits any more", lambda s: shown(s) == "[]" and waiting(s) == "[]")
    check("(the tab no longer says it is waiting)", not says_waiting(state, "Page behind-b"), lines(window(state), "tab "))

    # A site's question goes when its page does.
    wink.run("select-title Page front-a")
    wink.wait("(the first tab)", loaded("Page front-a"))
    wink.evaluate(ask)
    wink.wait("(it asks)", lambda s: "127.0.0.1 wants to control MIDI devices" in shown(s))
    wink.run(f"navigate {web}/page/front-c")
    wink.wait("the page going, its question goes too",
              lambda s: loaded("Page front-c")(s) and shown(s) == "[]" and waiting(s) == "[]")
    answers = wink.output("permissions 127.0.0.1", "permissions.txt")
    check("with no answer kept for the site", answers == "none", answers)
    wink.evaluate(ask)
    wink.wait("so the new page is asked again", lambda s: "127.0.0.1 wants to control MIDI devices" in shown(s))
    wink.run("deny")
    check("(refused)", eventually(lambda: midi() == "ok denied NotAllowedError"), midi())
    wink.run("ask-again")  # (this section's answers, forgotten)
    wink.wait("(reloaded)", loaded("Page front-c"))
    wink.run("select-title Page behind-b", "ask-again")
    wink.wait("(reloaded)", loaded("Page behind-b"))

    # A sign-in a tab behind needs (which nothing holds back) waits for that tab: you stay where you are.
    check("(it will go to a page behind a sign-in in a moment)",
          wink.evaluate("setTimeout(() => location.href = '/protected', 1000); 1") == "ok 1")
    wink.run("select-title Page front-c")
    wink.wait("(the first tab in front)", loaded("Page front-c"))
    state = wink.wait("a tab behind that needs a sign-in leaves you where you are, its card waiting",
                      lambda s: "Sign in to localhost" in waiting(s))
    check("in front, still the tab you were looking at", active(state) == "Page front-c", active(state))
    check("with no card over it", shown(state) == "[]", shown(state))
    check("the tab behind says it is waiting", says_waiting(state, "Page behind-b"), lines(window(state), "tab "))
    wink.run("select-title Page behind-b")
    state = wink.wait("brought to the front, its card is there",
                      lambda s: active(s) == "Page behind-b" and "Sign in to localhost" in shown(s) and waiting(s) == "[]")
    wink.run("select-title Page front-c")
    wink.wait("looking at another tab, the card goes with its tab",
              lambda s: active(s) == "Page front-c" and shown(s) == "[]" and "Sign in to localhost" in waiting(s))
    # The same sign-in asked for in front: the one card comes to the tab in front, and one answer serves both. (At
    # another address of that server: the very same one would wait on the engine's cache, held by the tab behind.)
    wink.run(f"navigate {other}/protected?front")
    state = wink.wait("the same sign-in asked for in front: its card comes to the tab in front",
                      lambda s: "Sign in to localhost" in shown(s) and waiting(s) == "[]")
    check("(one card for both)", shown(state).count("Sign in") == 1, shown(state))
    check("(and the tab behind no longer waits on its own)", not says_waiting(state, "Page behind-b"),
          lines(window(state), "tab "))
    wink.run("deny")
    wink.wait("Cancel answers both tabs", lambda s: titles(s).count("Not authorized") == 2
              and shown(s) == "[]" and waiting(s) == "[]")

    # A window behind: its page's card shows there, and doesn't bring the window forward, which would take the keys
    # from the window being typed in (to the page, or into a sign-in card's name).
    wink.run(f"navigate {web}/page/front-d")
    wink.wait("(a page)", loaded("Page front-d"))
    check("(it will go to a page behind a sign-in in a moment)",
          wink.evaluate(f"setTimeout(() => location.href = '{other}/protected?behind', 1500); 1") == "ok 1")
    wink.run(f"new-window {web}/page/elsewhere")
    wink.wait("(another window, in front)", lambda s: count(s) == before + 2 and loaded("Page elsewhere")(s))
    time.sleep(3)
    state = wink.state()
    check("a card for a page in a window behind leaves the window in front where it is",
          active(state) == "Page elsewhere" and shown(state) == "[]", window(state).splitlines()[:1])
    behind = [block.splitlines()[0] for block in ("\n" + state).split("\nbrowser window:")[1:] if "title=Page front-d " in block]
    check("and shows in its own window", bool(behind) and "Sign in to localhost" in behind[0], behind)
    wink.run("close-window")
    wink.wait("(the other window closed)", lambda s: count(s) == before + 1)
    wink.run(f"window {before}")
    wink.wait("(this section's window, with its card)", lambda s: "Sign in to localhost" in shown(s))
    wink.run("deny")
    wink.wait("(cancelled)", lambda s: shown(s) == "[]" and titles(s).count("Not authorized") == 2)

    # A sign-in card another tab waits on too: closing its tab hands it over, and the other still gets its answer.
    wink.run(f"navigate {other}/protected?one")
    wink.wait("(it asks)", lambda s: "Sign in to localhost" in shown(s))
    wink.run(f"open {other}/protected?two")
    wink.wait("(a new tab in front asks the same: the card comes to it)",
              lambda s: len(titles(s)) == 3 and "Sign in to localhost" in shown(s) and waiting(s) == "[]")
    wink.run("close")
    wink.wait("closing the tab with the card hands the card to the tab that waits on it too",
              lambda s: len(titles(s)) == 2 and "Sign in to localhost" in shown(s) + waiting(s))
    wink.run(f"select-title {other}/protected?one")
    wink.wait("(that tab in front, with the card)", lambda s: "Sign in to localhost" in shown(s))
    wink.run("deny")
    wink.wait("and its answer reaches that tab", lambda s: shown(s) == "[]" and waiting(s) == "[]"
              and titles(s).count("Not authorized") == 2)

    # An agent whose tab needs a sign-in hears at once that only the user can give it, while the user stays where
    # they are (an agent's tab opens behind), rather than after its wait for the page runs out.
    found = agent_bridge("waiting-cards")
    if found:
        bridge, rpc = found
        try:
            started = time.time()
            asking, answer = rpc("tools/call", {"name": "tab_open", "arguments": {"url": f"{other}/protected?agent"}})
            wink.wait("(its first move asks the user to let it in: an agent's card, in front at once)",
                      lambda s: "wants to use Wink" in shown(s))
            wink.run("accept")  # (Allow, this once)
            asking.join(60)
            took = time.time() - started
            said = agent_said(answer)
            check("the agent hears that its tab waits for the user's sign-in",
                  "Waiting for the user: Wink shows “Sign in to localhost" in said and "only they can answer" in said, said)
            check("at once, not when its wait for the page runs out", took < 15, f"{took:.1f}s")
            state = wink.wait("while the user stays where they are, the card waiting on the agent's tab",
                              lambda s: "Sign in to localhost" in waiting(s))
            check("(the tab in front is still theirs)", active(state) == "Not authorized" and shown(state) == "[]",
                  window(state).splitlines()[:1])
            asking, answer = rpc("tools/call", {"name": "tabs_list", "arguments": {}})
            asking.join(30)
            listed = agent_said(answer)
            check("and its list of tabs says so", "(yours, waiting for the user's answer)" in listed, listed)
        finally:
            bridge.kill()
            bridge.wait()
        wink.run(f"select-title {other}/protected?agent")
        wink.wait("(the agent's tab in front, with its card)", lambda s: "Sign in to localhost" in shown(s))
        wink.run("deny")
        wink.wait("(cancelled)", lambda s: shown(s) == "[]" and waiting(s) == "[]")

    wink.run(f"window {before}", "close-window")
    wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before)

@section
def form_pages(wink, web, secure):
    """A page that came from a form, as in Safari and Chrome: Reload asks before sending the form again, where it did
    nothing at all (Chromium drops it unless asked, and nobody asked). Back to one its site said not to keep says why
    it can't be shown and offers to send the form again, where its Try Again did nothing either. A page that didn't
    load shows its own address, not the page before's. Such a page is never put to sleep (waking it would load its
    address without the form), and an agent's reload of one waits for the user, and the agent hears so."""
    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def shown(state):  # the cards on show in the window in front
        head = window(state).splitlines()[:1]
        return head[0].split(" prompts=", 1)[1].split(" front=", 1)[0] if head else "?"

    def card(state):  # the card on show, in full
        found = lines(window(state), "prompt title=")
        return found[0] if found else ""

    def send(action):  # a form put on the page in front, and sent
        return wink.evaluate("document.body.insertAdjacentHTML('beforeend', '<form method=post action=" + action
                             + "><input name=q value=hello></form>'); document.forms[0].submit(); 1")

    def failure(state):
        return lines(window(state), "failure page:") + lines(window(state), "failure button=")

    def address(state):
        return front(state).rsplit(" ", 1)[1]

    def tab_line(state, title):
        found = [line for line in lines(window(state), "tab ") if f" title={title} owner=" in line]
        return found[0] if found else ""

    first = len(Site.forms)
    before = count(wink.state())
    wink.run(f"new-window {web}/page/form-a")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and loaded("Page form-a")(s))
    check("(a form is sent)", send("/form/kept") == "ok 1")
    wink.wait("(the page it led to)", loaded(f"Sent {first + 1}"))
    check("(sent once)", Site.forms[first:] == [("/form/kept", "q=hello")], Site.forms[first:])

    wink.run("reload")
    state = wink.wait("Reload on a page that came from a form asks before sending the form again",
                      lambda s: "Send the form again?" in shown(s))
    check("saying which site, and what sending it again can do",
          "a form you sent to 127.0.0.1." in card(state) and "can repeat what it did" in card(state), card(state))
    check("with Cancel, and Send Again", card(state).endswith('buttons=["Cancel", "Send Again"]'), card(state))
    check("nothing is sent while it asks", len(Site.forms) == first + 1, Site.forms[first:])
    check("(the tab says it waits for an answer)", " waiting=true " in front(state), front(state))
    wink.run("reload")
    time.sleep(0.5)
    asked = lines(window(wink.state()), "prompt title=")
    check("Reload again doesn't ask twice", len(asked) == 1, asked)
    wink.run("prompt-button Cancel")
    wink.wait("Cancel sends nothing", lambda s: shown(s) == "[]")
    time.sleep(0.5)
    state = wink.state()
    check("(the page as it was, nothing sent)", active(state) == f"Sent {first + 1}" and len(Site.forms) == first + 1,
          (active(state), Site.forms[first:]))
    wink.run("reload")
    wink.wait("(asked again)", lambda s: "Send the form again?" in shown(s))
    wink.run("prompt-button Send Again")
    wink.wait("Send Again sends the form again", loaded(f"Sent {first + 2}"))
    check("once", Site.forms[first + 1:] == [("/form/kept", "q=hello")], Site.forms[first:])

    wink.run("reload")
    wink.wait("(asked once more)", lambda s: "Send the form again?" in shown(s))
    check("(the page goes on by itself)",
          wink.evaluate(f"setTimeout(() => location.href = '{web}/page/moved-a', 300); 1") == "ok 1")
    state = wink.wait("the question goes with its page", lambda s: loaded("Page moved-a")(s) and shown(s) == "[]")
    check("unanswered: nothing sent", len(Site.forms) == first + 2, Site.forms[first:])
    check("(and the tab waits for nothing)", " waiting=false " in front(state), front(state))

    # Back to a page from a form that its site said not to keep (Cache-Control: no-store): Chromium can't show it
    # without sending the form again.
    wink.run(f"navigate {web}/page/form-b")
    wink.wait("(a page with another form)", loaded("Page form-b"))
    check("(its form sent)", send("/form/nostore") == "ok 1")
    wink.wait("(the page it led to, which its site says not to keep)", loaded(f"Sent {first + 3}"))
    wink.run(f"navigate {web}/page/after-b")
    wink.wait("(a page after it)", loaded("Page after-b"))
    wink.run("back")
    state = wink.wait("Back to it says why it can't be shown",
                      lambda s: "failure=-400" in front(s) and "This page came from a form" in "".join(failure(s)))
    check("and what showing it would take", failure(state) == [
        "failure page: This page came from a form | Showing it again means sending the form again, which can repeat "
        "what it did, such as an order or a post.", "failure button=Send Again form=true"], failure(state))
    check("the address bar says which page that is, not the page Back left", address(state) == f"{web}/form/nostore"
          and web.split("//", 1)[1] + "/form/nostore " in "".join(lines(window(state), "address ")),
          (address(state), lines(window(state), "address ")))
    check("(nothing sent by going back)", len(Site.forms) == first + 3, Site.forms[first:])
    wink.run("reload")
    wink.wait("Reload there asks", lambda s: "Send the form again?" in shown(s))
    wink.run("prompt-button Cancel")
    wink.wait("(cancelled)", lambda s: shown(s) == "[]")
    check("(nothing sent)", len(Site.forms) == first + 3, Site.forms[first:])
    wink.run("failure-button")
    wink.wait("the page's own Send Again sends the form, asking nothing more", loaded(f"Sent {first + 4}"))
    check("once", Site.forms[first + 3:] == [("/form/nostore", "q=hello")], Site.forms[first:])

    # A tab behind whose page came from a form stays awake: waking loads its address, without the form.
    wink.run(f"open {web}/page/plain-c")
    wink.wait("(a plain page in another tab)", loaded("Page plain-c"))
    wink.run(f"open {web}/page/front-c")
    wink.wait("(and a third tab in front)", loaded("Page front-c"))
    wink.run("sleep-sweep")
    state = wink.wait("the sleeper puts a tab behind to sleep", lambda s: " asleep=true " in tab_line(s, "Page plain-c"))
    time.sleep(1.0)
    state = wink.state()
    check("but not one whose page came from a form", " asleep=false " in tab_line(state, f"Sent {first + 4}"),
          tab_line(state, f"Sent {first + 4}"))

    # A page that didn't load shows its own address, whatever led there.
    check("(a link followed, to a port no browser loads)",
          wink.evaluate("location.href = 'http://127.0.0.1:9/nothing-here'; 1") == "ok 1")
    state = wink.wait("a page that didn't load", lambda s: "failure=-312" in front(s))
    check("shows its own address, not the page the link was on", address(state) == "http://127.0.0.1:9/nothing-here"
          and "127.0.0.1:9/nothing-here " in "".join(lines(window(state), "address ")),
          (address(state), lines(window(state), "address ")))
    check("(with a plain Try Again: no form there)", lines(window(state), "failure button=")
          == ["failure button=Try Again form=false"], failure(state))
    wink.run(f"navigate {web}/page/form-d")
    wink.wait("(a page with a form)", loaded("Page form-d"))
    check("(its form sent to a port no browser loads)", send("http://127.0.0.1:9/down") == "ok 1")
    state = wink.wait("a form that couldn't be sent fails as any page does", lambda s: "failure=-312" in front(s))
    check("and its page says trying again sends the form again", failure(state) == [
        "failure page: This port is off limits | This page came from a form. Trying again sends the form again, which "
        "can repeat what it did, such as an order or a post.", "failure button=Send Again form=true"], failure(state))
    check("(at its own address)", address(state) == "http://127.0.0.1:9/down", address(state))
    wink.run("reload")
    wink.wait("Reload there asks first", lambda s: "Send the form again?" in shown(s))
    wink.run("prompt-button Cancel")
    wink.wait("(cancelled)", lambda s: shown(s) == "[]")

    # An agent's reload of a page that came from a form waits for the user's answer, and the agent hears so at once.
    found = agent_bridge("form-pages")
    if found:
        bridge, rpc = found
        try:
            asking, answer = rpc("tools/call", {"name": "tab_open", "arguments": {"url": f"{web}/form-auto"}})
            wink.wait("(the agent's first move asks the user to let it in)", lambda s: "wants to use Wink" in shown(s))
            wink.run("accept")  # (Allow, this once)
            asking.join(60)
            tab = re.search(r"tab_id: (\S+)", agent_said(answer))
            check("(the agent has a tab)", tab is not None, agent_said(answer))
            sent = first + 5
            state = wink.wait("(its page sends a form as it comes)", lambda s: tab_line(s, f"Sent {sent}") != "")
            if tab:
                started = time.time()
                asking, answer = rpc("tools/call", {"name": "reload", "arguments": {"tab_id": tab.group(1)}})
                asking.join(60)
                said = agent_said(answer)
                check("the agent's reload waits for the user, and it hears so",
                      "Waiting for the user: Wink shows “Send the form again?”" in said, said)
                check("at once", time.time() - started < 10, f"{time.time() - started:.1f}s")
                check("nothing sent", len(Site.forms) == sent, Site.forms[first:])
        finally:
            bridge.kill()
            bridge.wait()
        wink.run(f"select-title Sent {sent}")
        wink.wait("(the agent's tab in front, with its card)", lambda s: "Send the form again?" in shown(s))
        wink.run("prompt-button Cancel")
        wink.wait("(cancelled)", lambda s: shown(s) == "[]")
        check("(nothing sent)", len(Site.forms) == sent, Site.forms[first:])

    wink.run(f"window {before}", "close-window")
    wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before)


@section
def sleeping_tabs(wink, web, secure):
    """A tab put to sleep keeps its history, as with Chrome's memory saver, where it used to come back with its address
    only: its page's process ends, the tab keeps the rest, and when it is shown its page loads again from its history,
    scrolled where it was. Not when that would break another tab: a process that also holds another tab's page, or may
    run a worker another tab of its site uses, is left alone, and a tab with history stays awake rather than keep only
    the addresses of its pages (one without goes as before). A tab with something typed in it isn't put to sleep. An
    agent's tab wakes for it."""
    port = web.rsplit(":", 1)[1]
    nap, workers = f"http://{NAP_HOST}:{port}", f"http://{NAP_WORKER_HOST}:{port}"

    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def tab_line(state, title):
        found = [line for line in lines(window(state), "tab ") if f" title={title} owner=" in line]
        return found[0] if found else ""

    def has(title, *marks):
        return lambda s: all(f" {mark} " in tab_line(s, title) for mark in marks)

    def pid_of(title):  # the process of the tab's page, or None: it has none
        block, found = False, []
        for line in wink.output("processes", "processes.txt").splitlines():
            if line.startswith("tab "):
                block = line.startswith(f"tab {title} ")
            elif block and line.strip().startswith("main "):
                found.append(int(line.split(" pid=", 1)[1].split(" ", 1)[0]))
        return found[0] if found else None

    def alive(pid):
        try:
            os.kill(pid, 0)
            return True
        except ProcessLookupError:
            return False

    def scrolled(y):
        for _ in range(40):
            if wink.evaluate("scrollY") == f"ok {y}":
                return True
            time.sleep(0.25)
        return False

    before = count(wink.state())
    wink.run(f"new-window {nap}/page/one")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and loaded("Page one")(s))
    wink.run(f"navigate {nap}/long/two")
    wink.wait("(a long page)", loaded("Long two"))
    wink.evaluate("window.scrollTo(0, 2000); 1")
    wink.run(f"navigate {nap}/page/three")
    wink.wait("(on)", loaded("Page three"))
    wink.run("back")
    wink.wait("(and back to the long page)", loaded("Long two"))
    check("(scrolled down it)", scrolled(2000), wink.evaluate("scrollY"))
    wink.run(f"open {nap}/page/elsewhere")
    wink.wait("(another tab of its site in front)", loaded("Page elsewhere"))
    process = pid_of("Long two")
    check("(its page has a process)", process is not None and alive(process), process)
    wink.run("sleep-keep Long two")
    state = wink.wait("a tab put to sleep", has("Long two", "asleep=true"))
    check("keeps its Back and Forward", has("Long two", "back=true", "forward=true")(state), tab_line(state, "Long two"))
    time.sleep(0.5)
    check("its page's process has ended", process is not None and not alive(process), process)
    check("(and it has no page now)", pid_of("Long two") is None, wink.output("processes", "processes.txt"))
    hits = Site.hits.get("/long/two", 0)
    wink.run("select-title Long two")
    state = wink.wait("shown, it wakes", loaded("Long two"))
    check("its page loads again", Site.hits.get("/long/two", 0) == hits + 1, Site.hits.get("/long/two", 0) - hits)
    check("with its Back and Forward", has("Long two", "asleep=false", "back=true", "forward=true")(state),
          tab_line(state, "Long two"))
    check("scrolled where it was", scrolled(2000), wink.evaluate("scrollY"))
    wink.run("back")
    wink.wait("Back goes where it went before it slept", loaded("Page one"))
    wink.run("forward", "forward")
    wink.wait("and Forward through the pages it had", loaded("Page three"))

    # A window a page opens shares its process: neither tab's sleep may end it while the other is awake.
    wink.run(f"open {nap}/page/p0")
    wink.wait("(a tab)", loaded("Page p0"))
    wink.run(f"navigate {nap}/page/parent")
    wink.wait("(with history)", loaded("Page parent"))
    wink.run("popups-allow on")
    try:
        wink.evaluate("window.child = window.open('/page/child'); 1")
        wink.wait("(it opens a window, which comes as a tab)", loaded("Page child"))
    finally:
        wink.run("select-title Page parent", "popups-allow off")
    wink.run(f"open {nap}/page/front")
    wink.wait("(another tab in front)", loaded("Page front"))
    shared = pid_of("Page parent")
    check("(the two pages share a process)", shared is not None and pid_of("Page child") == shared,
          (shared, pid_of("Page child")))
    wink.run("sleep-keep Page parent")
    state = wink.wait("a tab whose process holds another tab's page", has("Page parent", "postponed=true"))
    check("stays awake rather than keep only the addresses of its pages", has("Page parent", "asleep=false", "back=true")(state),
          tab_line(state, "Page parent"))
    check("(and the process goes on)", alive(shared), shared)
    wink.run("sleep-keep Page child")
    state = wink.wait("one with no history to lose sleeps as before", has("Page child", "asleep=true"))
    wink.run("sleep-keep Page parent")
    state = wink.wait("and once its process holds only its own page, the tab sleeps", has("Page parent", "asleep=true"))
    check("with its history", has("Page parent", "back=true")(state), tab_line(state, "Page parent"))
    time.sleep(0.5)
    check("(the process ended then)", not alive(shared), shared)

    # A site's shared worker runs in one of its processes, and serves its pages in every tab.
    wink.run(f"open {workers}/page/x0")
    wink.wait("(a tab)", loaded("Page x0"))
    wink.run(f"navigate {workers}/worker/x")
    wink.wait("(on to a page that starts a shared worker)", loaded("Worker x"))
    wink.run(f"open {workers}/worker/y")
    wink.wait("(another tab using it)", loaded("Worker y"))
    wink.evaluate("document.dispatchEvent(new Event('ping')); 1")
    wink.wait("(which answers)", loaded("Worker y pong n"))
    x, y = pid_of("Worker x"), pid_of("Worker y pong n")
    check("(each page in a process of its own)", None not in (x, y) and x != y, (x, y))
    wink.run("sleep-keep Worker x")
    state = wink.wait("a tab whose process may run a worker another tab uses", has("Worker x", "postponed=true"))
    check("stays awake", has("Worker x", "asleep=false")(state), tab_line(state, "Worker x"))
    wink.evaluate("document.title = 'Worker y'; document.dispatchEvent(new Event('ping')); 1")
    wink.wait("and the other tab's worker still answers", loaded("Worker y pong n"))
    wink.run("close")
    wink.wait("(that other tab closed)", lambda s: tab_line(s, "Worker y pong n") == "")
    wink.run("select-title Page front", "sleep-keep Worker x")
    state = wink.wait("with no other tab of its site, the tab sleeps", has("Worker x", "asleep=true"))
    check("(with its history)", has("Worker x", "back=true")(state), tab_line(state, "Worker x"))

    # The sleeper's own rounds: something typed in a page keeps its tab awake, as in Chrome.
    wink.run(f"open {nap}/long/typed")
    wink.wait("(a page)", loaded("Long typed"))
    wink.evaluate("document.getElementById('note').value = 'half a thought'; 1")
    wink.run(f"open {nap}/page/control")
    wink.wait("(and another, with nothing typed)", loaded("Page control"))
    wink.run(f"open {nap}/page/front2")
    wink.wait("(and another in front)", loaded("Page front2"))
    wink.run("sleep-sweep")
    state = wink.wait("the sleeper puts tabs behind to sleep", has("Page control", "asleep=true"))
    state = wink.wait("but not one with something typed in it", has("Long typed", "postponed=true"))
    check("(awake)", has("Long typed", "asleep=false")(state), tab_line(state, "Long typed"))
    wink.run("select-title Long typed")
    wink.wait("(in front)", loaded("Long typed"))
    check("(what was typed is there)", wink.evaluate("document.getElementById('note').value") == "ok half a thought")

    # An agent's tab that sleeps wakes for the agent.
    found = agent_bridge("sleeping-tabs")
    if found:
        bridge, rpc = found
        try:
            asking, answer = rpc("tools/call", {"name": "tab_open", "arguments": {"url": f"{nap}/page/agent"}})
            wink.wait("(the agent's first move asks the user to let it in)", lambda s: "wants to use Wink" in s)
            wink.run("accept")  # (Allow, this once)
            asking.join(60)
            tab = re.search(r"tab_id: (\S+)", agent_said(answer))
            check("(the agent has a tab)", tab is not None, agent_said(answer))
            if tab:
                wink.wait("(its page)", lambda s: has("Page agent", "loading=false")(s))
                wink.run("select-title Long typed", "sleep-keep Page agent")
                wink.wait("(the agent's tab asleep)", has("Page agent", "asleep=true"))
                asking, answer = rpc("tools/call", {"name": "read_page", "arguments": {"tab_id": tab.group(1)}})
                asking.join(60)
                said = agent_said(answer)
                check("an agent reading its tab that sleeps gets the page", "next" in said, said)
                check("(the tab awake again)", has("Page agent", "asleep=false")(wink.state()), tab_line(wink.state(), "Page agent"))
        finally:
            bridge.kill()
            bridge.wait()

    wink.run(f"window {before}", "close-window")
    wink.wait("(this section's window closed, sleeping tabs and all)", lambda s: count(s) == before)


@section
def session_history(wink, web, secure):
    """A tab keeps its Back and Forward list, as in Safari and Chrome, where it used to come back with its page only:
    after Wink quits and starts again, in a closed tab reopened, in a duplicate, in a tab put to sleep without its page.
    Each page behind or ahead stands in the list for its page, which loads only when the tab goes there; none counts as
    a visit, and the address bar and the list Back holds name the page. No web page can show those of Wink's own. A
    list kept has no names and passwords, no page a form sent but the one the tab is on, nothing private; and Clear
    Browsing Data and Forget This Site take their pages out of every tab's list, open or kept."""
    other = web.replace("127.0.0.1", "localhost")  # another site, on the same server
    saved_at = os.path.join(WORK, "home", "state", "session.json")

    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def tab_line(state, title):
        found = [line for line in lines(window(state), "tab ") if f" title={title} owner=" in line]
        return found[-1] if found else ""

    def has(title, *marks):
        return lambda s: all(f" {mark} " in tab_line(s, title) for mark in marks)

    def address(state):
        return front(state).rsplit(" ", 1)[1]

    def listed(which):  # what holding Back (or Forward) lists: "title | address" a line
        return wink.output(f"history-menu {which}", "history.txt").replace(web, "").replace(other, "~").splitlines()

    def go(command, title):
        wink.run(command)
        return wink.wait(f"({command}: {title})", loaded(title))

    def mine(state):  # the index of this section's window, by a tab it has
        blocks = ("\n" + state).split("\nbrowser window:")[1:]
        return next((i for i, block in enumerate(blocks) if " title=Page h" in block), None)

    def visits():  # the browsing history Wink keeps, by path: how often each page was visited
        try:
            with sqlite3.connect(f"file:{os.path.join(WORK, 'home', 'state', 'history.sqlite')}?mode=ro", uri=True) as db:
                rows = db.execute("SELECT url, visit_count FROM visits").fetchall()
        except sqlite3.Error:
            return {}
        return {url.replace(web, ""): n for url, n in rows if url.startswith(web + "/page/h")}

    def visited(path):  # how often the history says that page (of this site, or an address) was visited, after a moment
        time.sleep(1)
        try:
            with sqlite3.connect(f"file:{os.path.join(WORK, 'home', 'state', 'history.sqlite')}?mode=ro", uri=True) as db:
                row = db.execute("SELECT visit_count FROM visits WHERE url = ?",
                                 (path if path.startswith("http") else web + path,)).fetchone()
        except sqlite3.Error:
            return None
        return row[0] if row else 0

    def saved():
        with open(saved_at) as f:
            return f.read()

    def kept(title):  # a tab's list as session.json keeps it: its pages' paths, and the one it's on
        for saved_window in json.loads(saved())["windows"]:
            for tab in saved_window["tabs"]:
                if tab["title"] == title:
                    history = tab.get("history") or {}
                    return [page["url"].replace(web, "").replace(other, "~") for page in history.get("pages", [])], history.get("index")
        return None

    def open_from(title, site=web):  # a page that opens a window of its own, on its site: the two share a process
        wink.output("cdp Runtime.evaluate " + json.dumps({"expression": f"window.open('{site}/page/{title}'); 1",
                                                          "userGesture": True}), "cdp.txt")
        return wink.wait(f"(the window it opened: {title})", loaded(f"Page {title}"))

    before = count(wink.state())
    wink.run(f"new-window {web}/page/h1")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and loaded("Page h1")(s))
    for name in ("h2", "h3", "h4"):
        go(f"navigate {web}/page/{name}", f"Page {name}")
    go("back", "Page h3")
    go("back", "Page h2")
    # Another tab, left behind the first: a name and password in one of its pages' addresses, and a page a form sent.
    go(f"open {web}/page/k1", "Page k1")
    go(f"navigate http://wink:hunter2@127.0.0.1:{web.rsplit(':', 1)[1]}/page/k2", "Page k2")
    go(f"navigate {web}/page/k3", "Page k3")
    sent = len(Site.forms)
    check("(a form sent)", wink.evaluate("document.body.insertAdjacentHTML('beforeend', '<form method=post action=/form/kept>"
                                         "<input name=q value=kept></form>'); document.forms[0].submit(); 1") == "ok 1")
    wink.wait("(the page it led to)", loaded(f"Sent {sent + 1}"))
    go(f"navigate {web}/page/k4", "Page k4")
    # And one with a page on a site that has no HTTPS, and whose HTTPS port answers nothing.
    go(f"open {web}/page/m1", "Page m1")
    wink.run(f"navigate http://{SILENT_HOST}/page/m2")
    wink.wait("(a page loaded as written, after its HTTPS said nothing)", loaded("Page m2"), timeout=12)
    go(f"navigate {web}/page/m3", "Page m3")
    go("back", "Page m2")
    go("back", "Page m1")
    go(f"open {web}/page/h9", "Page h9")  # and a tab with one page: no list to keep
    lone = f"http://{PLAIN_HOST}/page/h8"  # and one on a site with no HTTPS: Wink's try at it fails outright
    wink.run(f"open {lone}")
    wink.wait("(a tab with one page, loaded as written after its HTTPS failed)", loaded("Page h8"), timeout=12)
    check("(visited once)", visited(lone) == 1, visited(lone))
    go("select-title Page h2", "Page h2")
    # And a private window's pages, which are never kept.
    windows = count(wink.state())
    wink.run(f"private {web}/page/x1")
    wink.wait("(a private window)", lambda s: count(s) == windows + 1 and "front=true private=true" in s and loaded("Page x1")(s))
    go(f"navigate {web}/page/x2", "Page x2")
    first = visits()
    asked = dict(Site.hits)

    wink.relaunch()
    state = wink.wait("(Wink started again)", lambda s: mine(s) is not None, timeout=30)
    check("a private window doesn't come back", "private=true" not in state, [l for l in state.splitlines() if "private=" in l])
    wink.run(f"window {mine(state)}")
    state = wink.wait("the tab comes back on the page it was on", loaded("Page h2"), timeout=20)
    check("with pages behind and ahead of it", " back=true forward=true " in front(state), front(state))
    check("and only that page loaded", all(Site.hits.get(f"/page/{n}", 0) == asked.get(f"/page/{n}", 0) for n in ("h1", "h3", "h4"))
          and Site.hits.get("/page/h2", 0) == asked.get("/page/h2", 0) + 1,
          {n: Site.hits.get(f"/page/{n}", 0) - asked.get(f"/page/{n}", 0) for n in ("h1", "h2", "h3", "h4")})
    check("holding Back lists the page behind it by name", listed("back") == ["Page h1 | /page/h1"], listed("back"))
    check("and Forward the pages ahead", listed("forward") == ["Page h3 | /page/h3", "Page h4 | /page/h4"], listed("forward"))
    check("the other tab hasn't loaded, and keeps its list too", has("Page k4", "asleep=true", "kept=4/4")(state), tab_line(state, "Page k4"))
    state = go("back", "Page h1")
    check("Back loads the page behind", address(state) == f"{web}/page/h1" and " back=false forward=true " in front(state)
          and Site.hits.get("/page/h1", 0) == asked.get("/page/h1", 0) + 1, front(state)[-120:])
    go("forward", "Page h2")
    go("forward", "Page h3")
    state = go("forward", "Page h4")
    check("Forward goes through every page ahead, to the last", " back=true forward=false " in front(state)
          and address(state) == f"{web}/page/h4", front(state)[-120:])
    go("back", "Page h3")
    wink.run("history-pick back 1")
    state = wink.wait("picking a page further back in the list goes straight there", loaded("Page h1"))
    check("(that one: the first)", " back=false forward=true " in front(state), front(state)[-120:])
    go("select-title Page h9", "Page h9")  # (the tab with one page loads as it's shown)
    wink.run("select-title Page h8")  # (tried over HTTPS first again, a new session knowing nothing of the site)
    wink.wait("(the one on a site with no HTTPS)", loaded("Page h8"), timeout=12)
    go("select-title Page h1", "Page h1")
    time.sleep(1)
    check("none of it counts as a visit, nor the page of the tab that had one only", eventually(lambda: visits() == first),
          (first, visits()))
    check("nor Wink's second try at it, after a try at HTTPS that failed", visited(lone) == 1, visited(lone))
    check("the list kept names each page by its own address",
          eventually(lambda: kept("Page h1") == (["/page/h1", "/page/h2", "/page/h3", "/page/h4"], 0)), kept("Page h1"))
    text = saved()
    check("never by Wink's own pages that stand for them", "wink-restore" not in text, text[:300])
    check("and keeps no name or password from an address", "hunter2" not in text and "wink:" not in text,
          [line for line in text.split(",") if "hunter2" in line or "wink:" in line][:3])
    check("nor anything of a private window", "/page/x" not in text, kept("Page x2"))
    check("nor a page a form sent: its address alone would load another page", kept("Page k4") == (["/page/k1", "/page/k2", "/page/k3", "/page/k4"], 3),
          kept("Page k4"))
    go("select-title Page k4", "Page k4")
    check("so the other tab's list goes to the page before the form", listed("back") == ["Page k3 | /page/k3", "Page k2 | /page/k2", "Page k1 | /page/k1"],
          listed("back"))
    # A page the tab had as plain http loads so again, without a try at HTTPS first: one that said nothing would have
    # loaded it after the page standing for it, cutting off the pages ahead.
    go("select-title Page m1", "Page m1")
    knocks, began = len(DOOR.callers), time.time()
    state = go("forward", "Page m2")
    check("a page that was plain http comes back as it was, at once", time.time() - began < 2.5 and len(DOOR.callers) == knocks
          and address(state) == f"http://{SILENT_HOST}/page/m2", (time.time() - began, len(DOOR.callers) - knocks, address(state)))
    check("with the pages ahead of it still there", " back=true forward=true " in front(state) and listed("forward") == ["Page m3 | /page/m3"],
          (front(state)[-160:], listed("forward")))
    state = go("back", "Page m1")
    check("and Back from it goes to the page before", address(state) == f"{web}/page/m1" and " back=false forward=true " in front(state),
          front(state)[-160:])

    # A web page can't show one of Wink's own: no link or script of a page goes there.
    go("select-title Page h1", "Page h1")
    wink.evaluate("location.href = 'wink-restore://session/go?url=' + encodeURIComponent('" + web + "/page/fake') + '&title=Fake'; 1")
    wink.evaluate("const a = document.createElement('a'); a.href = 'wink-restore://session/build'; document.body.append(a); a.click(); 1")
    time.sleep(1)
    state = wink.state()
    check("a web page can't go to one of the pages of Wink's own that stand for others", active(state) == "Page h1"
          and Site.hits.get("/page/fake", 0) == 0 and address(state) == f"{web}/page/h1", front(state)[-120:])

    # A closed tab reopened, and a duplicate.
    go(f"open {web}/page/r1", "Page r1")
    go(f"navigate {web}/page/r2", "Page r2")
    go(f"navigate {web}/page/r3", "Page r3")
    go("back", "Page r2")
    wink.run("close")
    wink.wait("(closed)", lambda s: "Page r2" not in titles(s))
    state = go("reopen", "Page r2")
    check("a closed tab comes back with its list", " back=true forward=true " in front(state)
          and listed("back") == ["Page r1 | /page/r1"] and listed("forward") == ["Page r3 | /page/r3"], (front(state)[-160:], listed("back"), listed("forward")))
    go("back", "Page r1")
    wink.run("tab-menu Page r1 | Duplicate")
    state = wink.wait("(its duplicate)", lambda s: titles(s).count("Page r1") == 2 and "loading=false" in front(s))
    check("a duplicate has the same list", " back=false forward=true " in front(state)
          and listed("forward") == ["Page r2 | /page/r2", "Page r3 | /page/r3"], (front(state)[-160:], listed("forward")))
    go("forward", "Page r2")
    go(f"open {web}/page/r9", "Page r9")  # a tab with one page only
    wink.run("close")
    wink.wait("(closed too)", lambda s: "Page r9" not in titles(s))
    go("reopen", "Page r9")
    wink.run("tab-menu Page r9 | Duplicate")
    wink.wait("(its duplicate)", lambda s: titles(s).count("Page r9") == 2 and "loading=false" in front(s))
    check("a tab with one page, reopened or duplicated, is no new visit either (as with a list)", visited("/page/r9") == 1,
          visited("/page/r9"))

    # Put to sleep without its page (its process holds another tab's page too, so it isn't ended): the list is kept.
    go(f"open {web}/page/s1", "Page s1")
    go(f"navigate {web}/page/s2", "Page s2")
    open_from("s-child")
    wink.run("sleep-now Page s2")
    state = wink.wait("a tab put to sleep without its page", has("Page s2", "asleep=true", "kept=2/2"))
    check("(its page is gone, not only its process)", "tab Page s2 browser=-1 " in wink.output("processes", "processes.txt"),
          wink.output("processes", "processes.txt")[:300])
    go("select-title Page s2", "Page s2")
    state = go("back", "Page s1")
    check("comes back with its list", " back=false forward=true " in front(state), front(state)[-120:])
    go(f"open {web}/page/s9", "Page s9")  # and one with one page
    open_from("s9-child")
    wink.run("sleep-now Page s9")
    wink.wait("(a tab with one page put to sleep without it)", has("Page s9", "asleep=true"))
    check("(its page gone too)", "tab Page s9 browser=-1 " in wink.output("processes", "processes.txt"),
          wink.output("processes", "processes.txt")[:300])
    go("select-title Page s9", "Page s9")
    check("woken, its page is no new visit", visited("/page/s9") == 1, visited("/page/s9"))

    # Clear Browsing Data for a time: the pages visited in it leave every list, but each tab's own page.
    go(f"open {web}/page/v1", "Page v1")
    go(f"navigate {web}/page/v2", "Page v2")
    go("back", "Page v1")
    go(f"open {web}/page/w1", "Page w1")
    go(f"open {web}/page/u1", "Page u1")
    time.sleep(1.2)
    start = time.time()
    time.sleep(0.3)
    go("select-title Page w1", "Page w1")
    go(f"navigate {web}/page/w2", "Page w2")
    go("back", "Page w1")
    go("select-title Page u1", "Page u1")
    go(f"navigate {web}/page/u2", "Page u2")
    go(f"navigate {web}/page/u3", "Page u3")
    go("back", "Page u2")
    open_from("u-child")
    wink.run("sleep-now Page u2")
    wink.wait("(a tab asleep without its page, its list kept)", has("Page u2", "asleep=true", "kept=2/3"))
    wink.run(f"clear-data since {start}")
    state = wink.wait("a tab's list kept for it loses the pages visited in that time", has("Page u2", "kept=2/2", "forward=false"))
    check("a tab whose pages are all from before keeps its list", has("Page v1", "back=false", "forward=true", "kept=1/2")(state),
          tab_line(state, "Page v1"))
    state = wink.wait("an open tab with a page from then behind or ahead loses its list but its own page (the engine "
                      "takes out no single page)", has("Page w1", "back=false", "forward=false", "kept=-"))
    go("select-title Page u2", "Page u2")
    check("the tab put to sleep comes back with what's left", listed("back") == ["Page u1 | /page/u1"]
          and listed("forward") == ["(empty)"], (listed("back"), listed("forward")))

    # Forget This Site: that site's pages leave every list.
    go(f"open {other}/page/g1", "Page g1")
    go(f"navigate {other}/page/g2", "Page g2")
    go(f"open {web}/page/f1", "Page f1")
    go(f"navigate {other}/page/f2", "Page f2")
    go(f"open {other}/page/y1", "Page y1")
    go(f"navigate {web}/page/y2", "Page y2")
    go(f"navigate {other}/page/y3", "Page y3")
    open_from("y-child", other)
    wink.run("sleep-now Page y3")
    wink.wait("(another tab asleep without its page)", has("Page y3", "asleep=true", "kept=3/3"))
    go(f"open {web}/page/z1", "Page z1")
    wink.run("forget-site")
    state = wink.wait("a list kept loses the pages of the site forgotten", has("Page y3", "kept=2/2"))
    check("a tab with none of them keeps its list", has("Page g2", "back=true", "kept=2/2")(state), tab_line(state, "Page g2"))
    state = wink.wait("an open tab with one loses its list", has("Page f2", "back=false", "kept=-"))
    go("select-title Page y3", "Page y3")
    check("(what's left of the other)", listed("back") == ["Page y1 | ~/page/y1"], listed("back"))

    # Clear Browsing Data, all of it: every list goes, open or kept, and from the session kept for the next launch.
    wink.run("sleep-now Page g2")
    wink.wait("(another tab asleep, its list kept)", has("Page g2", "asleep=true", "kept=2/2"))
    wink.run("clear-data all")
    state = wink.wait("clearing all of it leaves no tab a page behind or ahead",
                      lambda s: all(" back=false forward=false kept=- " in line for line in lines(window(s), "tab ")))
    check("nor the session kept for the next launch", eventually(lambda: '"pages"' not in saved()), saved()[:300])

    wink.run(f"window {mine(wink.state())}", "close-window")
    wink.wait("(this section's window closed)", lambda s: mine(s) is None)


@section
def scroll_kept(wink, web, secure):
    """A tab keeps where its page was scrolled to, as in Safari and Chrome, where it used to come back at the top: after
    Wink quits and starts again, in a closed tab or window reopened, in a duplicate. The page goes back there once it
    has loaded. Where a page is is read as the tab is left, a moment after a scroll, a key or a click on it, and as
    Wink quits; a page at its top keeps nothing, and a tab gone on to another page nothing of the one before."""
    saved_at = os.path.join(WORK, "home", "state", "session.json")

    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def mine(state):  # the index of this section's window, by a tab it has
        blocks = ("\n" + state).split("\nbrowser window:")[1:]
        return next((i for i, block in enumerate(blocks) if " title=Long sa " in block or " title=Long sd " in block), None)

    def at(y, timeout=10):  # the page in front comes to be scrolled there
        return eventually(lambda: wink.evaluate("scrollY") == f"ok {y}", timeout=timeout)

    def kept():  # where session.json has this section's tabs scrolled to, by title (None: at the top)
        try:
            with open(saved_at) as f:
                saved = json.load(f)["windows"]
        except (OSError, ValueError, KeyError):
            return {}
        return {tab["title"]: (tab.get("scroll") or {}).get("y") for w in saved for tab in w["tabs"]
                if tab["title"].startswith("Long s")}

    def copies(state, title):
        return sum(1 for line in lines(window(state), "tab ") if f" title={title} owner=" in line)

    def click_page():  # a click on the page, on nothing: the long page's empty middle
        frame = (lines(window(wink.state()), "root=") or [""])[0].split("content={{")[1].split("}")[0].split(", ")
        wink.run(f"click {int(float(frame[0])) + 300} {int(float(frame[1])) + 300}")

    before = count(wink.state())
    wink.run(f"new-window {web}/long/sa")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and loaded("Long sa")(s))
    wink.evaluate("scrollTo(0, 1500); 1")
    wink.run(f"open {web}/long/sb")
    wink.wait("(another tab)", loaded("Long sb"))
    check("a tab left notes where its page was", eventually(lambda: kept().get("Long sa") == 1500), kept())
    wink.evaluate("scrollTo(0, 2500); 1")
    wink.run(f"open {web}/long/sc")
    wink.wait("(and one left at its top)", loaded("Long sc"))
    wink.run("select-title Long sa")
    wink.wait("(the first in front again)", loaded("Long sa"))
    check("(every tab left, noted)", eventually(lambda: kept().get("Long sb") == 2500), kept())
    check("a page at its top keeps nothing", "Long sc" in kept() and kept()["Long sc"] is None, kept())
    check("(the tab in front, as it was)", wink.evaluate("scrollY") == "ok 1500", wink.evaluate("scrollY"))
    # Scrolled once more, by the page itself: nothing reads it now but the quit.
    wink.evaluate("scrollTo(0, 1800); 1")
    time.sleep(1.5)
    check("(nothing has read that yet)", kept().get("Long sa") == 1500, kept())
    asked = dict(Site.hits)

    wink.relaunch()
    state = wink.wait("(Wink started again)", lambda s: mine(s) is not None, timeout=30)
    wink.run(f"window {mine(state)}")
    wink.wait("(the tab in front, loaded again)", loaded("Long sa"), timeout=20)
    check("a tab comes back scrolled where its page was as Wink quit", at(1800), wink.evaluate("scrollY"))
    check("(read as Wink quit)", kept().get("Long sa") == 1800, kept())
    check("(only that page loaded)", all(Site.hits.get(f"/long/{n}", 0) == asked.get(f"/long/{n}", 0) for n in ("sb", "sc"))
          and Site.hits.get("/long/sa", 0) == asked.get("/long/sa", 0) + 1,
          {n: Site.hits.get(f"/long/{n}", 0) - asked.get(f"/long/{n}", 0) for n in ("sa", "sb", "sc")})
    wink.run("select-title Long sb")
    wink.wait("(another tab, loaded as it's shown)", loaded("Long sb"))
    check("so does every other tab, once it's shown", at(2500), wink.evaluate("scrollY"))
    wink.run("select-title Long sc")
    wink.wait("(the one left at its top)", loaded("Long sc"))
    time.sleep(1.5)
    check("and a page left at its top stays there", wink.evaluate("scrollY") == "ok 0", wink.evaluate("scrollY"))

    # A click on the page (as a scroll or a key would) has where it is read a moment later.
    wink.run("select-title Long sb")
    wink.wait("(that tab in front)", loaded("Long sb"))
    wink.evaluate("scrollTo(0, 3000); 1")
    time.sleep(1.5)
    check("(nothing has read it yet)", kept().get("Long sb") == 2500, kept())
    click_page()
    check("a click on the page has where it is read, a moment later", eventually(lambda: kept().get("Long sb") == 3000), kept())
    wink.run("close")
    wink.wait("(the tab closed)", lambda s: copies(s, "Long sb") == 0)
    wink.run("reopen")
    wink.wait("(and reopened)", loaded("Long sb"))
    check("a closed tab reopened comes back where its page was", at(3000), wink.evaluate("scrollY"))

    wink.evaluate("scrollTo(0, 1200); 1")
    wink.run("tab-menu Long sb | Duplicate")
    wink.wait("(a duplicate)", lambda s: copies(s, "Long sb") == 2 and loaded("Long sb")(s))
    check("a duplicate opens where its tab is", at(1200), wink.evaluate("scrollY"))

    wink.run("select-title Long sa")
    wink.wait("(the first tab)", loaded("Long sa"))
    wink.evaluate("scrollTo(0, 900); 1")
    click_page()
    check("(read)", eventually(lambda: kept().get("Long sa") == 900), kept())
    windows = count(wink.state())
    wink.run("close-window")
    wink.wait("(the window closed)", lambda s: count(s) == windows - 1)
    wink.run("reopen")
    state = wink.wait("(and reopened)", lambda s: count(s) == windows and mine(s) is not None)
    wink.run(f"window {mine(state)}")
    wink.wait("(its tab in front)", loaded("Long sa"))
    check("a closed window reopened has its tab where its page was", at(900), wink.evaluate("scrollY"))

    wink.run(f"navigate {web}/long/sd")
    wink.wait("(the tab gone on to another page)", loaded("Long sd"))
    check("a tab gone on to another page keeps nothing of the one before",
          eventually(lambda: "Long sd" in kept() and kept()["Long sd"] is None), kept())
    wink.run(f"window {mine(wink.state())}", "close-window")
    wink.wait("(this section's window closed)", lambda s: mine(s) is None)


@section
def memory_pressure(wink, web, secure):
    """When the Mac runs short of memory, tabs behind go to sleep sooner, as Chrome and Safari free theirs then: at
    macOS's warning, those idle five minutes; at critical, those idle a minute, at once and while it lasts. In Low
    Power Mode, as at the warning: those idle five minutes. The tabs that never sleep still don't (one with something
    typed in it, the tab in front), and nothing sleeps when the setting says Never."""
    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def tab_line(state, title):
        found = [line for line in lines(window(state), "tab ") if f" title={title} owner=" in line]
        return found[-1] if found else ""

    def asleep(*titles):
        return lambda s: all(" asleep=true " in tab_line(s, title) for title in titles)

    def awake(state, *titles):
        return all(" asleep=false " in tab_line(state, title) for title in titles)

    def sleeper(state):
        return (lines(state, "sleeper ") or [""])[0]

    state = wink.state()
    check("(no pressure, and the setting as it comes: half an hour)", sleeper(state) == "sleeper pressure=normal minutes=30 low-power=false",
          sleeper(state))
    before = count(state)
    wink.run(f"new-window {web}/page/mp1")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and loaded("Page mp1")(s))
    for name in ("mp2", "mp3", "mp4"):
        wink.run(f"open {web}/page/{name}")
        wink.wait(f"(Page {name})", loaded(f"Page {name}"))
    wink.run(f"open {web}/long/mp5")
    wink.wait("(a page with a field)", loaded("Long mp5"))
    check("(something typed in it)", wink.evaluate("document.querySelector('#note').value = 'half a thought'; 1") == "ok 1")
    wink.run(f"open {web}/page/mp6")
    wink.wait("(the tab in front)", loaded("Page mp6"))
    try:
        # Last used ten, three and two minutes ago; the field's tab two; Page mp4 just now.
        wink.run("tab-idle 10 Page mp1", "tab-idle 3 Page mp2", "tab-idle 2 Page mp3", "tab-idle 2 Long mp5")
        wink.run("sleep-sweep timed")
        time.sleep(1.5)
        state = wink.state()
        check("without pressure, a tab idle ten minutes stays awake (the setting: half an hour)",
              awake(state, "Page mp1", "Page mp2", "Page mp3", "Page mp4", "Long mp5"), tab_line(state, "Page mp1"))

        wink.run("memory-pressure warning")
        state = wink.wait("at macOS's warning, a tab idle five minutes or more goes to sleep at once", asleep("Page mp1"))
        check("(the sleeper says so)", sleeper(state) == "sleeper pressure=warning minutes=30 low-power=false", sleeper(state))
        time.sleep(1.5)
        state = wink.state()
        check("a tab idle less long stays awake", awake(state, "Page mp2", "Page mp3", "Page mp4", "Long mp5"),
              [tab_line(state, t) for t in ("Page mp2", "Page mp3")])

        wink.run("memory-pressure critical")
        state = wink.wait("at critical, every tab idle a minute or more goes", asleep("Page mp2", "Page mp3"))
        time.sleep(1.5)
        state = wink.state()
        check("but not the tab just left", awake(state, "Page mp4"), tab_line(state, "Page mp4"))
        check("nor one with something typed in it, which a sleep would lose: it's tried again later",
              awake(state, "Long mp5") and " postponed=true " in tab_line(state, "Long mp5"), tab_line(state, "Long mp5"))
        check("nor the tab in front", awake(state, "Page mp6"), tab_line(state, "Page mp6"))

        # While it lasts, the minute's sweep goes by it: a tab left now sleeps once it's been idle a minute.
        wink.run("tab-idle 2 Page mp4", "sleep-sweep timed")
        wink.wait("while it lasts, so does any tab once it has been idle a minute", asleep("Page mp4"))
        wink.run("select-title Long mp5")
        wink.wait("(the tab with the field)", loaded("Long mp5"))
        check("whose words are still there", wink.evaluate("document.querySelector('#note').value") == "ok half a thought",
              wink.evaluate("document.querySelector('#note').value"))
        wink.run("select-title Page mp1")
        wink.wait("a tab put to sleep comes back when it's chosen", loaded("Page mp1"))

        wink.run("memory-pressure normal")
        wink.run("select-title Page mp6")
        wink.wait("(the last tab in front again)", loaded("Page mp6"))
        wink.run("tab-idle 10 Page mp1", "sleep-sweep timed")
        time.sleep(1.5)
        state = wink.state()
        check("once it's over, the setting rules again", awake(state, "Page mp1")
              and sleeper(state) == "sleeper pressure=normal minutes=30 low-power=false", (tab_line(state, "Page mp1"), sleeper(state)))

        # Low Power Mode, as at the warning: a tab idle five minutes goes to sleep at once; one idle three stays awake.
        wink.run("select-title Page mp2")
        wink.wait("(a tab put to sleep earlier, awake again)", loaded("Page mp2"))
        wink.run("select-title Page mp6")
        wink.wait("(the last tab in front, once more)", loaded("Page mp6"))
        wink.run("tab-idle 3 Page mp2", "low-power on")
        state = wink.wait("in Low Power Mode, a tab idle five minutes or more goes to sleep at once", asleep("Page mp1"))
        check("(the sleeper says so)", sleeper(state) == "sleeper pressure=normal minutes=30 low-power=true", sleeper(state))
        time.sleep(1.5)
        state = wink.state()
        check("a tab idle three minutes stays awake", awake(state, "Page mp2"), tab_line(state, "Page mp2"))
        wink.run("low-power off", "select-title Page mp1")
        wink.wait("(it comes back when chosen)", loaded("Page mp1"))
        wink.run("select-title Page mp6")
        wink.wait("(the last tab in front, again)", loaded("Page mp6"))
        wink.run("tab-idle 10 Page mp1", "sleep-sweep timed")
        time.sleep(1.5)
        state = wink.state()
        check("out of Low Power Mode, the setting rules again", awake(state, "Page mp1")
              and sleeper(state) == "sleeper pressure=normal minutes=30 low-power=false", (tab_line(state, "Page mp1"), sleeper(state)))

        wink.run("sleep-setting 0", "memory-pressure critical", "low-power on")
        time.sleep(2)
        state = wink.state()
        check("Never means never, however short of memory or power", awake(state, "Page mp1"), tab_line(state, "Page mp1"))
    finally:
        wink.run("memory-pressure normal", "low-power off", "sleep-setting 30")
    wink.run(f"window {before}", "close-window")
    wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before)


@section
def arrow_keys(wink, web, secure):
    """⌘← and ⌘→ go Back and Forward, as ⌘[ and ⌘] do, as in Safari and Chrome, unless something is being typed: the
    page has them first, so a page that keeps them keeps them (and a field in it, which moves its caret with them), and
    a text field of Wink's own (the address bar) keeps them for its caret too. (A hidden test copy's page fields take
    no key presses as edits: the field's own part is Chromium's, and needs the real window.)"""
    def count(state):
        return state.count("browser window:")

    def press(keys):
        return wink.output("key " + keys, "key.txt")

    def address(state):
        return (lines(window(state), "address editing=") or [""])[0]

    def at(path, title=None):
        return lambda s: ("loading=false" in front(s) and front(s).rsplit(" ", 1)[1] == web + path
                          and (title is None or active(s) == title))

    def settle(label, path, title=None):  # loaded, and its page's view in place of the one before it
        state = wink.wait(label, at(path, title))
        time.sleep(0.5)
        wink.run("focus-page")
        return state

    def seen():
        answer = wink.evaluate("JSON.stringify(window.keys || null)")
        return json.loads(answer[3:]) if answer.startswith("ok ") else answer

    def item(name):  # what Wink makes of that hidden item now: "valid=true|false"
        answer = wink.output(f"menu-target History | {name}", "target.txt")
        return next((word for word in answer.split() if word.startswith("valid=")), answer)

    before = count(wink.state())
    wink.run(f"new-window {web}/page/arrow1")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and at("/page/arrow1")(s))
    # (Commands go to a new window already. No "window" command before the presses: in a hidden copy it leaves
    # Chromium taking the page for hidden a moment later, and Chromium drops the keys a hidden page didn't use,
    # so a ⌘← the page let through would never reach the menu.)
    wink.run(f"navigate {web}/keys-through")
    settle("(a page that lets key presses through)", "/keys-through", "Keys 0")
    check("(⌘← is there to press)", item("Back by Arrow Key") == "valid=true" and item("Forward by Arrow Key") == "valid=false",
          (item("Back by Arrow Key"), item("Forward by Arrow Key")))
    press("left cmd")
    settle("⌘← goes back, once the page has let it through", "/page/arrow1")
    press("right cmd")
    settle("and ⌘→ forward", "/keys-through")
    check("(the page saw ⌘← first)", seen() == ["MArrowLeft"], seen())
    reply = press("right cmd")
    time.sleep(1)
    check("with nothing ahead, ⌘→ does nothing", at("/keys-through")(wink.state()) and seen() == ["MArrowLeft", "MArrowRight"],
          (reply, front(wink.state())[-80:], seen()))

    wink.run(f"navigate {web}/keys")
    settle("(a page that keeps every key press)", "/keys", "Keys 0")
    reply = press("left cmd")
    wink.wait("(the page has it)", lambda s: active(s) == "Keys 1")
    time.sleep(1)
    check("a page that keeps ⌘← for itself keeps it", at("/keys")(wink.state()) and seen() == ["MArrowLeft"],
          (reply, front(wink.state())[-80:], seen()))

    wink.run("address")
    wink.wait("(the address bar being edited)", lambda s: "address editing=true" in address(s))
    check("in the address bar, ⌘← and ⌘→ are the text's", item("Back by Arrow Key") == "valid=false"
          and item("Forward by Arrow Key") == "valid=false", (item("Back by Arrow Key"), address(wink.state())))
    reply = press("left cmd")
    time.sleep(1)
    state = wink.state()
    check("so a press there goes to the address, and the tab stays where it is",
          " menu=false " in reply and at("/keys")(state) and "address editing=true" in address(state),
          (reply, front(state)[-80:], address(state)))
    wink.run("address-key escape", "focus-page")
    check("(and are Back's and Forward's again once it's left)", eventually(lambda: item("Back by Arrow Key") == "valid=true"),
          item("Back by Arrow Key"))
    wink.run(f"window {before}", "close-window")
    wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before)


@section
def reduce_motion(wink, web, secure):
    """With the Mac's Reduce Motion on, Wink's own movement holds still, as Apple's apps do: the light around an agent's
    tab neither turns nor breathes, the agent's eye doesn't blink, it is put down where it acts instead of gliding there,
    and its click, outline, reading and screenshot only fade. The light follows the setting at once, both ways. (A test
    never changes the Mac's setting: the driver stands in for it.)"""
    def count(state):
        return state.count("browser window:")

    def motion(state):
        return (lines(window(state), "motion reduced=") or [""])[0]

    def effects(state):
        line = motion(state)
        drawn = line.split(" effects=[", 1)[1].split("]", 1)[0] if " effects=[" in line else ""
        return [name for name in drawn.split(",") if name]

    def light(state):  # the light inside the page: "lit=… spin=… breath=…"
        line = motion(state)
        return line.split(" aurora ", 1)[1].split(" around ", 1)[0] if " aurora " in line else line

    before = count(wink.state())
    wink.run(f"new-window {web}/page/still1")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and active(s) == "Page still1")
    wink.run("reduce-motion off")
    check("(Reduce Motion off)", " reduced=false " in motion(wink.state()), motion(wink.state()))

    def run_agent(bridge, rpc):
        try:
            def tool(name, **arguments):
                asking, answer = rpc("tools/call", {"name": name, "arguments": arguments})
                asking.join(60)
                return agent_said(answer)

            asking, answer = rpc("tools/call", {"name": "tab_open", "arguments": {"url": f"{web}/page/still2", "focus": True}})
            wink.wait("(the agent's first move asks the user to let it in)", lambda s: "wants to use Wink" in s)
            wink.run("accept")  # (Allow, this once)
            asking.join(60)
            tab = re.search(r"tab_id: (\S+)", agent_said(answer))
            check("(the agent has a tab, in front)", tab is not None, agent_said(answer))
            if not tab:
                return
            tab = tab.group(1)
            wink.wait("(its page)", lambda s: active(s) == "Page still2" and "loading=false" in front(s))

            wink.run("motion-clear")
            tool("read_page", tab_id=tab)
            state = wink.wait("an agent at work lights the page's edge, the light turning and breathing",
                              lambda s: light(s) == "lit=true spin=true breath=true")
            check("reading, a band of light sweeps the page", "sweep" in effects(state), motion(state))
            wink.run("motion-clear")
            said = tool("click", tab_id=tab, selector="#next")
            state = wink.state()
            check("(the click done)", active(state) == "Page next" or "next" in said, said)
            drawn = effects(state)
            check("clicking, the eye glides to the link, blinks, and a ripple grows where it clicks",
                  all(name in drawn for name in ("glide", "blink", "wink", "ripple-grow", "outline-grow")), drawn)

            wink.run("reduce-motion on")
            state = wink.wait("Reduce Motion on: the light stops where it is, still on", lambda s: light(s) == "lit=true spin=false breath=false")
            wink.run("motion-clear")
            said = tool("click", tab_id=tab, selector="#next")
            state = wink.state()
            drawn = effects(state)
            check("the eye is put down at the link instead of gliding, and the click only fades",
                  "place" in drawn and "ripple" in drawn and "outline" in drawn, drawn)
            check("nothing glides, pops, blinks, winks or grows",
                  not any(name in drawn for name in ("glide", "pop", "blink", "wink", "ripple-grow", "outline-grow")), drawn)
            check("(the eye isn't blinking)", " eye blinking=false " in motion(state), motion(state))
            wink.run("motion-clear")
            tool("read_page", tab_id=tab)
            tool("screenshot", tab_id=tab)
            drawn = effects(wink.state())
            check("reading, the light fades in and out mid-page instead of sweeping it", "wash" in drawn and "sweep" not in drawn, drawn)
            check("a screenshot's corners only fade", "shutter" in drawn and "shutter-close" not in drawn, drawn)
            check("(and the light stays still through all of it)", light(wink.state()) == "lit=true spin=false breath=false",
                  motion(wink.state()))
            wink.run("reduce-motion off")
            wink.wait("Reduce Motion off again: the light turns and breathes again at once",
                      lambda s: light(s) == "lit=true spin=true breath=true")
        finally:
            bridge.kill()
            bridge.wait()

    found = agent_bridge("reduce-motion")
    try:
        if found:
            run_agent(*found)
    finally:
        wink.run("reduce-motion system")
        wink.run(f"window {before}", "close-window")
        wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before)


@section
def site_info(wink, web, secure):
    """The lock at the start of the address shows the site's information, as in Safari and Chrome: whether the
    connection is encrypted, whom the site's certificate was issued to and by, and the certificate itself."""
    shape = re.compile(r"site info target=(?P<target>-|\d+,\d+ width=\d+) shown=(?P<shown>\w+) kind=(?P<kind>\S+) "
                       r"to=(?P<to>.*?) by=(?P<by>.*?) until=(?P<until>\S+) chain=(?P<chain>\d+) "
                       r"certificate=(?P<certificate>.*?) problem=(?P<problem>.*)$")

    def info(state):
        found = lines(window(state), "site info target=")
        match = shape.search(found[0]) if found else None
        return match.groupdict() if match else {}

    def spot(state):
        target = info(state).get("target", "-")
        return None if target == "-" else [int(v) for v in target.split(" ")[0].split(",")]

    def width(state):
        return int(info(state)["target"].split("width=")[1])

    def count(state):
        return state.count("browser window:")

    def editing(state):
        return "address editing=true" in address(state)

    def visit(url, label, test):
        wink.run(f"navigate {url}")
        return wink.wait(label, lambda s: test(s) and "loading=false" in front(s), timeout=20)

    def press_lock(label):
        at = spot(wink.state())
        wink.run(f"click {at[0]} {at[1]}")
        return wink.wait(label, lambda s: info(s).get("shown") == "true", timeout=5)

    def orange(state):
        """Where orange is drawn on the lock's line near it, in the window's points: the sign and the words "Not
        secure" before a plain page's address. (left, right, how many pixels)"""
        for name in os.listdir(DEBUG):
            if name.startswith("window-") and name.endswith(".png"):
                os.remove(os.path.join(DEBUG, name))
        wink.output("snapshot", "snapshot-done", timeout=30)
        names = sorted((name for name in os.listdir(DEBUG) if name.startswith("window-") and name.endswith(".png")),
                       key=lambda name: int(name[7:-4]))
        with open(os.path.join(DEBUG, names[-1]), "rb") as f:
            rows = pixels(f.read())
        size = re.search(r"frame=\{\{[-\d.]+, [-\d.]+\}, \{([\d.]+), [\d.]+\}\}", window(state).splitlines()[0])
        scale = len(rows[0]) / float(size.group(1))
        x, y = spot(state)
        near = range(max(0, int((x - 150) * scale)), min(len(rows[0]), int((x + 150) * scale)))
        found = [i for row in rows[int((y - 8) * scale):int((y + 8) * scale)] for i in near
                 if row[i][0] > 200 and 90 < row[i][1] < 190 and row[i][2] < 90]
        return (min(found) / scale, max(found) / scale, len(found)) if found else (0, 0, 0)

    before = count(wink.state())
    wink.run(f"new-window http://{PLAIN_HOST}/page/one")
    wink.wait("(a window of this section's own, on a plain page)",
              lambda s: count(s) == before + 1 and active(s) == "Page one" and "loading=false" in front(s))
    try:
        # Wherever the tabs are: a click on the lock shows the information (and never edits), a second puts it
        # away, and a click on the rest of the address edits it, as ever.
        for placement in ("left", "top"):
            wink.run(f"tabs {placement}")
            wink.wait(f"(the tabs {placement})", lambda s: f" tabs={placement}" in s and spot(s) is not None)
            time.sleep(0.3)  # (laid out)
            state = wink.state()
            (left, right, seen), (x, _), wide = orange(state), spot(state), width(state)
            check(f"({placement}) the lock's target lies over the sign and the words \"Not secure\" as drawn",
                  seen >= 30 and x - wide / 2 - 1 <= left and right <= x + wide / 2 + 1, (left, right, seen, x, wide))
            state = press_lock(f"({placement}) a click on the lock shows the site's information")
            check(f"({placement}) ...and doesn't edit the address", not editing(state), address(state))
            at, wide = spot(state), width(state)
            wink.run(f"click {at[0]} {at[1]}")
            wink.wait(f"({placement}) a second click puts it away", lambda s: info(s).get("shown") == "false", timeout=5)
            wink.run(f"click {at[0] + wide // 2 + 30} {at[1]}")
            state = wink.wait(f"({placement}) a click on the rest of the address edits it, as ever", editing, timeout=5)
            check(f"({placement}) ...and while it's edited, the lock is out of the way", spot(state) is None, info(state))
            wink.run("address-key escape")
            wink.wait("(editing over)", lambda s: not editing(s) and spot(s) is not None)
        wink.run("tabs left")
        wink.wait("(the tabs at the side again)", lambda s: " tabs=left" in s and spot(s) is not None)

        site = info(wink.state())
        check("a plain page: not secure, and no certificate", (site["kind"], site["to"], site["chain"]) == ("plain", "-", "0"),
              site)
        check("...the lock's target takes in the words \"Not secure\" too", width(wink.state()) > 60, site)
        listed = wink.output("ax", "ax.txt").splitlines()
        check("VoiceOver finds the lock: a button named Site Information that says the site's standing",
              any(line.startswith('button "Site Information" value="Not secure"') for line in listed),
              [line for line in listed if "Site" in line])
        answer = wink.output("ax-do Site Information | press", "axdo.txt")
        wink.wait("...and VoiceOver's press shows the information",
                  lambda s: answer == "done=true" and info(s).get("shown") == "true", timeout=5)
        wink.run("site-info close")
        wink.wait("(put away)", lambda s: info(s).get("shown") == "false")
        drawn = os.path.join(DEBUG, "site-info.png")
        if os.path.exists(drawn):
            os.remove(drawn)
        wink.run("render site-info")
        check("the information draws", eventually(lambda: os.path.exists(drawn) and os.path.getsize(drawn) > 2000), drawn)

        visit(f"{web}/page/two", "(a page from this Mac)", lambda s: active(s) == "Page two")
        check("a page from a server on this Mac is a local site", info(wink.state())["kind"] == "local", info(wink.state()))

        # A certificate nobody signed, made for another name: the page stopped, then passed by choice.
        problem = "was made for another site and isn't signed by an authority Wink trusts"
        state = visit(f"https://{UNSIGNED_HOST}/page/secret", "(a certificate nobody signed stops the page)",
                      lambda s: "failure=-202" in front(s))
        site = info(state)
        check("a page stopped for its certificate says so, and why", (site["kind"], site["problem"]) == ("stopped", problem),
              site)
        check("...with the certificate's names", (site["to"], site["by"], site["chain"])
              == ("Wink Test Server · Wink Tests", "Wink Test Server · Wink Tests", "1"), site)
        wink.run("certificate-visit")
        state = wink.wait("(visited anyway)", lambda s: active(s) == "Page secret" and "failure=none" in front(s))
        site = info(state)
        check("a page visited past its certificate's problem: not secure, and why",
              (site["kind"], site["problem"]) == ("passed", problem), site)
        press_lock("(its information up)")
        wink.run("site-info certificate")
        wink.wait("Show Certificate hands the certificate to the Mac's viewer, and the information gives way",
                  lambda s: info(s).get("certificate") == "1 Wink Test Server" and info(s).get("shown") == "false", timeout=5)

        # A site whose certificate checks out.
        state = visit(f"https://{TRUSTED_HOST}/page/one", "(a site with a good certificate)",
                      lambda s: active(s) == "Page one")
        site = info(state)
        check("a site with a good certificate: the connection is secure", (site["kind"], site["problem"]) == ("secure", "-"),
              site)
        check("...issued to whom, by whom, until when, and the authority's own certificate after the site's",
              site["to"] == "Wink Trusted Server · Wink Tests" and site["by"] == "Wink Test Authority · Wink Tests"
              and site["until"][:4].isdigit() and site["chain"] == "2", site)
        check("...and only the lock to click (no words)", 0 < width(state) < 30, site)
        press_lock("(its information up)")
        wink.run("site-info certificate")
        wink.wait("Show Certificate hands over the whole chain, the site's own first",
                  lambda s: info(s).get("certificate") == "2 Wink Trusted Server" and info(s).get("shown") == "false",
                  timeout=5)

        # The information is about one page: another page, or another tab in front, puts it away.
        press_lock("(up again)")
        visit(f"https://{TRUSTED_HOST}/page/two", "another page puts it away",
              lambda s: active(s) == "Page two" and info(s).get("shown") == "false")
        press_lock("(and up again)")
        wink.run(f"open {web}/page/three")
        wink.wait("another tab in front puts it away",
                  lambda s: active(s) == "Page three" and info(s).get("shown") == "false")
        # A search shows its words, and a click on them edits the search: there's no lock.
        visit("https://duckduckgo.com/?q=harbour+tides", "(a search)", lambda s: "duckduckgo.com" in front(s))
        check("a search has no lock to click", spot(wink.state()) is None, info(wink.state()))
    finally:
        wink.run("tabs left")
        wink.run(f"window {before}", "close-window")
        wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before)


@section
def image_text(wink, web, secure):
    """Copy Text from Image, a picture's right-click menu, as Live Text in Safari: the Mac reads the words in the
    picture, on the Mac (nothing is sent anywhere), and they're copied, a line of the picture a line of text."""
    def count(state):
        return state.count("browser window:")

    def notice(state):
        found = lines(window(state), "zoom chip=")
        return found[0].split(" notice=", 1)[1].split(" kept=", 1)[0] if found else "?"

    def board():
        answer = wink.output("copied", "copied.txt")
        return answer.split(" types=", 1)[0].removeprefix("text=")

    def drawn(ids):
        return wink.evaluate("[" + ",".join(f"document.getElementById('{i}')" for i in ids) + "]"
                             ".every(i => i.complete && i.naturalWidth > 0)") in ("ok 1", "ok true")

    before = count(wink.state())
    wink.run(f"new-window {web}/image-words")
    wink.wait("(a window of this section's own, its pictures drawn)",
              lambda s: count(s) == before + 1 and active(s) == "Image words" and "loading=false" in front(s)
              and drawn(["words", "glass", "ink", "plain"]))
    try:
        image = wink.output("context-menu #words", "menu.txt").splitlines()
        check("a picture's menu offers its words, after Copy Image", image[2:4] == ["Copy Image", "Copy Text from Image"], image)
        wink.run("context-menu #words | Copy Text from Image")
        state = wink.wait("the words are read and copied, and Wink says so",
                          lambda s: notice(s) == "Copied the text from the image", timeout=20)
        words = board()
        check("...a line of the picture a line of text, top to bottom",
              words.lower().split("\n") == ["harbour opens at nine", "tickets at the gate"], words)

        wink.wait("(the notice gone)", lambda s: notice(s) == "-", timeout=5)
        wink.run("context-menu #glass | Copy Text from Image")
        wink.wait("light words on a see-through picture are read too",
                  lambda s: notice(s) == "Copied the text from the image" and board().lower() == "sea view rooms", timeout=20)

        wink.wait("(the notice gone)", lambda s: notice(s) == "-", timeout=5)
        wink.run("context-menu #ink | Copy Text from Image")
        wink.wait("...and dark words on one, made for a light page",
                  lambda s: notice(s) == "Copied the text from the image" and board().lower() == "fresh fish daily", timeout=20)

        wink.wait("(the notice gone)", lambda s: notice(s) == "-", timeout=5)
        wink.run("context-menu #plain | Copy Text from Image")
        wink.wait("a picture without words: Wink says there are none", lambda s: notice(s) == "No text found in the image",
                  timeout=20)
        check("...and leaves what was copied as it was", board().lower() == "fresh fish daily", board())
    finally:
        wink.run(f"window {before}", "close-window")
        wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before)


@section
def display_options(wink, web, secure):
    """The Mac's Increase Contrast, Reduce Transparency and Differentiate Without Colour (System Settings ›
    Accessibility › Display), as Apple's apps follow them: Wink's faint lines and fills grow firm and the tab in front
    is outlined, and what Wink says by colour it also says by shape; a page is told of them, as in Safari
    (`prefers-contrast`, `prefers-reduced-transparency`). (A test never changes the Mac's settings: the driver stands
    in for them where Wink and the engine both read them.)"""
    def count(state):
        return state.count("browser window:")

    def display(state):
        return (lines(state, "display contrast=") or ["?"])[0]

    def media():
        answer = wink.evaluate("[matchMedia('(prefers-contrast: more)').matches,"
                               " matchMedia('(prefers-reduced-transparency: reduce)').matches].join(' ')")
        return answer.removeprefix("ok ")

    def picture():
        """This section's window as drawn (the newest window's picture)."""
        for name in os.listdir(DEBUG):
            if name.startswith("window-") and name.endswith(".png"):
                os.remove(os.path.join(DEBUG, name))
        wink.output("snapshot", "snapshot-done", timeout=30)
        names = sorted((name for name in os.listdir(DEBUG) if name.startswith("window-") and name.endswith(".png")),
                       key=lambda name: int(name[7:-4]))
        with open(os.path.join(DEBUG, names[-1]), "rb") as f:
            return pixels(f.read())

    def changed(a, b):
        """Where two pictures differ: the separate shapes there, largest first, as (pixels, width, height)."""
        spots = {(x, y) for y, (one, two) in enumerate(zip(a, b)) for x, (p, q) in enumerate(zip(one, two))
                 if p != q and max(abs(p[0] - q[0]), abs(p[1] - q[1]), abs(p[2] - q[2])) > 24}
        shapes = []
        while spots:
            todo, found = [spots.pop()], []
            while todo:
                x, y = todo.pop()
                found.append((x, y))
                for near in ((x + dx, y + dy) for dx in (-1, 0, 1) for dy in (-1, 0, 1)):
                    if near in spots:
                        spots.remove(near)
                        todo.append(near)
            xs, ys = [x for x, _ in found], [y for _, y in found]
            shapes.append((len(found), max(xs) - min(xs) + 1, max(ys) - min(ys) + 1))
        return sorted(shapes, reverse=True)

    def button(state):
        found = lines(window(state), "translate button=")
        return found[0].split("translate button=", 1)[1] if found else "?"

    def offer(state):
        return button(state).split(" tab=", 1)[1].split(" keeps=", 1)[0] if " tab=" in button(state) else "?"

    before = count(wink.state())
    wink.run(f"new-window {web}/page/one")
    wink.wait("(a window of this section's own)",
              lambda s: count(s) == before + 1 and active(s) == "Page one" and "loading=false" in front(s))
    try:
        wink.run("display-option contrast off", "display-option transparency off", "display-option differentiate off")
        wink.wait("(the settings off, the driver standing in for the Mac's)",
                  lambda s: display(s).startswith("display contrast=false transparency=false differentiate=false"))
        check("a page is told there's no preference", media() == "false false", media())

        for placement, where in (("left", "in the sidebar"), ("top", "on top")):
            wink.run(f"tabs {placement}")
            wink.wait(f"(the tabs {where})", lambda s: f" tabs={placement}" in s)
            time.sleep(0.5)  # (its rows laid out)
            quiet = picture()
            wink.run("display-option contrast on")
            wink.wait("(Increase Contrast on)", lambda s: display(s).startswith("display contrast=true "))
            time.sleep(0.5)  # (drawn)
            shapes = changed(quiet, picture())
            # (An edge drawn round the field and round the tab: two shapes as wide as they are. What shows on a firmer
            # fill changes too, as an icon's vibrant colour does, but in small shapes.)
            outlines = [shape for shape in shapes if shape[1] >= 200 and shape[2] >= 30]
            check(f"Increase Contrast, tabs {where}: the address field gets an edge and the tab in front an outline",
                  len(outlines) >= 2, shapes[:6])
            wink.run("display-option contrast off")
            wink.wait("(Increase Contrast off)", lambda s: display(s).startswith("display contrast=false "))
            time.sleep(0.5)
            again = changed(quiet, picture())
            check(f"...and off again, Wink looks just as it did (tabs {where})", sum(shape[0] for shape in again) < 20, again[:6])
        wink.run("tabs left")
        wink.wait("(the tabs in the sidebar again)", lambda s: " tabs=left" in s)

        wink.run("display-option contrast on")
        wink.wait("(Increase Contrast on)", lambda s: display(s).startswith("display contrast=true "))
        check("the page is told at once: prefers-contrast is more", media() == "true false", media())
        wink.run("display-option transparency on")
        wink.wait("(Reduce Transparency on)", lambda s: " transparency=true " in display(s))
        check("...and prefers-reduced-transparency is reduce", media() == "true true", media())
        wink.run(f"navigate {web}/page/two")
        wink.wait("(the next page)", lambda s: active(s) == "Page two" and "loading=false" in front(s))
        check("a page loaded while they're on is told as it loads", media() == "true true", media())
        wink.run("display-option contrast off", "display-option transparency off")
        wink.wait("(both off)", lambda s: display(s).startswith("display contrast=false transparency=false "))
        check("...and when they're off again, so is the page", media() == "false false", media())

        # Translated is said by the button's colour; with Differentiate Without Colour, by a plate behind it too.
        wink.run("translate-languages en")
        wink.run(f"navigate {web}/tr/es")
        state = wink.wait("(the page in Spanish, offered in English)", lambda s: offer(s) == "offered es>en", timeout=20)
        wink.run("display-option differentiate on")
        wink.wait("(Differentiate Without Colour on)", lambda s: " differentiate=true " in display(s))
        check("offered, the Translate button has no plate (it isn't on)", " plate=on" not in button(wink.state()),
              button(wink.state()))
        at = button(state).split(" tab=", 1)[0].split(" at=", 1)[1].split(",")
        wink.run(f"click {at[0]} {at[1]}")
        state = wink.wait("translated, with Differentiate Without Colour the button says so by a plate as well as its colour",
                          lambda s: offer(s).startswith("translated") and " plate=on" in button(s), timeout=60)
        wink.run("display-option differentiate off")
        wink.wait("...and without it, by its colour alone, as before",
                  lambda s: " differentiate=false " in display(s) and " plate=on" not in button(s))
        wink.run("display-option differentiate on")
        wink.wait("(on again: the plate again)", lambda s: " plate=on" in button(s))
        at = button(wink.state()).split(" tab=", 1)[0].split(" at=", 1)[1].split(",")
        wink.run(f"click {at[0]} {at[1]}")
        wink.wait("the page's own words back, the plate goes with the translation",
                  lambda s: offer(s).startswith("offered") and " plate=on" not in button(s), timeout=20)
    finally:
        wink.run("translate-languages system", "tabs left")
        for name in ("contrast", "transparency", "differentiate"):
            wink.run(f"display-option {name} system")
        wink.run(f"window {before}", "close-window")
        wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before)


@section
def download_place(wink, web, secure):
    """Where downloads go can be chosen, as in Safari and Chrome: another folder than Downloads (one that's gone since
    is passed over for Downloads), or asked each time, one download at a time, in a save panel on its window (a hidden
    copy shows none: the test answers in the user's place). While a download is asked about nothing of it lands under
    its name, and saying no lets it go with nothing left behind. A place chosen over an older file replaces it once
    whole, keeping the Mac's first-open check. Another try from the list goes where the first went, unasked, and an
    agent's download is never asked about."""
    megabyte = 1024 * 1024

    def place(state):
        return (lines(state, "download-place ") or [""])[0]

    def field(line, name):
        found = re.search(rf"(?:^| ){name}=(\S+)", line)
        return found.group(1) if found else ""

    def same(a, b):
        return bool(a) and os.path.realpath(a) == os.path.realpath(b)

    def listing(folder):
        return sorted(os.listdir(folder)) if os.path.isdir(folder) else []

    def hidden():
        return sorted(name for name in os.listdir(DOWNLOADS) if name.startswith("."))

    elsewhere = os.path.join(DOWNLOADS, "Elsewhere")
    chosen = os.path.join(DOWNLOADS, "Chosen")
    gone = os.path.join(DOWNLOADS, "Gone")
    before = set(os.listdir(DOWNLOADS))
    hidden_before = hidden()
    os.makedirs(elsewhere)
    os.makedirs(chosen)
    Site.release.set()  # (a held file comes whole at once)
    windows = wink.state().count("browser window:")
    wink.run(f"new-window {web}/page/where")
    wink.wait("(a window of this section's own)", lambda s: s.count("browser window:") == windows + 1
              and active(s) == "Page where" and "loading=false" in front(s))
    try:
        line = place(wink.state())
        check("downloads go to the Downloads folder, unasked, as Wink comes",
              same(field(line, "folder"), DOWNLOADS) and " chosen=- " in line and " ask=false asking=0" in line, line)
        check("(and Chromium keeps one there while it waits for its place)", same(field(line, "engine"), DOWNLOADS), line)

        wink.run(f"download-folder {elsewhere}")
        line = place(wink.state())
        check("another folder can be chosen", same(field(line, "folder"), elsewhere) and same(field(line, "engine"), elsewhere), line)
        wink.run(f"navigate {web}/held/where1.bin")
        wink.wait("a download goes there", lambda s: "complete=true" in download(s, "where1.bin"))
        check("(whole, there, and not in Downloads)", listing(elsewhere) == ["where1.bin"]
              and os.path.getsize(os.path.join(elsewhere, "where1.bin")) == 2 * megabyte
              and "where1.bin" not in os.listdir(DOWNLOADS), (listing(elsewhere), sorted(os.listdir(DOWNLOADS))))

        wink.run(f"download-folder {gone}")
        line = place(wink.state())
        check("a chosen folder that's gone since is passed over for Downloads", same(field(line, "folder"), DOWNLOADS)
              and same(field(line, "chosen"), gone), line)
        wink.run(f"navigate {web}/held/where2.bin")
        wink.wait("(the download)", lambda s: "complete=true" in download(s, "where2.bin"))
        check("where the download lands", "where2.bin" in os.listdir(DOWNLOADS) and not os.path.exists(gone),
              sorted(os.listdir(DOWNLOADS)))
        wink.run("download-folder downloads")

        wink.run("download-ask on")
        wink.run(f"navigate {web}/held/where3.bin")
        state = wink.wait("asked to, Wink asks where to save a download", lambda s: " asking=1 first=where3.bin " in place(s))
        check("(starting in the download folder)", same(field(place(state), "in"), DOWNLOADS), place(state))
        time.sleep(1)
        state = wink.state()
        check("meanwhile it isn't on the list, and nothing of it lands under its name", not download(state, "where3.bin")
              and not any(name.startswith("where3") for name in os.listdir(DOWNLOADS)),
              (download(state, "where3.bin"), sorted(os.listdir(DOWNLOADS))))
        check("(Chromium keeps what has come so far in the download folder, out of sight)",
              [name for name in hidden() if name not in hidden_before] != [], hidden())
        kept = os.path.join(chosen, "kept.bin")
        wink.run(f"download-answer {kept}")
        state = wink.wait("told where, it goes there", lambda s: "complete=true" in download(s, "kept.bin"))
        check("whole, under the name given", listing(chosen) == ["kept.bin"] and os.path.getsize(kept) == 2 * megabyte,
              listing(chosen))
        check("(and nothing is asked any more)", " asking=0" in place(state), place(state))

        wink.run(f"navigate {web}/held/where4.bin")
        wink.wait("(a download asked about)", lambda s: " asking=1 first=where4.bin " in place(s))
        wink.run(f"navigate {web}/held/where5.bin")
        wink.wait("two downloads at once are asked about one at a time", lambda s: " asking=2 first=where4.bin " in place(s))
        wink.run("download-answer cancel")
        state = wink.wait("saying no to one asks about the next", lambda s: " asking=1 first=where5.bin " in place(s))
        check("and the one said no to is let go: not on the list", not download(state, "where4.bin"), download(state, "where4.bin"))
        older = os.path.join(chosen, "older.bin")
        with open(older, "wb") as file:
            file.write(b"an older file")
        wink.run(f"download-answer {older}")
        state = wink.wait("a place chosen over an older file", lambda s: "complete=true" in download(s, "older.bin"))
        check("replaces it once whole, under its name", eventually(lambda: os.path.getsize(older) == 2 * megabyte)
              and listing(chosen) == ["kept.bin", "older.bin"], listing(chosen))
        flag = xattr(older, "com.apple.quarantine")
        check("keeping the Mac's first-open check, as every download does", flag is not None and b";Wink;" in flag, flag)

        # Another try from the list goes where the first went, without asking again.
        Site.release.clear()
        wink.run(f"navigate {web}/held/where6.bin")
        wink.wait("(asked about)", lambda s: " asking=1 first=where6.bin " in place(s))
        wink.run(f"download-answer {os.path.join(chosen, 'again.bin')}")
        wink.wait("(it starts arriving there)", lambda s: f"received={megabyte} " in download(s, "again.bin"))
        wink.run("download cancel")
        wink.wait("(stopped)", lambda s: "canceled=true" in download(s, "again.bin"))
        wink.run("download retry")
        state = wink.wait("another try from the list", lambda s: "canceled=false" in download(s, "again.bin")
                          and f"received={megabyte} " in download(s, "again.bin"))
        check("goes where the first went, unasked", " asking=0" in place(state), place(state))
        Site.release.set()
        wink.wait("(and finishes there)", lambda s: "complete=true" in download(s, "again.bin"))
        check("(whole)", eventually(lambda: listing(chosen) == ["again.bin", "kept.bin", "older.bin"])
              and os.path.getsize(os.path.join(chosen, "again.bin")) == 2 * megabyte, listing(chosen))

        # An agent's download: nobody is there to answer for it.
        found = agent_bridge("download-place")
        if found:
            bridge, rpc = found
            try:
                asking, answer = rpc("tools/call", {"name": "tab_open", "arguments": {"url": f"{web}/page/agentdl", "focus": True}})
                wink.wait("(the agent's first move asks the user to let it in)", lambda s: "wants to use Wink" in s)
                wink.run("accept")  # (Allow, this once)
                asking.join(60)
                wink.wait("(the agent's tab, in front)", lambda s: active(s) == "Page agentdl" and "loading=false" in front(s))
                wink.run(f"navigate {web}/held/agent.bin")
                state = wink.wait("an agent's download is never asked about", lambda s: "complete=true" in download(s, "agent.bin"))
                check("it goes to the download folder", " asking=0" in place(state) and "agent.bin" in os.listdir(DOWNLOADS),
                      (place(state), sorted(os.listdir(DOWNLOADS))))
            finally:
                bridge.kill()
                bridge.wait()
        check("nothing of a download is left behind in the folder", eventually(lambda: hidden() == hidden_before),
              (hidden(), hidden_before))
    finally:
        Site.release.set()
        wink.run("download-ask off", "download-folder downloads")
        wink.run(f"window {windows}", "close-window")
        wink.wait("(this section's window closed, and only it)", lambda s: s.count("browser window:") == windows)
        for name in set(os.listdir(DOWNLOADS)) - before:  # (what this section added: the folders, and its files)
            path = os.path.join(DOWNLOADS, name)
            if os.path.isdir(path):
                shutil.rmtree(path)
            else:
                os.remove(path)


@section
def smallest_text(wink, web, secure):
    """A smallest font size can be set, as in Safari and Chrome, for text too small to read. A page shows it from its
    next load (Chromium reads it as a page loads: CEF can't hand it to a page already open), and so do new tabs and
    private windows; text already bigger is left as it is, and Any size lets tiny text be tiny again."""
    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def setting(state):
        return (lines(state, "text smallest=") or [""])[0]

    def size(element):
        return wink.evaluate(f"getComputedStyle(document.getElementById('{element}')).fontSize")

    def add_text():
        return wink.evaluate("document.body.insertAdjacentHTML('beforeend', "
                             "'<p id=tiny style=\"font-size:6px\">tiny</p><p id=big style=\"font-size:20px\">big</p>'); 1")

    before = count(wink.state())
    wink.run(f"new-window {web}/page/smallest")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and loaded("Page smallest")(s))
    private = False
    try:
        check("(any size, as Wink comes)", setting(wink.state()) == "text smallest=0 engine=0", setting(wink.state()))
        check("(a page with tiny text, and some bigger)", add_text() == "ok 1")
        check("as Wink comes, a page's tiny text stays tiny", size("tiny") == "ok 6px", size("tiny"))
        wink.run("min-font 12")
        check("(set to 12)", setting(wink.state()) == "text smallest=12 engine=12", setting(wink.state()))
        wink.run("reload")
        wink.wait("(the page loads again)", loaded("Page smallest"))
        check("(its text again)", add_text() == "ok 1")
        check("set to 12, a page shows its tiny text at 12 once it loads again", size("tiny") == "ok 12px", size("tiny"))
        check("text already bigger is left as it is", size("big") == "ok 20px", size("big"))
        wink.run(f"open {web}/page/smallest3")
        wink.wait("(a new tab)", loaded("Page smallest3"))
        check("(tiny text there too)", add_text() == "ok 1")
        check("and a new tab shows it at 12", size("tiny") == "ok 12px", size("tiny"))

        wink.run(f"private {web}/page/smallest2")
        wink.wait("(a private window)", lambda s: "private=true" in s and loaded("Page smallest2")(s))
        private = True
        check("(tiny text there)", add_text() == "ok 1")
        check("so does a private window's page", size("tiny") == "ok 12px", size("tiny"))
        wink.run("min-font 0")
        wink.run("reload")
        wink.wait("(it loads again)", loaded("Page smallest2"))
        check("(its text again)", add_text() == "ok 1")
        check("Any size again: tiny text is tiny again from the next load", size("tiny") == "ok 6px", size("tiny"))
        wink.run("close-window")
        wink.wait("(the private window closed)", lambda s: "private=true" not in s and count(s) == before + 1)
        private = False
    finally:
        wink.run("min-font 0")
        if private:
            wink.run(f"window {before + 1}", "close-window")
            wink.wait("(the private window closed)", lambda s: "private=true" not in s)
        wink.run(f"window {before}", "close-window")
        wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before)


@section
def download_privacy(wink, web, secure):
    """A private window's downloads stay private, as in Safari and Chrome: never on an everyday window's list, nor
    counted by its button, but on private windows' lists (an everyday window's Clear leaves them be). They leave the
    list when their window closes; one still on its way carries on, as when its tab closes, and leaves the list once
    it's over. Clear Browsing Data clears the list too, for the time chosen, and Forget This Site the site's
    downloads; a download still on its way stays, and the files always do."""
    megabyte = 1024 * 1024
    port = web.rsplit(":", 1)[1]
    before = set(os.listdir(DOWNLOADS))

    def count(state):
        return state.count("browser window:")

    def privates(state):
        return sum(1 for line in lines(state, "browser window:") if " private=true " in line)

    def listed(state, private):
        """What the first window of that kind lists, and how many of those are on their way."""
        for block in ("\n" + state).split("\nbrowser window:")[1:]:
            if (" private=true " in block.splitlines()[0]) == private:
                found = re.search(r"^ *downloads shown=\[(.*)\] active=(\d+)$", block, re.M)
                if found:
                    return [name for name in found.group(1).split(",") if name], int(found.group(2))
        return None

    def field(line, name):
        found = re.search(rf"(?:^| ){name}=(\S+)", line)
        return found.group(1) if found else ""

    def whole(name):
        path = os.path.join(DOWNLOADS, name)
        return os.path.exists(path) and os.path.getsize(path) == 2 * megabyte

    Site.release.set()  # (a held file comes whole at once)
    windows = count(wink.state())
    wink.run("downloads-clear")  # (a list of this section's own)
    wink.run(f"new-window {web}/page/dl-everyday")
    wink.wait("(a window of this section's own)", lambda s: count(s) == windows + 1
              and active(s) == "Page dl-everyday" and "loading=false" in front(s))
    try:
        wink.run(f"navigate {web}/held/everyday.bin")
        wink.wait("(an everyday download)", lambda s: "complete=true" in download(s, "everyday.bin"))
        wink.run(f"private {web}/page/dl-private")
        wink.wait("(a private window)", lambda s: privates(s) == 1 and active(s) == "Page dl-private"
                  and "loading=false" in front(s))
        wink.run(f"navigate {web}/held/secret.bin")
        state = wink.wait("(a private window's download)", lambda s: "complete=true" in download(s, "secret.bin"))
        check("Wink knows a private window's download for one", " private-window=true " in download(state, "secret.bin")
              and " private-window=false " in download(state, "everyday.bin"),
              (download(state, "secret.bin"), download(state, "everyday.bin")))
        check("(and tells the two apart: Chromium numbers downloads across profiles)",
              field(download(state, "secret.bin"), "id") != field(download(state, "everyday.bin"), "id"),
              (field(download(state, "secret.bin"), "id"), field(download(state, "everyday.bin"), "id")))
        check("an everyday window's list leaves it out", listed(state, False) == (["everyday.bin"], 0),
              listed(state, False))
        check("a private window's lists both", listed(state, True) == (["secret.bin", "everyday.bin"], 0),
              listed(state, True))

        wink.run(f"window {windows}", "downloads-clear")
        state = wink.wait("an everyday window's Clear", lambda s: not download(s, "everyday.bin"))
        check("leaves a private window's downloads be", "complete=true" in download(state, "secret.bin")
              and listed(state, True) == (["secret.bin"], 0) and listed(state, False) == ([], 0),
              (listed(state, True), listed(state, False)))

        Site.release.clear()
        wink.run(f"window {windows + 1}", f"navigate {web}/held/secret-slow.bin")
        state = wink.wait("(another, on its way)", lambda s: f"received={megabyte} " in download(s, "secret-slow.bin"))
        check("an everyday window's button doesn't count it", listed(state, False) == ([], 0), listed(state, False))
        check("(a private window's does)", listed(state, True) == (["secret-slow.bin", "secret.bin"], 1),
              listed(state, True))
        wink.run("close-window")
        state = wink.wait("(the private window closed)", lambda s: privates(s) == 0 and count(s) == windows + 1)
        check("its downloads leave the list with it", not download(state, "secret.bin"), download(state, "secret.bin"))
        line = download(state, "secret-slow.bin")
        check("one still on its way carries on, as when its tab closes", "complete=false" in line
              and "canceled=false" in line and "failed=false" in line, line)
        check("(and is never on an everyday window's list)", listed(state, False) == ([], 0), listed(state, False))
        Site.release.set()
        wink.wait("once it's over, it leaves the list too", lambda s: not download(s, "secret-slow.bin")
                  and "kept views=0" in s)
        check("the files stay, as in Safari and Chrome", eventually(lambda: whole("secret.bin") and whole("secret-slow.bin")),
              files())

        # Clear Browsing Data takes the list of downloads along, for the time chosen.
        wink.run(f"window {windows}", f"navigate {web}/held/first.bin")
        wink.wait("(a download)", lambda s: "complete=true" in download(s, "first.bin"))
        time.sleep(1.1)
        start = time.time()
        time.sleep(1.1)
        wink.run(f"navigate {web}/held/later.bin")
        wink.wait("(one more, later)", lambda s: "complete=true" in download(s, "later.bin"))
        Site.release.clear()
        wink.run(f"navigate {web}/held/arriving.bin")
        wink.wait("(and one on its way)", lambda s: f"received={megabyte} " in download(s, "arriving.bin"))
        wink.run(f"clear-data since {start}")
        state = wink.wait("clearing a time takes the downloads started in it off the list",
                          lambda s: not download(s, "later.bin"))
        check("not those started before", "complete=true" in download(state, "first.bin"), download(state, "first.bin"))
        line = download(state, "arriving.bin")
        check("nor one still on its way", "complete=false" in line and "canceled=false" in line, line)
        Site.release.set()
        wink.wait("(it arrives)", lambda s: "complete=true" in download(s, "arriving.bin"))
        check("the files stay", whole("first.bin") and whole("later.bin") and whole("arriving.bin"), files())

        Site.release.clear()
        wink.run(f"navigate {web}/held/still.bin")
        wink.wait("(one more on its way)", lambda s: f"received={megabyte} " in download(s, "still.bin"))
        wink.run("clear-data")
        state = wink.wait("clearing all history empties the list of downloads that are over, as Safari's does",
                          lambda s: not download(s, "first.bin") and not download(s, "arriving.bin"))
        line = download(state, "still.bin")
        check("but for one still on its way", "complete=false" in line and "canceled=false" in line, line)
        Site.release.set()
        wink.wait("(it arrives)", lambda s: "complete=true" in download(s, "still.bin"))
        check("(the files stay)", whole("first.bin") and whole("arriving.bin") and whole("still.bin"), files())

        # Forget This Site: its downloads leave the list, another site's stay.
        wink.run(f"navigate http://localhost:{port}/held/elsewhere.bin")
        wink.wait("(a download from another site)", lambda s: "complete=true" in download(s, "elsewhere.bin"))
        wink.run("forget-site")
        state = wink.wait("Forget This Site takes the site's downloads off the list", lambda s: not download(s, "still.bin"))
        check("not another site's", "complete=true" in download(state, "elsewhere.bin"), download(state, "elsewhere.bin"))
        check("(and the files stay)", whole("still.bin") and whole("elsewhere.bin"), files())
    finally:
        Site.release.set()
        state = wink.state()
        if privates(state):
            wink.run(f"window {windows + 1}", "close-window")
            wink.wait("(the private window closed)", lambda s: privates(s) == 0)
        wink.run(f"window {windows}", "close-window")
        wink.wait("(this section's window closed, and only it)", lambda s: count(s) == windows)
        wink.wait("(nothing still on its way)", lambda s: " active=0 " in (lines(s, "downloads active=") or [""])[0] + " ")
        wink.run("downloads-clear")
        for name in set(os.listdir(DOWNLOADS)) - before:
            os.remove(os.path.join(DOWNLOADS, name))


@section
def website_data(wink, web, secure):
    """Settings › Privacy › Manage Website Data… lists the sites that keep cookies or other data on the Mac, as
    Safari's does, with what each keeps (local storage, which the engine tells only to a site's own pages, goes
    unlisted). Remove takes a site's away, local storage too, without visiting it, and leaves other sites' data and
    its own history be; Remove All takes every site's."""
    port = web.rsplit(":", 1)[1]
    other = f"http://localhost:{port}"
    here = web.split("://", 1)[1].rsplit(":", 1)[0]

    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def data(state):
        return (lines(state, "website-data ") or [""])[0]

    def looks(state):
        found = re.search(r" looks=(\d+) ", data(state))
        return int(found.group(1)) if found else -1

    def kept(state, site):
        found = re.search(rf"[\[,]{re.escape(site)}=([^,\]]*)", data(state))
        return found.group(1).split("+") if found else None

    def look(label):
        before = looks(wink.state())
        wink.run("website-data")
        return wink.wait(label, lambda s: looks(s) > before and " looking=false " in data(s))

    def history():
        try:
            with sqlite3.connect(f"file:{os.path.join(WORK, 'home', 'state', 'history.sqlite')}?mode=ro", uri=True) as db:
                return {url for (url,) in db.execute("SELECT url FROM visits").fetchall()}
        except sqlite3.Error:
            return set()

    keep_all = ("document.cookie = 'wd=%s; max-age=3600'; localStorage.setItem('wd', '%s'); "
                "new Promise(done => { const q = indexedDB.open('wd-db', 1); "
                "q.onupgradeneeded = () => q.result.createObjectStore('s'); "
                "q.onsuccess = () => { q.result.close(); done(1) }; q.onerror = () => done(0) })")
    what = ("indexedDB.databases().then(dbs => document.cookie + '|' + localStorage.getItem('wd') + '|' "
            "+ dbs.map(db => db.name).join(','))")

    windows = count(wink.state())
    wink.run(f"new-window {web}/page/wd-here")
    wink.wait("(a window of this section's own)", lambda s: count(s) == windows + 1 and loaded("Page wd-here")(s))
    try:
        check("(a page keeps a cookie, local storage and a database)", wink.evaluate(keep_all % (1, 1)) == "ok 1")
        wink.run(f"open {other}/page/wd-there")
        wink.wait("(another site's page)", loaded("Page wd-there"))
        check("(so does another site's)", wink.evaluate(keep_all % (2, 2)) == "ok 1")
        state = look("Manage Website Data looks for what sites keep")
        check("it lists each site, with what it keeps", {"Cookies", "Databases"} <= set(kept(state, here) or [])
              and {"Cookies", "Databases"} <= set(kept(state, "localhost") or []), data(state))

        wink.run("website-data-remove localhost")
        state = wink.wait("Remove takes a site off the list", lambda s: kept(s, "localhost") is None)
        check("(and only it)", {"Cookies", "Databases"} <= set(kept(state, here) or []), data(state))
        check("its cookies, local storage and databases go, without visiting it",
              eventually(lambda: wink.evaluate(what) == "ok |null|"), wink.evaluate(what))
        wink.run("select-title Page wd-here")
        wink.wait("(the other site's page)", loaded("Page wd-here"))
        check("another site's stay", wink.evaluate(what) == "ok wd=1|1|wd-db", wink.evaluate(what))
        check("and its history stays", f"{other}/page/wd-there" in history(), sorted(history())[-6:])
        state = look("(a look again)")
        check("finds it gone", kept(state, "localhost") is None and kept(state, here) is not None, data(state))
        wink.run(f"select-title Page wd-there")
        wink.wait("(the other site's page again)", loaded("Page wd-there"))
        check("(it keeps a cookie again)", wink.evaluate("document.cookie = 'wd=3; max-age=3600'; 1") == "ok 1")
        state = look("(and is found again)")
        check("(listed)", kept(state, "localhost") == ["Cookies"], data(state))
        before = looks(state)
        wink.run("website-data", "website-data-remove localhost")  # (removed while a look is on its way)
        state = wink.wait("a site removed while Wink looks", lambda s: looks(s) > before and " looking=false " in data(s))
        check("stays off the list when the look ends", kept(state, "localhost") is None, data(state))
        wink.run("select-title Page wd-here")
        wink.wait("(the first site's page again)", loaded("Page wd-here"))

        wink.run("website-data-remove all")
        state = wink.wait("Remove All empties the list", lambda s: " sites=[]" in data(s))
        check("and every site's data goes", eventually(lambda: wink.evaluate(what) == "ok |null|"), wink.evaluate(what))
        check("(history stays)", f"{web}/page/wd-here" in history(), sorted(history())[-6:])
        state = look("(a look again)")
        check("finds nothing kept", kept(state, here) is None and kept(state, "localhost") is None, data(state))
    finally:
        wink.run(f"window {windows}", "close-window")
        wink.wait("(this section's window closed, and only it)", lambda s: count(s) == windows)

@section
def hide_items(wink, web, secure):
    """View › Hide Distracting Items…: the part of the page under the pointer is outlined, and a click hides it (a
    layer over the page whole, with the dimmer beside it, and the page let scroll again), unseen by the page; it
    stays hidden on that page, before the page's own script runs, in every tab, and never in a private window,
    whose own hidings go with it. Show Hidden Items, Clear Browsing Data and Forget This Site bring them back."""
    port = web.rsplit(":", 1)[1]
    everyday = f"{web}/clutter"

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def hiding(state):
        return (lines(window(state), "hiding ") or [""])[0]

    def kept(state):
        return (lines(state, "hidden-items ") or [""])[0]

    def spot(css):
        """The middle of a part of the page, in the window's points from its top-left (as `click` takes them)."""
        where = wink.evaluate(f"(() => {{ const r = document.querySelector('{css}').getBoundingClientRect(); "
                              "return [r.left + r.width / 2, r.top + r.height / 2, r.left, r.top, r.width, r.height].map(Math.round).join(','); })()")
        numbers = [int(n) for n in where.removeprefix("ok ").split(",")]
        frame = (lines(window(wink.state()), "root=") or [""])[0].split("content={{")[1].split("}")[0].split(", ")
        left, top = int(float(frame[0])), int(float(frame[1]))
        return numbers[0] + left, numbers[1] + top, (numbers[2] + left, numbers[3] + top, numbers[4], numbers[5])

    def outlined(state, name, box):
        found = hiding(state).split(" outlined=")[1].split(" ")[0]
        if not found.startswith(name + "@"):
            return False
        numbers = [int(n) for n in found.split("@")[1].split(",")]
        return all(abs(a - b) <= 2 for a, b in zip(numbers, box))

    def shows(css):
        return wink.evaluate(f"getComputedStyle(document.querySelector('{css}')).display").removeprefix("ok ")

    def view():
        return wink.output("menu View", "menubar.txt").splitlines()

    def pick(css, name, count, whole=None):
        x, y, box = spot(css)
        if whole:
            box = spot(whole)[2]
        wink.run(f"move {x} {y}")
        wink.wait(f"(the pointer over {css}: {name} outlined)", lambda s: outlined(s, name, box))
        wink.run(f"click {x} {y}")
        return wink.wait(f"(and hidden, {count} this time)", lambda s: f" hidden-now={count} " in hiding(s))

    def done():
        wink.run("escape")
        return wink.wait("(done)", lambda s: " picking=false " in hiding(s))

    wink.run(f"new-window {everyday}")
    state = wink.wait("a page with parts worth hiding", loaded("Clutter"))
    check("nothing is hidden on it yet: no chip, and nothing to show",
          " here=0 " in hiding(state) and hiding(state).endswith("chip=-") and "Show Hidden Items (off)" in view(), hiding(state))
    check("View › Hide Distracting Items… is there for it", "Hide Distracting Items…" in view(), view())
    wink.run("menu-pick View | Hide Distracting Items…")
    state = wink.wait("it starts choosing", lambda s: " picking=true " in hiding(s))
    check("(the menu says how to stop)", "Done Hiding Items" in view(), view())
    crosshair = "getComputedStyle(document.querySelector('p.lede')).cursor === 'crosshair'"
    check("a crosshair over the page meanwhile", eventually(lambda: wink.evaluate(crosshair) == "ok 1"), wink.evaluate(crosshair))

    x, y, box = spot(".dialog")
    wink.run(f"move {x} {y}")
    wink.wait("the box over the page under the pointer is outlined, whole", lambda s: outlined(s, "div.dialog", box))
    x2, y2, _ = spot("p.lede")
    wink.run(f"move {x2} {y2}")
    wink.wait("over the page around it: the dimmer, which covers it all", lambda s: "outlined=div.dim@" in hiding(s))
    wink.run(f"move {x} {y}")
    wink.wait("(the box again)", lambda s: outlined(s, "div.dialog", box))
    wink.run(f"click {x} {y}")
    state = wink.wait("a click hides it, and the dimmer beside it", lambda s: " hidden-now=1 " in hiding(s))
    check("(found again by their classes)", "last=[div.dialog , div.dim]" in hiding(state), hiding(state))
    check("both are gone from the page", eventually(lambda: shows(".dialog") == "none" and shows(".dim") == "none"),
          (shows(".dialog"), shows(".dim")))
    check("the page saw no click", wink.evaluate("window.clicks") == "ok 0", wink.evaluate("window.clicks"))
    check("the box held the page still: it may scroll again", eventually(lambda: wink.evaluate(
        "[getComputedStyle(document.documentElement).overflowY, getComputedStyle(document.body).overflowY].join()") == "ok auto,visible"))
    check("kept for the page, everyday", f"everyday=[{everyday}=div.dialog|div.dim +scroll]" in kept(wink.state()), kept(wink.state()))
    check("(the tab's browser is told so, for that site)", wink.wait("(told)", lambda s: f" told=[{everyday}] " in hiding(s)))
    pick("#consent", "div#consent", 2)
    check("the cookie bar: hidden, its button never pressed",
          shows("#consent") == "none" and wink.evaluate("window.accepted") == "ok 0" and wink.evaluate("window.clicks") == "ok 0")
    state = pick(".ad-box", "div.ad-slot", 3, whole=".ad-slot")
    check("an ad: with its label, the box around it", shows(".ad-slot") == "none", shows(".ad-slot"))
    check("(by its id; by its class)", "last=[div.ad-slot]" in hiding(state) and f"{everyday}=div.dialog|div.dim|#consent|div.ad-slot +scroll]"
          in kept(state), (hiding(state), kept(state)))
    _, y, box = spot("header.masthead")
    wink.run(f"move {box[0] + 40} {y}")  # (by its left end: Wink's own bar is over the middle of the page's top)
    check("the bar that stays at the top: outlined whole too", wink.wait("(the masthead)", lambda s: outlined(s, "header.masthead", box)))
    wink.run(f"move {box[0] + box[2] // 2} {y}")
    check("not under Wink's own bar over the page", wink.wait("(nothing outlined)", lambda s: "outlined=-" in hiding(s)))
    bar = [int(n) for n in hiding(wink.state()).split(" bar=")[1].split(" ")[0].split(",")]
    wink.run(f"click {bar[0] + 30} {bar[1] + bar[3] // 2}")  # (its words)
    time.sleep(0.5)
    state = wink.state()
    check("a click on Wink's bar over the page isn't one on the page", " picking=true " in hiding(state)
          and " hidden-now=3 " in hiding(state) and wink.evaluate("window.clicks") == "ok 0", hiding(state))
    wink.run(f"click {bar[0] + bar[2] - 38} {bar[1] + bar[3] // 2}")
    state = wink.wait("its Done button ends it", lambda s: " picking=false " in hiding(s) and " bar=- " in hiding(s))
    wink.run("menu-pick View | Hide Distracting Items…")
    wink.wait("(again)", lambda s: " picking=true " in hiding(s))
    state = done()
    check("Esc ends it: no outline, no crosshair", "outlined=-" in hiding(state) and eventually(lambda: wink.evaluate(crosshair) == "ok 0"))
    check("the bar says how much is hidden", " here=4 " in hiding(state) and " chip=4 parts hidden at=" in hiding(state)
          and "Show Hidden Items" in view() and "Hide Distracting Items…" in view(), (hiding(state), view()))
    x, y, _ = spot("p.lede")
    wink.run(f"click {x} {y}")
    check("a click goes to the page again", eventually(lambda: wink.evaluate("window.clicks") == "ok 1"), wink.evaluate("window.clicks"))

    wink.run("reload")
    wink.wait("(the page again)", lambda s: loaded("Clutter")(s) and wink.evaluate("typeof window.early") == "ok string")
    check("the page again: hidden before its own script ran", wink.evaluate("window.early") == "ok none,none,none,none",
          wink.evaluate("window.early"))
    check("(and free to scroll)", wink.evaluate("getComputedStyle(document.body).overflowY") == "ok visible")
    wink.run(f"navigate {everyday}?again#here")
    wink.wait("(with a query)", lambda s: loaded("Clutter")(s) and wink.evaluate("location.search") == "ok ?again")
    check("the same page asked differently: the same", wink.evaluate("window.early") == "ok none,none,none,none",
          wink.evaluate("window.early"))
    wink.run(f"navigate {web}/clutter/other")
    state = wink.wait("another page of the site, alike", loaded("Clutter other"))
    check("is another page: nothing hidden there", wink.evaluate("window.early") == "ok block,block,block,block"
          and " here=0 " in hiding(state) and hiding(state).endswith("chip=-"), (wink.evaluate("window.early"), hiding(state)))
    check("(its tab still told the site's)", f" told=[{everyday}] " in hiding(state), hiding(state))
    wink.run("back")
    wink.wait("(back)", loaded("Clutter"))
    check("back to it: hidden", shows("#consent") == "none" and shows(".dialog") == "none")
    wink.run(f"open {everyday}")
    wink.wait("the page in a new tab", lambda s: loaded("Clutter")(s) and len(titles(s)) == 2)
    check("is hidden from its start there too", eventually(lambda: wink.evaluate("window.early") == "ok none,none,none,none"),
          wink.evaluate("window.early"))
    wink.run(f"navigate http://localhost:{port}/clutter")
    state = wink.wait("the same page of another site", lambda s: loaded("Clutter")(s) and wink.evaluate("location.hostname") == "ok localhost")
    check("(is another page)", wink.evaluate("window.early") == "ok block,block,block,block", wink.evaluate("window.early"))
    check("another site's pages are never handed what was hidden on this one", " told=[] " in hiding(state), hiding(state))
    wink.run("back")
    state = wink.wait("(back to it in that tab)", lambda s: loaded("Clutter")(s) and wink.evaluate("location.hostname") == "ok 127.0.0.1")
    check("(hidden, told again)", shows("#consent") == "none" and wink.wait("(told)", lambda s: f" told=[{everyday}] " in hiding(s)),
          (shows("#consent"), hiding(state)))

    wink.run(f"private {everyday}")
    state = wink.wait("the page in a private window", lambda s: "private=true" in s and loaded("Clutter")(s))
    check("a private window doesn't show what everyday windows hide", wink.evaluate("window.early") == "ok block,block,block,block"
          and " here=0 " in hiding(state), (wink.evaluate("window.early"), hiding(state)))
    wink.run("hide-items")
    wink.wait("(choosing there)", lambda s: " picking=true " in hiding(s))
    pick("#consent", "div#consent", 1)
    done()
    state = wink.wait("hidden there", lambda s: f"private=[{everyday}=#consent]" in kept(s))
    check("for the private window, not kept with everyday's", f"everyday=[{everyday}=div.dialog|div.dim|#consent|div.ad-slot +scroll]"
          in kept(state) and shows("#consent") == "none", kept(state))
    wink.run(f"navigate {everyday}?private")
    wink.wait("(the page again there)", lambda s: loaded("Clutter")(s) and wink.evaluate("location.search") == "ok ?private")
    check("the private window's own hiding holds there", wink.evaluate("window.early") == "ok block,block,none,block",
          wink.evaluate("window.early"))
    wink.run("close-window")
    state = wink.wait("the private window closed", lambda s: "private=true" not in s)
    check("what it hid goes with it", "private=[]" in kept(state), kept(state))
    wink.run(f"private {everyday}")
    wink.wait("another private window", lambda s: "private=true" in s and loaded("Clutter")(s))
    check("(shows it all)", wink.evaluate("window.early") == "ok block,block,block,block", wink.evaluate("window.early"))
    wink.run("close-window")
    wink.wait("(closed)", lambda s: "private=true" not in s)

    wink.wait("(the everyday window in front, with the page in its second tab)", lambda s: loaded("Clutter")(s) and len(titles(s)) == 2)
    wink.run("menu-pick View | Show Hidden Items")
    state = wink.wait("View › Show Hidden Items", lambda s: f"everyday=[]" in kept(s))
    check("shows it all again", eventually(lambda: [shows(c) for c in (".dialog", ".dim", "#consent", ".ad-slot")] == ["block"] * 4))
    check("(no chip, nothing to show)", " here=0 " in hiding(state) and hiding(state).endswith("chip=-")
          and "Show Hidden Items (off)" in view(), hiding(state))
    check("(nothing told)", wink.wait("(no script)", lambda s: " told=[] " in hiding(s)))
    wink.run("select 0")
    wink.wait("(the first tab, with the page too)", lambda s: loaded("Clutter")(s) and front(s) != state)
    check("and in the other tab with the page", eventually(lambda: shows("#consent") == "block" and shows(".dialog") == "block"),
          (shows("#consent"), shows(".dialog")))
    wink.run("reload")
    wink.wait("(the page again)", lambda s: loaded("Clutter")(s) and wink.evaluate("typeof window.early") == "ok string")
    check("and when it comes again", wink.evaluate("window.early") == "ok block,block,block,block", wink.evaluate("window.early"))

    def hide_consent():
        wink.run("hide-items")
        wink.wait("(choosing)", lambda s: " picking=true " in hiding(s))
        pick("#consent", "div#consent", 1)
        done()
        return wink.wait("(the cookie bar hidden)", lambda s: f"everyday=[{everyday}=#consent]" in kept(s))

    hide_consent()
    wink.run("clear-data hour")
    state = wink.wait("Clear Browsing Data, for the last hour", lambda s: "everyday=[]" in kept(s))
    check("brings it back", eventually(lambda: shows("#consent") == "block"), shows("#consent"))
    hide_consent()
    wink.run("forget-site")
    state = wink.wait("Forget This Site", lambda s: "everyday=[]" in kept(s))
    check("brings it back too", eventually(lambda: shows("#consent") == "block"), shows("#consent"))
    hide_consent()
    wink.relaunch()
    wink.run(f"new-window {everyday}")
    wink.wait("after a relaunch, the page", lambda s: loaded("Clutter")(s) and wink.evaluate("typeof window.early") == "ok string")
    check("hides what was hidden before", eventually(lambda: shows("#consent") == "none") and f"everyday=[{everyday}=#consent]"
          in kept(wink.state()), (shows("#consent"), kept(wink.state())))
    # (A brand-new tab's renderer can be handed Wink's script only as its first page comes: the page's own script may
    # see the cookie bar then, and one frame be drawn with it. Measured: 1 to 3 times in 20, one frame each time.)
    check("(from the first time it shows, or the frame after: its renderer had only just started)",
          wink.evaluate("window.early") == "ok block,block,none,block" or eventually(lambda: wink.evaluate(
              "drawnWith <= 2 && getComputedStyle(document.querySelector('#consent')).display === 'none'") == "ok 1"),
          (wink.evaluate("window.early"), wink.evaluate("drawnWith")))

    wink.run(f"navigate {web}/clutter/strict")
    state = wink.wait("a page whose style policy (CSP) allows only its own styles",
                      lambda s: loaded("Strict")(s) and wink.evaluate("typeof window.early") == "ok string")
    check("(its own apply; another page of the site's hidings aren't its own)", wink.evaluate(
        "getComputedStyle(document.querySelector('#consent')).position") == "ok fixed" and wink.evaluate("window.early")
          == "ok block,block,block,block" and f" told=[{everyday}] " in hiding(state), (wink.evaluate("window.early"), hiding(state)))
    wink.run("hide-items")
    wink.wait("(choosing)", lambda s: " picking=true " in hiding(s))
    check("the crosshair shows there too", eventually(lambda: wink.evaluate(crosshair) == "ok 1"), wink.evaluate(crosshair))
    pick("#consent", "div#consent", 1)
    check("and what is clicked is hidden", eventually(lambda: shows("#consent") == "none"), shows("#consent"))
    done()
    wink.run("reload")
    wink.wait("(the page again)", lambda s: loaded("Strict")(s) and wink.evaluate("typeof window.early") == "ok string")
    check("hidden from its start", wink.evaluate("window.early") == "ok block,block,none,block", wink.evaluate("window.early"))
    time.sleep(0.5)
    check("its policy refused nothing of Wink's, and no report of it went to the site",
          wink.evaluate("window.violations.length") == "ok 0" and not [p for p, _ in Site.forms if p == "/csp-report"],
          (wink.evaluate("window.violations.join(' | ')"), [f for f in Site.forms if f[0] == "/csp-report"][:2]))

    wink.run(f"navigate {web}/report.pdf")
    wink.wait("a PDF", lambda s: active(s) == "report.pdf" and "loading=false" in front(s) and "failure=none" in front(s))
    wink.run("hide-items")
    wink.wait("(choosing)", lambda s: " picking=true " in hiding(s))
    middle = wink.evaluate("Math.round(innerWidth / 2) + ',' + Math.round(innerHeight / 2)").removeprefix("ok ").split(",")
    frame = (lines(window(wink.state()), "root=") or [""])[0].split("content={{")[1].split("}")[0].split(", ")
    x, y = int(middle[0]) + int(float(frame[0])), int(middle[1]) + int(float(frame[1]))
    wink.run(f"move {x} {y}")
    time.sleep(1.0)
    state = wink.state()
    check("on a PDF, nothing is offered: the viewer is no part of a page", "outlined=-" in hiding(state), hiding(state))
    wink.run(f"click {x} {y}")  # (taken by Wink while choosing: the viewer never sees it)
    time.sleep(1.0)
    state = wink.state()
    check("(and a click there hides nothing)", " hidden-now=0 " in hiding(state) and " here=0 " in hiding(state)
          and f"{web}/report.pdf" not in kept(state), (hiding(state), kept(state)))
    done()
    wink.run("clear-data all")
    wink.wait("Clear Browsing Data, everything", lambda s: "everyday=[]" in kept(s))
    wink.run("close-window")


@section
def reading_list(wink, web, secure):
    """Bookmarks › Add to Reading List keeps the page in front to read later, as in Safari, with a copy of it as it was
    on screen, to read without the network; a link's menu keeps a link, by its words. The Reading List (a menu, and
    the address bar) has the unread first; choosing a page marks it read, and offline opens its copy. A private
    window's page is kept with no copy; a quit keeps the list; Clear Browsing Data leaves it, as it leaves bookmarks."""
    folder = os.path.join(WORK, "home", "State", "reading-list")

    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def summary(state):
        found = lines(state, "reading-list ")
        return found[0] if found else "?"

    def part(state, name):
        line = summary(state)
        return line.split(f" {name}=[", 1)[1].split("]", 1)[0] if f" {name}=[" in line else "?"

    def listed():
        return wink.output("menu Bookmarks", "menubar.txt").splitlines()

    def shelf():
        return wink.output("menu Bookmarks | Reading List", "menubar.txt").splitlines()

    def notice(state):
        found = lines(window(state), "zoom chip=")
        return found[0].split(" notice=", 1)[1].split(" kept=", 1)[0] if found else "?"

    def files():
        return sorted(name for name in os.listdir(folder)) if os.path.isdir(folder) else []

    def mode(path):
        return oct(os.stat(path).st_mode & 0o777)

    before = count(wink.state())
    wink.run(f"new-window {web}/later/a")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and loaded("Later a")(s))
    check("the Bookmarks menu offers the Reading List", listed()[3:6] == ["-", "Add to Reading List", "Reading List"], listed())
    check("which is empty", shelf() == ["No Pages to Read (off)", "-", "Mark All as Read (off)", "Clear Read Items (off)"], shelf())
    check("(its folder is there, the user's alone, and empty)", os.path.isdir(folder) and mode(folder) == "0o700" and files() == [],
          (os.path.isdir(folder) and mode(folder), files()))

    eventually(lambda: wink.evaluate("document.querySelector('#late') !== null") == "ok 1", 10)
    wink.run("menu-pick Bookmarks | Add to Reading List")
    state = wink.wait("Add to Reading List keeps the page in front, unread, and says so",
                      lambda s: notice(s) == "Added to Reading List" and f"Later a={web}/later/a" in part(s, "unread"))
    state = wink.wait("with a copy of it, kept at once", lambda s: f"Later a={web}/later/a+copy" in part(s, "unread"))
    check("one file, the user's alone", len(files()) == 1 and mode(os.path.join(folder, files()[0])) == "0o600",
          [(name, mode(os.path.join(folder, name))) for name in files()])
    check("the menu then offers to take it away", "Remove from Reading List" in listed() and "Add to Reading List" not in listed(),
          listed())
    check("the Reading List lists it, unread",
          shelf() == ["[Unread]", "Later a", "-", "Mark All as Read", "Clear Read Items (off)"], shelf())

    wink.run(f"navigate {web}/later/links")
    wink.wait("(a page with a link)", loaded("Later links"))
    check("another page isn't on it", "Add to Reading List" in listed(), listed())
    menu = wink.output("context-menu #to-b | Add Link to Reading List", "menu.txt").splitlines()
    check("a link's menu offers it", "Add Link to Reading List" in menu, menu)
    state = wink.wait("which keeps the link, named by its words, the latest first, with no copy yet",
                      lambda s: part(s, "unread") == f"A Long Read About Tides={web}/later/b-copy ; Later a={web}/later/a+copy")
    check("(and says so)", notice(state) == "Added to Reading List", notice(state))
    check("(nothing asked the linked page)", Site.hits.get("/later/b", 0) == 0, Site.hits.get("/later/b", 0))

    wink.run("address", "address-type tides")
    state = wink.wait("the address bar finds it", lambda s: "readingList:A Long Read About Tides" in address(s))
    rows = json.loads(address(state).split(" rows=", 1)[1].split(" dropdown=", 1)[0])
    for _ in range(rows.index("readingList:A Long Read About Tides")):
        wink.run("address-key down")
    wink.run("address-key enter")
    state = wink.wait("choosing it there opens it, and it's read now",
                      lambda s: loaded("Tides, at length")(s) and f"={web}/later/b" in part(s, "read"))
    state = wink.wait("once it has loaded, it has a copy, and the page's own title",
                      lambda s: part(s, "read") == f"Tides, at length={web}/later/b+copy")
    check("(two files now)", len(files()) == 2, files())
    check("the Reading List has the unread first, then the read",
          shelf() == ["[Unread]", "Later a", "[Read]", "Tides, at length", "-", "Mark All as Read", "Clear Read Items"], shelf())

    # A private window's page is kept, but not as it showed there.
    wink.run(f"private {web}/later/c")
    wink.wait("(a private window)", lambda s: "private=true" in s and loaded("Later c")(s))
    wink.run("menu-pick Bookmarks | Add to Reading List")
    state = wink.wait("a private window's page is kept, with no copy",
                      lambda s: part(s, "unread").startswith(f"Later c={web}/later/c-copy ; "))
    time.sleep(2.0)
    check("(no file for it)", len(files()) == 2, files())
    wink.run("close-window")
    wink.wait("(the private window closed)", lambda s: "private=true" not in s and count(s) == before + 1)
    wink.run(f"window {before}")

    # Offline, a page of the list opens as its copy.
    wink.run(f"navigate {web}/page/elsewhere")
    wink.wait("(on to another page)", loaded("Page elsewhere"))
    asked = Site.hits.get("/later/a", 0)
    wink.run("network offline")
    wink.run("menu-pick Bookmarks | Reading List | Later a")
    state = wink.wait("offline, its copy opens instead", lambda s: loaded("Later a")(s) and "/reading-list/" in front(s))
    check("and says so", notice(state) == "Offline: the copy kept with your Reading List", notice(state))
    shown = wink.evaluate("document.body.innerText")
    check("the copy is the page as it showed, its script's line too",
          "The harbour lights at dusk." in shown and "A line added by its script." in shown, shown)
    check("nothing asked the site", Site.hits.get("/later/a", 0) == asked, Site.hits.get("/later/a", 0) - asked)
    check("(it's read now)", part(state, "read").startswith(f"Later a={web}/later/a+copy"), summary(state))
    wink.run("network online")

    # Opened in an everyday window, the page kept from a private one gets its copy.
    wink.run("menu-pick Bookmarks | Reading List | Later c")
    state = wink.wait("a page kept with no copy gets one once it has loaded in an everyday window",
                      lambda s: loaded("Later c")(s) and f"Later c={web}/later/c+copy" in part(s, "read"))
    check("(three files now)", len(files()) == 3, files())

    # The Mac can think it's online when it isn't (a plane, a hotel's sign-in): a page of the list that fails for want
    # of a network offers its copy; a page that isn't on it doesn't.
    cut = '{"offline": %s, "latency": 0, "downloadThroughput": -1, "uploadThroughput": -1}'
    wink.run("cdp Network.enable {}", "cdp Network.emulateNetworkConditions " + cut % "true")
    time.sleep(0.5)
    wink.run(f"navigate {web}/page/unkept")
    state = wink.wait("(a page that isn't on the list fails)", lambda s: "failure=-106" in front(s))
    check("and offers no copy", lines(window(state), "failure offers ") == ["failure offers saved-copy=false"],
          lines(window(state), "failure offers "))
    wink.run(f"navigate {web}/later/c")
    state = wink.wait("a page of the list that fails for want of a network offers its copy",
                      lambda s: "failure=-106" in front(s) and lines(window(s), "failure offers ") == ["failure offers saved-copy=true"])
    wink.run("failure-copy")
    state = wink.wait("which opens it", lambda s: loaded("Later c")(s) and "/reading-list/" in front(s))
    check("(and says so)", notice(state) == "The copy kept with your Reading List", notice(state))
    wink.run("cdp Network.emulateNetworkConditions " + cut % "false")

    wink.run(f"navigate {web}/later/a")
    wink.wait("(the page itself again)", loaded("Later a"))
    tab_menu = wink.output("tab-menu Later a", "tabmenu.txt").splitlines()
    check("a tab's menu says it's on the list", "Remove from Reading List" in tab_menu, tab_menu)
    wink.run("menu-pick Bookmarks | Remove from Reading List")
    state = wink.wait("Remove from Reading List takes the page away, and says so",
                      lambda s: notice(s) == "Removed from Reading List" and "/later/a" not in summary(s))
    check("its copy goes with it", len(files()) == 2, files())

    with open(os.path.join(folder, "stray.mhtml"), "w") as stray:
        stray.write("left by no page")
    wink.quit()
    wink.start()
    state = wink.wait("(Wink again, with this section's window)", lambda s: count(s) == before + 1)
    check("a quit keeps the list and its copies",
          part(state, "read") == f"Later c={web}/later/c+copy ; Tides, at length={web}/later/b+copy" and len(files()) == 2,
          (summary(state), files()))
    check("(a file no page has is gone)", "stray.mhtml" not in files(), files())

    wink.run("clear-data all")
    time.sleep(1.5)
    state = wink.state()
    check("Clear Browsing Data leaves the Reading List, as it leaves bookmarks",
          part(state, "read") == f"Later c={web}/later/c+copy ; Tides, at length={web}/later/b+copy" and len(files()) == 2,
          (summary(state), files()))

    wink.run(f"window {before}", f"navigate {web}/later/d")
    wink.wait("(one more page)", loaded("Later d"))
    tab_menu = wink.output("tab-menu Later d", "tabmenu.txt").splitlines()
    check("a tab's menu offers to keep it", "Add to Reading List" in tab_menu, tab_menu)
    wink.run("tab-menu Later d | Add to Reading List")
    wink.wait("which keeps it, unread, with its copy", lambda s: part(s, "unread") == f"Later d={web}/later/d+copy"
              and notice(s) == "Added to Reading List")
    wink.run("menu-pick Bookmarks | Reading List | Mark All as Read")
    state = wink.wait("Mark All as Read leaves nothing unread", lambda s: part(s, "unread") == "" and "Later d=" in part(s, "read"))
    check("(the menu says so)", shelf() == ["[Read]", "Later d", "Later c", "Tides, at length", "-", "Mark All as Read (off)",
                                            "Clear Read Items"], shelf())
    wink.run("menu-pick Bookmarks | Reading List | Clear Read Items")
    state = wink.wait("Clear Read Items takes every page read away, with their copies",
                      lambda s: part(s, "unread") == "" and part(s, "read") == "" and " files=0" in summary(s))
    check("(the folder is empty)", files() == [], files())
    check("(and the list says so)", shelf()[0] == "No Pages to Read (off)", shelf())
    wink.run(f"window {before}", "close-window")
    wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before)


@section
def history_view(wink, web, secure):
    """History › Show All History (⌘Y) shows the history over the page, as Safari's and Chrome's do: the pages under
    the day each was last visited, the latest first, and a search of their addresses and titles. A page opens in the
    tab (and the view goes), or in a new tab behind (it stays); Delete and the right-click menu take pages out of the
    history, or every page of a site, with Chromium's record of how much a site no page is left of was used, and its
    icon. It follows the history as it changes, has the keys in its search (⌘F there too; ↓ or Return goes on to the
    pages), and goes with Escape, Back, another page or another tab; a private window's ⌘Y shows it in an everyday
    window."""
    port = web.rsplit(":", 1)[1]
    one, two = (f"http://{host}:{port}" for host in HISTORY_HOSTS)
    sub = f"http://sub.{HISTORY_HOSTS[0]}:{port}"
    a, b, c = f"{one}/hv/a", f"{one}/hv/b", f"{sub}/hv/c"
    cotton, snake, d = f"{two}/hv/cotton", f"{two}/hv/snake", f"{two}/hv/d"
    icon = os.path.join(WORK, "home", "State", "Favicons", HISTORY_HOSTS[0] + ".png")

    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def blocks(state):
        return ["browser window:" + block for block in ("\n" + state).split("\nbrowser window:")[1:]]

    def view(state):
        """The History view's line, of the window commands go to (or of the one window's block given)."""
        found = lines(window(state), "keys=")
        return found[0] if found else ""

    def value(state, name):
        line = " " + view(state)
        return line.split(f" {name}=", 1)[1].split(" ", 1)[0] if f" {name}=" in line else None

    def days(state):
        """[(day, [address, …]), …], as the view lists them."""
        line = view(state)
        inside = line.split(" days=[", 1)[1][:-1] if " days=[" in line else ""
        return [(day.split(": ", 1)[0], [entry.rsplit("=", 1)[1] for entry in day.split(": ", 1)[1].split(" ; ")])
                for day in inside.split(" | ")] if inside else []

    def listed(state):
        return [url for _, urls in days(state) for url in urls]

    def records(state):
        """The sites Chromium keeps a record of how much each was used."""
        line = (lines(state, "site records ") or [""])[0]
        inside = line.split(" engagement=[", 1)[1].split("]", 1)[0] if " engagement=[" in line else ""
        return inside.split(",") if inside else []

    wink.run("clear-data")
    first = count(wink.state())
    wink.run(f"new-window {a}")
    wink.wait("(a window of this section's own)", lambda s: count(s) == first + 1 and loaded("History a")(s))
    for url, title in ((b, "History b"), (c, "History c"), (cotton, "100% Cotton"), (snake, "snake_case notes"), (d, "History d")):
        wink.run(f"navigate {url}")
        wink.wait(f"(then {title})", loaded(title))
    wink.wait("(Chromium keeps a record of how much both sites were used)",
              lambda s: set(HISTORY_HOSTS) <= set(records(s)), timeout=20)
    check("(and the first site's icon is kept)", eventually(lambda: os.path.exists(icon)), icon)
    wink.run(f"history-view-age {a} 1", f"history-view-age {b} 3")  # (last visited yesterday, and three days ago)

    wink.run("history-view")
    state = wink.wait("History › Show All History shows the history over the page",
                      lambda s: value(s, "shown") == "true" and value(s, "count") == "6")
    found = days(state)
    check("...the pages under the day each was last visited, the latest first",
          [urls for _, urls in found] == [[d, snake, cotton, c], [a], [b]] and [day for day, _ in found][:2] == ["Today", "Yesterday"],
          found)
    check("...an earlier day by its date", len(found) == 3 and str(time.localtime(time.time() - 3 * 86400).tm_mday) in found[2][0],
          found)
    check("...with the keys in its search", value(state, "keys") == "search", view(state))
    listing = wink.output("menu History", "menubar.txt").splitlines()
    check("the History menu offers to hide it", "Hide History" in listing and "Show All History" not in listing, listing)

    for text, expected, label in (("%", [cotton], 'a "%" is only itself'), ("_", [snake], 'and so is a "_"'),
                                  ("HISTORY C", [c], "it searches titles, in any case"), ("sub.", [c], "and addresses"),
                                  ("zzz", [], "nothing found, nothing listed")):
        wink.run(f"history-view-search {text}")
        wink.wait(f"searching for {text!r}: {label}", lambda s, e=expected: listed(s) == e and value(s, "count") == str(len(e)))
    wink.run("history-view-search ")
    wink.wait("an empty search lists them all again", lambda s: value(s, "count") == "6")

    listing = wink.output(f"history-view-menu {c}", "menu.txt").splitlines()
    check("a page's right-click menu", listing == ["Open", "Open in New Tab", "Open in New Window", "-", "Copy Link", "-",
                                                   "Delete", f"Delete History from {HISTORY_HOSTS[0]}"], listing)
    listing = wink.output(f"history-view-menu {d} {cotton}", "menu.txt").splitlines()
    check("...and two pages' menu", listing == ["Open 2 Pages in New Tabs", "-", "Delete 2 Pages"], listing)
    wink.run(f"history-view-menu {c} | Copy Link")
    check("Copy Link copies its address", eventually(lambda: wink.output("copied", "copied.txt").startswith(f"text={c} ")),
          wink.output("copied", "copied.txt"))

    wink.run("key down")
    wink.wait("↓ in the search goes on to the pages, the first chosen",
              lambda s: value(s, "keys") == "list" and value(s, "selected") == f"[{d}]")
    wink.run("key down")
    wink.wait("...where ↓ chooses the next", lambda s: value(s, "selected") == f"[{snake}]")
    wink.run("key f cmd")
    wink.wait("⌘F goes back to the search", lambda s: value(s, "keys") == "search")
    wink.run("key return")
    wink.wait("...and Return there on to the pages, the one chosen kept",
              lambda s: value(s, "keys") == "list" and value(s, "selected") == f"[{snake}]")
    wink.run("key delete")
    state = wink.wait("Delete takes the page chosen out of the history",
                      lambda s: listed(s) == [d, cotton, c, a, b] and value(s, "selected") == "[]")
    check("...and Chromium's record of their site stays while a page of it is left", HISTORY_HOSTS[1] in records(state),
          records(state))

    tabs = len(titles(state))
    wink.run(f"history-view-open {b} tab")
    wink.wait("⌘-double-click opens a page in a new tab behind, and the view stays for more",
              lambda s: len(titles(s)) == tabs + 1 and active(s) == "History d" and value(s, "shown") == "true")
    wink.wait("...and follows the history: that page, visited again, is today's latest",
              lambda s: days(s) == [("Today", [b, d, cotton, c]), ("Yesterday", [a])])
    wink.wait("(its tab loaded)", lambda s: "History b" in titles(s))
    wink.run("tab-menu History b | Close Tab")
    wink.wait("(and closed)", lambda s: len(titles(s)) == tabs)

    wink.run(f"history-view-menu {a} | Delete History from {HISTORY_HOSTS[0]}")
    wink.wait("Delete History from a site takes its every page, its subdomain's too", lambda s: listed(s) == [d, cotton])
    state = wink.wait("...and Chromium's record of how much it was used",
                      lambda s: not {HISTORY_HOSTS[0], "sub." + HISTORY_HOSTS[0]} & set(records(s)))
    check("...not the other site's", HISTORY_HOSTS[1] in records(state), records(state))
    check("...and its icon", eventually(lambda: not os.path.exists(icon)), icon)
    wink.run(f"history-view-menu {cotton} | Open in New Window")
    wink.wait("Open in New Window opens a page in a window of its own", lambda s: count(s) == first + 2 and loaded("100% Cotton")(s))
    wink.run("close-window")
    wink.wait("(closed)", lambda s: count(s) == first + 1 and value(s, "shown") == "true")

    wink.run(f"history-view-open {cotton}")
    state = wink.wait("a double-click opens a page in the tab, and the view goes",
                      lambda s: value(s, "shown") == "false" and loaded("100% Cotton")(s))
    # (Given to the page, which keeps them in a key window. A hidden copy's window never is: there the engine's
    # view for the next page of a site may come without them, as for any page of a site loaded after another.)
    check("...the keys not left in it", value(state, "keys") in ("page", "window"), view(state))
    wink.run("history-view")
    wink.wait("(shown again, the keys in its search)", lambda s: value(s, "shown") == "true" and value(s, "keys") == "search")
    wink.run("back")
    wink.wait("Back puts it away as it goes back", lambda s: value(s, "shown") == "false" and loaded("History d")(s))

    wink.run("key y cmd")
    wink.wait("⌘Y shows it", lambda s: value(s, "shown") == "true" and value(s, "keys") == "search")
    wink.run("key escape")
    wink.wait("Escape puts it away", lambda s: value(s, "shown") == "false" and value(s, "keys") == "page")

    wink.run("history-view", f"open {cotton}")
    wink.wait("another tab in front puts it away", lambda s: value(s, "shown") == "false" and loaded("100% Cotton")(s))
    wink.wait("...with the keys on that tab's page", lambda s: value(s, "keys") == "page")
    wink.run("history-view", "history-view-search History d")
    wink.wait("(shown, a page found)", lambda s: value(s, "keys") == "search" and listed(s) == [d])
    wink.run("key return")
    wink.wait("(Return: on to it)", lambda s: value(s, "keys") == "list" and value(s, "selected") == f"[{d}]")
    wink.run("key return")
    wink.wait("Return again opens it in the tab, and the view goes", lambda s: value(s, "shown") == "false" and loaded("History d")(s))

    wink.run(f"private {two}/hv/p")
    wink.wait("(a private window)", lambda s: count(s) == first + 2 and loaded("History p")(s))
    wink.run("history-view")
    state = wink.wait("a private window's ⌘Y shows the history in an everyday window",
                      lambda s: any(" private=false" in block.splitlines()[0] and value(block, "shown") == "true" for block in blocks(s)))
    check("...not in the private window, which keeps none", value(state, "shown") == "false" and " private=true" in window(state).splitlines()[0],
          view(state))
    shown = [block for block in blocks(state) if value(block, "shown") == "true"]
    check("...and the private window's page isn't in it", len(shown) == 1 and f"{two}/hv/p" not in view(shown[0]), [view(b) for b in shown])
    wink.run("close-window")
    wink.wait("(the private window closed)", lambda s: count(s) == first + 1 and value(s, "shown") == "true")

    wink.run("clear-data")
    wink.wait("Clear Browsing Data empties a shown view at once", lambda s: value(s, "shown") == "true" and value(s, "count") == "0")
    wink.run("history-view-fill 450")
    wink.wait("a long history lists 200 pages at first", lambda s: value(s, "count") == "200" and value(s, "more") == "true")
    wink.run("history-view-more")
    wink.wait("...200 more as the list's end comes into view", lambda s: value(s, "count") == "400" and value(s, "more") == "true")
    wink.run("history-view-more")
    wink.wait("...then the rest", lambda s: value(s, "count") == "450" and value(s, "more") == "false")
    wink.run("history-view-search Fill 44")
    wink.wait("a search of a long history", lambda s: value(s, "count") == "11")

    wink.run("clear-data", "history-view")
    wink.wait("(put away)", lambda s: value(s, "shown") == "false")
    wink.run("close-window")
    wink.wait("(this section's window closed)", lambda s: count(s) == first)


@section
def bookmarks_view(wink, web, secure):
    """Bookmarks › Show All Bookmarks (⌥⌘B) shows every bookmark over the page, as Safari's and Chrome's bookmark
    managers do: Wink's own first, then each folder brought from another browser, the latest added first, with a
    search of their addresses and titles. A bookmark opens in the tab (the view goes) or in a new tab behind (it
    stays); Rename… names one in the view's field (Return keeps the name, Escape the one it had); Delete and the
    right-click menu take bookmarks away, with the icon of a site nothing else keeps, and Edit › Undo puts them back.
    It follows the bookmarks as they change, is shown with the History view one at a time, and in a private window
    too."""
    port = web.rsplit(":", 1)[1]
    one, two = (f"http://{host}:{port}" for host in HISTORY_HOSTS)
    sub = f"http://sub.{HISTORY_HOSTS[0]}:{port}"
    a, b, c, e, cotton = f"{one}/hv/a", f"{one}/hv/b", f"{sub}/hv/c", f"{one}/hv/e", f"{two}/hv/cotton"
    x, y, z = f"{two}/hv/x", f"{two}/hv/y", f"{two}/hv/z"
    icon = os.path.join(WORK, "home", "State", "Favicons", f"sub.{HISTORY_HOSTS[0]}.png")

    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def blocks(state):
        return ["browser window:" + block for block in ("\n" + state).split("\nbrowser window:")[1:]]

    def view(state):
        """The Bookmarks view's line, of the window commands go to (or of the one window's block given)."""
        found = lines(window(state), "bookmarks shown=")
        return found[0] if found else ""

    def value(state, name):
        line = " " + view(state)
        return line.split(f" {name}=", 1)[1].split(" ", 1)[0] if f" {name}=" in line else None

    def keys(state):
        found = lines(window(state), "keys=")
        return found[0].split(" ", 1)[0][len("keys="):] if found else None

    def folders(state):
        """[(folder, [(title, address), …]), …] as the view lists them, this section's bookmarks only."""
        line = view(state)
        inside = line.split(" folders=[", 1)[1][:-1] if " folders=[" in line else ""
        found = []
        for folder in inside.split(" | ") if inside else []:
            name, entries = folder.split(": ", 1)
            kept = [tuple(entry.rsplit("=", 1)) for entry in entries.split(" ; ")]
            kept = [(title, url) for title, url in kept if any(host in url for host in HISTORY_HOSTS)]
            if kept:
                found.append((name, kept))
        return found

    def urls(state):
        return [(name, [url for _, url in kept]) for name, kept in folders(state)]

    def title(state, url):
        return next((t for _, kept in folders(state) for t, u in kept if u == url), None)

    def stored(url):
        """Whether the profile's database keeps a bookmark of `url`."""
        database = sqlite3.connect(f"file:{os.path.join(WORK, 'home', 'State', 'history.sqlite')}?mode=ro", uri=True)
        try:
            return database.execute("SELECT COUNT(*) FROM bookmarks WHERE url = ?", (url,)).fetchone()[0] > 0
        finally:
            database.close()

    first = count(wink.state())
    wink.run(f"new-window {a}")
    wink.wait("(a window of this section's own)", lambda s: count(s) == first + 1 and loaded("History a")(s))
    for url, name in ((a, "History a"), (b, "History b"), (c, "History c"), (cotton, "100% Cotton")):
        if url != a:
            wink.run(f"navigate {url}")
            wink.wait(f"(then {name})", loaded(name))
        wink.run("key d cmd")
        check(f"(kept with ⌘D: {name})", eventually(lambda kept=url: stored(kept)), url)
    for url, name, folder in ((x, "Imported X", "Bookmarks bar › Work"), (y, "50% Off", "Other bookmarks"),
                              (z, "Imported Z", "Bookmarks bar")):
        wink.run(f"bookmarks-add {url} | {name} | {folder}")  # (as an import from another browser brings them)

    answer = wink.output("key b cmd alt", "key.txt")
    check("⌥⌘B is Bookmarks › Show All Bookmarks", "item=Show All Bookmarks" in answer, answer)
    state = wink.wait("which shows every bookmark over the page",
                      lambda s: value(s, "shown") == "true" and len(folders(s)) == 4)
    check("...Wink's own first, the latest added first, then each folder brought from another browser, by name",
          urls(state) == [("Bookmarks", [cotton, c, b, a]), ("Bookmarks bar", [z]), ("Bookmarks bar › Work", [x]),
                          ("Other bookmarks", [y])], urls(state))
    check("...with the keys in its search", keys(state) == "search", keys(state))
    listing = wink.output("menu Bookmarks", "menubar.txt").splitlines()
    check("the Bookmarks menu offers to hide it", "Hide Bookmarks" in listing and "Show All Bookmarks" not in listing, listing)

    for text, expected, label in (("%", [cotton, y], 'a "%" is only itself'), ("imported", [z, x], "it searches titles, in any case"),
                                  ("sub.", [c], "and addresses"), ("zzz", [], "nothing found, nothing listed")):
        wink.run(f"bookmarks-view-search {text}")
        wink.wait(f"searching for {text!r}: {label}",
                  lambda s, wanted=expected: [url for _, kept in urls(s) for url in kept] == wanted)
    wink.run("bookmarks-view-search ")
    wink.wait("an empty search lists them all again", lambda s: len(folders(s)) == 4)

    wink.run("history-view")
    wink.wait("the History view takes its place", lambda s: value(s, "shown") == "false" and "history shown=true" in window(s))
    wink.run("bookmarks-view")
    wink.wait("...and gives it back: one at a time", lambda s: value(s, "shown") == "true" and "history shown=false" in window(s))

    listing = wink.output(f"bookmarks-view-menu {a}", "menu.txt").splitlines()
    check("a bookmark's right-click menu", listing == ["Open", "Open in New Tab", "Open in New Window", "-", "Copy Link", "-",
                                                      "Rename…", "Delete"], listing)
    listing = wink.output(f"bookmarks-view-menu {z} {x}", "menu.txt").splitlines()
    check("...and two bookmarks' menu", listing == ["Open 2 Bookmarks in New Tabs", "-", "Delete 2 Bookmarks"], listing)
    wink.run(f"bookmarks-view-menu {b} | Copy Link")
    check("Copy Link copies its address", eventually(lambda: wink.output("copied", "copied.txt").startswith(f"text={b} ")),
          wink.output("copied", "copied.txt"))

    wink.run(f"bookmarks-view-menu {a} | Rename…")
    state = wink.wait("Rename… gives the view's field the bookmark's name, and the keys",
                      lambda s: value(s, "renaming") == a and " draft=History a selected=" in view(s) and keys(s) == "name")
    wink.run("type Harbour Notes")
    wink.wait("(a new name written)", lambda s: " draft=Harbour Notes selected=" in view(s))
    wink.run("key return")
    state = wink.wait("Return keeps it", lambda s: title(s, a) == "Harbour Notes" and value(s, "renaming") == "-")
    check("...the keys back on the list", keys(state) == "list", keys(state))
    wink.run(f"bookmarks-view-menu {x} | Rename…")
    wink.wait("(renaming another)", lambda s: value(s, "renaming") == x and keys(s) == "name")
    wink.run("type Never Kept")
    wink.wait("(a name written)", lambda s: " draft=Never Kept selected=" in view(s))
    wink.run("key escape")
    state = wink.wait("Escape keeps the name it had, and the view", lambda s: value(s, "renaming") == "-" and value(s, "shown") == "true")
    check("...the name as it was", title(state, x) == "Imported X", folders(state))
    wink.run(f"bookmarks-view-menu {x} | Rename…")
    wink.wait("(renaming it again)", lambda s: value(s, "renaming") == x and keys(s) == "name")
    wink.run("type Dropped Name")
    wink.wait("(a name written)", lambda s: " draft=Dropped Name selected=" in view(s))
    wink.run("key y cmd")
    state = wink.wait("the History view coming up while a bookmark is renamed puts this one away",
                      lambda s: value(s, "shown") == "false" and "history shown=true" in window(s))
    check("...the name written not kept, nor made the History view's search",
          "history shown=true query= " in window(state) and title(wink.state(), x) is None, lines(window(state), "keys="))
    check("...the keys in the History view's search", keys(state) == "search", keys(state))
    wink.run("bookmarks-view")
    state = wink.wait("(shown again)", lambda s: value(s, "shown") == "true" and folders(s))
    check("...nor this view's search, the name as it was", value(state, "query") == "" and title(state, x) == "Imported X",
          view(state))

    wink.run(f"bookmarks-view-menu {x} | Delete")
    wink.wait("Delete takes a bookmark away", lambda s: [name for name, _ in folders(s)] == ["Bookmarks", "Bookmarks bar", "Other bookmarks"])
    answer = wink.output("menu-target Edit | Undo", "target.txt")
    check("Edit › Undo says what it undoes", "item=Undo Delete Bookmark " in answer and "valid=true" in answer, answer)
    wink.run("menu-do Edit | Undo")
    state = wink.wait("...and puts it back, in its folder, with its name", lambda s: ("Bookmarks bar › Work", [x]) in urls(s))
    check("...as it was", title(state, x) == "Imported X", folders(state))
    wink.run("menu-do Edit | Redo")
    wink.wait("Redo takes it away again", lambda s: x not in [u for _, kept in urls(s) for u in kept])
    wink.run("menu-do Edit | Undo")
    wink.wait("(and Undo puts it back)", lambda s: ("Bookmarks bar › Work", [x]) in urls(s))
    wink.run(f"bookmarks-view-menu {z} {y} | Delete 2 Bookmarks")
    wink.wait("Delete 2 Bookmarks takes both away", lambda s: [name for name, _ in folders(s)] == ["Bookmarks", "Bookmarks bar › Work"])
    wink.run("menu-do Edit | Undo")
    wink.wait("...and Undo puts both back", lambda s: len(folders(s)) == 4)
    answer = wink.output("menu-target Edit | Undo", "target.txt")
    check("what's left to undo is the renaming", "item=Undo Rename Bookmark " in answer, answer)
    wink.run("menu-do Edit | Undo")
    wink.wait("...which Undo takes back: the name it had", lambda s: title(s, a) == "History a")

    check("(the subdomain's icon is kept)", eventually(lambda: os.path.exists(icon)), icon)
    wink.run("history-view", f"history-view-menu {c} | Delete", "bookmarks-view")
    wink.wait("(its page out of the history)", lambda s: value(s, "shown") == "true")
    check("a site's icon stays while a bookmark of it is kept", os.path.exists(icon), icon)
    wink.run(f"bookmarks-view-menu {c} | Delete")
    wink.wait("(and the bookmark taken away)", lambda s: c not in [u for _, kept in urls(s) for u in kept])
    check("...and goes with it, nothing else of the site left", eventually(lambda: not os.path.exists(icon)), icon)

    wink.run(f"navigate {e}")
    wink.wait("(another page asked for in the window puts it away)", lambda s: value(s, "shown") == "false" and loaded("History e")(s))
    wink.run("bookmarks-view", "key d cmd")
    wink.wait("it follows the bookmarks as they change: ⌘D on the page under it", lambda s: urls(s)[:1] == [("Bookmarks", [e, cotton, b, a])])
    tabs = len(titles(wink.state()))
    wink.run(f"bookmarks-view-open {b} tab")
    wink.wait("⌘-double-click opens a bookmark in a new tab behind, and the view stays",
              lambda s: len(titles(s)) == tabs + 1 and active(s) == "History e" and value(s, "shown") == "true")
    wink.run(f"bookmarks-view-open {cotton}")
    wink.wait("a double-click opens it in the tab, and the view goes", lambda s: value(s, "shown") == "false" and loaded("100% Cotton")(s))

    wink.run(f"private {two}/hv/p")
    wink.wait("(a private window)", lambda s: count(s) == first + 2 and loaded("History p")(s))
    wink.run("bookmarks-view")
    state = wink.wait("a private window shows them too", lambda s: value(s, "shown") == "true" and " private=true" in window(s).splitlines()[0])
    wink.run(f"bookmarks-view-open {b} window")
    wink.wait("Open in New Window there opens a private window",
              lambda s: count(s) == first + 3 and loaded("History b")(s) and " private=true" in window(s).splitlines()[0])
    wink.run("close-window")
    wink.wait("(that window closed, the one with the view in front again)",
              lambda s: count(s) == first + 2 and value(s, "shown") == "true" and " private=true" in window(s).splitlines()[0])
    wink.run(f"bookmarks-view-open {a}")
    wink.wait("...and opens one privately, in its own tab", lambda s: value(s, "shown") == "false" and loaded("History a")(s)
              and " private=true" in window(s).splitlines()[0])
    wink.run("close-window")
    wink.wait("(the private window closed)", lambda s: count(s) == first + 1)

    wink.run("bookmarks-view")
    state = wink.wait("(shown again)", lambda s: value(s, "shown") == "true" and folders(s))
    kept = [u for _, found in urls(state) for u in found]
    wink.run(f"bookmarks-view-menu {' '.join(kept)} | Delete {len(kept)} Bookmarks")
    wink.wait("(this section's bookmarks taken away)", lambda s: folders(s) == [])
    wink.run("key escape")
    state = wink.wait("Escape puts it away", lambda s: value(s, "shown") == "false")
    check("...the keys back on the page", keys(state) in ("page", "window"), keys(state))
    wink.run("close-window")
    wink.wait("(this section's window closed)", lambda s: count(s) == first)


@section
def bookmarks_file(wink, web, secure):
    """File › Import Bookmarks from File… brings bookmarks from a browser Wink can't read on this Mac: any browser's
    bookmarks file (Netscape's, as Firefox, Chrome, Edge and Safari export it), or the .zip of Safari's Export
    Browsing Data to File…. They keep the file's folders, those in none are Wink's own, Safari's Reading List goes to
    Wink's, and links that aren't web addresses stay behind, counted; the Bookmarks view then shows them. File ›
    Export Bookmarks… writes them all as such a file, which comes back as it was; a folder heading's Delete Folder
    takes a folder away, an import's say, and Undo brings it back."""
    from html.parser import HTMLParser
    port = web.rsplit(":", 1)[1]
    one, two = (f"http://{host}:{port}" for host in HISTORY_HOSTS)
    files = os.path.join(WORK, "bookmark-files")
    os.makedirs(files, exist_ok=True)
    database = os.path.join(WORK, "home", "State", "history.sqlite")
    menu_page, bar, deep, other = f"{one}/hv/ff-menu", f"{one}/hv/ff-bar", f"{two}/hv/ff-deep?a=1&b=2", f"{two}/hv/ff-other"
    favourite, loose, later = f"{one}/hv/sf-fav", f"{two}/hv/sf-loose", f"{two}/hv/sf-read"

    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def view(state):
        found = lines(window(state), "bookmarks shown=")
        return found[0] if found else ""

    def value(state, name):
        line = " " + view(state)
        return line.split(f" {name}=", 1)[1].split(" ", 1)[0] if f" {name}=" in line else None

    def notice(state):
        found = lines(window(state), "zoom chip=")
        return found[0].split(" notice=", 1)[1].split(" kept=", 1)[0] if found else "?"

    def ours(url):
        return any(f"//{host}:" in url for host in HISTORY_HOSTS)

    def folders(state):
        """[(folder, [address, …]), …] as the view lists them, this section's bookmarks only."""
        line = view(state)
        inside = line.split(" folders=[", 1)[1][:-1] if " folders=[" in line else ""
        found = []
        for folder in inside.split(" | ") if inside else []:
            name, entries = folder.split(": ", 1)
            urls = ["http" + entry.rsplit("=http", 1)[1] for entry in entries.split(" ; ") if "=http" in entry]
            if [url for url in urls if ours(url)]:
                found.append((name, [url for url in urls if ours(url)]))
        return found

    def query(sql):
        connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
        try:
            return connection.execute(sql).fetchall()
        finally:
            connection.close()

    def stored():
        """This section's bookmarks in the profile's database: {address: (title, folder, added)}."""
        return {url: (title, folder, added) for url, title, folder, added
                in query("SELECT url, title, folder, added FROM bookmarks") if ours(url)}

    def kept(url):
        return stored().get(url, (None, None, 0))

    def shelved():
        return {url: title for url, title in query("SELECT url, title FROM reading_list") if ours(url)}

    def write(name, text, encoding="utf-8"):
        path = os.path.join(files, name)
        with open(path, "wb") as f:
            f.write(text if isinstance(text, bytes) else text.encode(encoding))
        return path

    def imported(path, timeout=20):
        return wink.output(f"bookmarks-import {path}", "bookmarksfile.txt", timeout=timeout).strip()

    def netscape(body):
        return ('<!DOCTYPE NETSCAPE-Bookmark-file-1>\n<META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">\n'
                f"<TITLE>Bookmarks</TITLE>\n<H1>Bookmarks</H1>\n<DL><p>\n{body}\n</DL><p>\n")

    first = count(wink.state())
    wink.run(f"new-window {one}/hv/start")
    wink.wait("(a window of this section's own)", lambda s: count(s) == first + 1 and loaded("History start")(s))
    listing = wink.output("menu File", "menubar.txt").splitlines()
    at = listing.index("Import from Another Browser…") if "Import from Another Browser…" in listing else -1
    check("File › Import Bookmarks from File… and Export Bookmarks…, after Import from Another Browser…",
          at >= 0 and listing[at + 1:at + 3] == ["Import Bookmarks from File…", "Export Bookmarks…"], listing)

    # Firefox's file, as it writes it: its Bookmarks Menu's links at the top, a bookmarklet and a smart folder's query
    # among them, icons, a note with a link of its own, characters written as references.
    firefox = write("firefox.html", f"""<!DOCTYPE NETSCAPE-Bookmark-file-1>
<!-- This is an automatically generated file.
     It will be read and overwritten.
     DO NOT EDIT! -->
<META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
<meta http-equiv="Content-Security-Policy"
      content="default-src 'self'; script-src 'none'; img-src data: *; object-src 'none'"></meta>
<TITLE>Bookmarks</TITLE>
<H1>Bookmarks Menu</H1>

<DL><p>
    <DT><A HREF="{menu_page}" ADD_DATE="1600000000" LAST_MODIFIED="1600000001" ICON_URI="{one}/favicon.ico" ICON="data:image/png;base64,{'A' * 6000}">Fox &amp; Hound &#8212; menu</A>
    <DT><A HREF="javascript:void(document.title='x')" ADD_DATE="1600000000">A bookmarklet</A>
    <DT><A HREF="place:sort=8&amp;maxResults=10" ADD_DATE="1600000000">Most Visited</A>
    <HR>
    <DT><H3 ADD_DATE="1600000000" LAST_MODIFIED="1600000000" PERSONAL_TOOLBAR_FOLDER="true">Bookmarks Toolbar</H3>
    <DL><p>
        <DT><A HREF="{bar}" ADD_DATE="1650000000">Toolbar &lt;one&gt;</A>
        <DT><H3 ADD_DATE="1600000000">Deep &quot;folder&quot;</H3>
        <DL><p>
            <DT><A HREF="{deep.replace('&', '&amp;')}" ADD_DATE="1650000001000">Deep page</A>
        </DL><p>
    </DL><p>
    <DT><H3 ADD_DATE="1600000000" UNFILED_BOOKMARKS_FOLDER="true">Other Bookmarks</H3>
    <DL><p>
        <DT><A HREF="{other}">Other    page
        title</A>
        <DD>Its note, with <A HREF="{two}/hv/not-a-bookmark">a link</A> in it
    </DL><p>
</DL>
""")
    answer = imported(firefox)
    check("a Firefox bookmarks file comes in: its links to web pages, the others (a bookmarklet, a query) counted",
          answer == "imported=4 reading-list=0 skipped=2", answer)
    state = wink.wait("the Bookmarks view shows them, with a word of how many came",
                      lambda s: value(s, "shown") == "true" and notice(s) == "4 bookmarks imported")
    check("...each in the file's folder, Wink's own those in none, by the view's order",
          folders(state) == [("Bookmarks", [menu_page]), ("Bookmarks Toolbar", [bar]), ('Bookmarks Toolbar › Deep "folder"', [deep]),
                             ("Other Bookmarks", [other])], folders(state))
    check("...with their titles as the file wrote them",
          [kept(url)[0] for url in (menu_page, bar, deep, other)] == ["Fox & Hound — menu", "Toolbar <one>", "Deep page",
                                                                         "Other page title"], stored())
    check("...and when each was added, in seconds (one written in milliseconds); now for one with no date",
          kept(menu_page)[2] == 1600000000 and kept(deep)[2] == 1650000001 and abs(kept(other)[2] - time.time()) < 300,
          [kept(url)[2] for url in (menu_page, deep, other)])
    check("...and a note's link isn't one", f"{two}/hv/not-a-bookmark" not in stored(), stored())

    # Safari's export: a .zip of its files, Bookmarks.html among them (a Finder copy's resource file before it); its
    # top has no list of its own, and its Reading List is a folder.
    page = f"""<!DOCTYPE NETSCAPE-Bookmark-file-1>
	<HTML>
	<META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
	<Title>Bookmarks</Title>
	<H1>Bookmarks</H1>
	<DT><H3 FOLDED>Favorites</H3>
	<DL><p>
		<DT><A HREF="{favourite}">Café favourite – Safari</A>
	</DL><p>
	<DT><H3 FOLDED>Bookmarks Menu</H3>
	<DL><p>
	</DL><p>
	<DT><A HREF="{loose}">Loose one</A>
	<DT><H3 FOLDED id="com.apple.ReadingList">Reading List</H3>
	<DL><p>
		<DT><A HREF="{later}">Read me later</A>
	</DL><p>
	</HTML>
"""
    safari = os.path.join(files, "Safari Export.zip")
    with zipfile.ZipFile(safari, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("__MACOSX/._Bookmarks.html", b"\x00\x05\x16\x07" + b"\x00" * 60)
        archive.writestr("History.json", json.dumps({"history": [{"url": f"{one}/hv/never"}]}))
        archive.writestr("Bookmarks.html", page)
    answer = imported(safari)
    check("Safari's export (.zip) comes in: its bookmarks, and its Reading List", answer == "imported=2 reading-list=1 skipped=0", answer)
    check("...a folder of it kept, its loose one Wink's own",
          kept(favourite)[:2] == ("Café favourite – Safari", "Favorites") and kept(loose)[:2] == ("Loose one", ""), stored())
    check("...its Reading List in Wink's Reading List, not among the bookmarks",
          shelved().get(later) == "Read me later" and later not in stored(), shelved())
    plain = os.path.join(files, "Safari Export (stored).zip")
    with zipfile.ZipFile(plain, "w", compression=zipfile.ZIP_STORED) as archive:
        archive.writestr("Safari Export/Bookmarks.html", page)
    before = len(stored())
    answer = imported(plain)
    check("...the same from a .zip that stores it as it is, in a folder; and a second time adds nothing",
          answer == "imported=2 reading-list=1 skipped=0" and len(stored()) == before, (answer, before, len(stored())))

    answer = imported(write("utf16.html", netscape(f'<DT><A HREF="{one}/hv/utf16">Zwölf – UTF-16</A>'), encoding="utf-16"))
    latin = imported(write("latin.html", netscape(f'<DT><A HREF="{one}/hv/latin">Caf\xe9 cr\xe8me</A>'), encoding="cp1252"))
    check("a file in UTF-16, or in Windows' Latin, reads as it was written",
          answer == latin == "imported=1 reading-list=0 skipped=0" and kept(f"{one}/hv/utf16")[0] == "Zwölf – UTF-16"
          and kept(f"{one}/hv/latin")[0] == "Café crème", (answer, latin, stored()))

    nothing = os.path.join(files, "nothing.zip")
    with zipfile.ZipFile(nothing, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("History.json", "{}")
    for path, expected, label in (
            (write("page.html", f"<html><body><a href='{one}/hv/x'>x</a></body></html>"), "failed=not-bookmarks",
             "a web page isn't a bookmarks file: its links don't come in"),
            (nothing, "failed=not-bookmarks", "nor is a .zip with no Bookmarks.html"),
            (write("broken.zip", b"PK\x03\x04" + b"\x00" * 40), "failed=unreadable", "a broken .zip can't be read"),
            (os.path.join(files, "nowhere.html"), "failed=unreadable", "nor a file that isn't there"),
            (write("bookmarklet.html", netscape('<DT><A HREF="javascript:alert(1)">Only a bookmarklet</A>')),
             "imported=0 reading-list=0 skipped=1", "a file of bookmarklets only brings nothing")):
        answer = imported(path)
        check(label, answer == expected, answer)
    check("(nothing came in from those)", f"{one}/hv/x" not in stored(), stored())

    started = time.time()
    many = "\n".join(f'<DT><A HREF="{one}/bulk/{n}" ADD_DATE="{1600000000 + n}">Bulk {n}</A>' for n in range(2000))
    answer = imported(write("bulk.html", netscape(f"<DT><H3>Bulk import</H3>\n<DL><p>\n{many}\n</DL><p>")), timeout=60)
    took = time.time() - started
    check("two thousand bookmarks come in at once", answer == "imported=2000 reading-list=0 skipped=0", (answer, took))
    check("...in a moment", took < 20, took)

    listing = wink.output("bookmarks-view-folder-menu Bulk import", "menu.txt").splitlines()
    check("a folder heading's right-click menu offers to delete it", listing == ["Open in New Tabs", "-", "Delete Folder"],
          listing)
    wink.run("bookmarks-view-folder-menu Bulk import | Delete Folder")
    check("Delete Folder takes the import away in one go", eventually(lambda: not any("/bulk/" in url for url in stored()), timeout=20),
          sum("/bulk/" in url for url in stored()))
    answer = wink.output("menu-target Edit | Undo", "target.txt")
    check("...Edit › Undo says so", "item=Undo Delete Folder " in answer and "valid=true" in answer, answer)
    wink.run("menu-do Edit | Undo")
    check("...and puts it all back", eventually(lambda: sum("/bulk/" in url for url in stored()) == 2000, timeout=20),
          sum("/bulk/" in url for url in stored()))
    wink.run("bookmarks-view-folder-menu Bookmarks Toolbar | Delete Folder")
    state = wink.wait("a folder's folders go with it", lambda s: bar not in stored() and deep not in stored())
    check("...and nothing else", other in stored() and menu_page in stored(), stored())
    wink.run("menu-do Edit | Undo")
    check("...Undo puts them back in their folders", eventually(lambda: kept(bar)[1] == "Bookmarks Toolbar"
                                                                and kept(deep)[1] == 'Bookmarks Toolbar › Deep "folder"'), stored())

    exported = os.path.join(files, "Wink Bookmarks.html")
    answer = wink.output(f"bookmarks-export {exported}", "bookmarksfile.txt").strip()
    total = query("SELECT COUNT(*) FROM bookmarks")[0][0]
    check("File › Export Bookmarks… writes them all", answer == f"exported={total}", (answer, total))
    with open(exported, encoding="utf-8") as f:
        text = f.read()

    class Reader(HTMLParser):
        def __init__(self):
            super().__init__(convert_charrefs=True)
            self.path, self.pending, self.inside, self.text, self.attributes = [], None, None, "", {}
            self.links, self.bars = [], []

        def handle_starttag(self, tag, attributes):
            if tag == "dl":
                self.path.append(self.pending)
                self.pending = None
            elif tag in ("h3", "a"):
                self.inside, self.text, self.attributes = tag, "", dict(attributes)

        def handle_endtag(self, tag):
            if tag == "dl" and self.path:
                self.path.pop()
            elif tag == self.inside == "h3":
                self.pending, self.inside = self.text, None
                if "personal_toolbar_folder" in self.attributes:
                    self.bars.append((len([name for name in self.path if name]), self.text))
            elif tag == self.inside == "a":
                self.links.append((tuple(name for name in self.path if name), self.text, self.attributes.get("href"),
                                   self.attributes.get("add_date")))
                self.inside = None

        def handle_data(self, data):
            if self.inside:
                self.text += data

    reader = Reader()
    reader.feed(text)
    found = {href: (path, title, added) for path, title, href, added in reader.links if href and ours(href)}
    check("...as a bookmarks file any browser imports", text.startswith("<!DOCTYPE NETSCAPE-Bookmark-file-1>")
          and len(found) == len(stored()), (text[:60], len(found), len(stored())))
    check("...Wink's own at its top, each folder as it was, titles and dates kept",
          found.get(menu_page) == ((), "Fox & Hound — menu", "1600000000")
          and found.get(deep) == (("Bookmarks Toolbar", 'Deep "folder"'), "Deep page", "1650000001")
          and found.get(favourite, ((),))[0] == ("Favorites",), [found.get(url) for url in (menu_page, deep, favourite)])
    check("...written as HTML writes them", "Toolbar &lt;one&gt;</A>" in text and "ff-deep?a=1&amp;b=2" in text
          and 'Deep &quot;folder&quot;</H3>' in text)
    check("...the bar's folder marked for another browser's bar, once", len(reader.bars) == 1 and reader.bars[0][0] == 0, reader.bars)
    check("...and the Reading List not among them", later not in found, sorted(found))

    snapshot = stored()
    for folder in ("Bulk import", "Bookmarks Toolbar", "Other Bookmarks", "Favorites"):
        wink.run(f"bookmarks-view-folder-menu {folder} | Delete Folder")
    check("(the folders taken away)", eventually(lambda: all(folder == "" for _, folder, _ in stored().values()), timeout=20),
          len(stored()))
    owned = sorted(stored())
    wink.run(f"bookmarks-view-menu {' '.join(owned)} | Delete {len(owned)} Bookmarks")
    check("(and Wink's own: none of this section's left)", eventually(lambda: not stored()), stored())
    answer = imported(exported, timeout=60)
    restored = stored()
    check("the exported file comes back as it was: each bookmark, its folder, its title",
          answer.startswith("imported=") and {url: entry[:2] for url, entry in restored.items()} == {url: entry[:2] for url, entry in snapshot.items()},
          (answer, set(snapshot) ^ set(restored)))
    check("...and when it was added, to the second", all(abs(restored[url][2] - snapshot[url][2]) < 1 for url in snapshot if url in restored),
          [(url, restored[url][2], snapshot[url][2]) for url in snapshot if url in restored and abs(restored[url][2] - snapshot[url][2]) >= 1][:3])

    for folder in ("Bulk import", "Bookmarks Toolbar", "Other Bookmarks", "Favorites"):
        wink.run(f"bookmarks-view-folder-menu {folder} | Delete Folder")
    check("(the folders taken away again)", eventually(lambda: all(folder == "" for _, folder, _ in stored().values()), timeout=20),
          len(stored()))
    owned = sorted(stored())
    wink.run(f"bookmarks-view-menu {' '.join(owned)} | Delete {len(owned)} Bookmarks")
    check("(this section's bookmarks taken away)", eventually(lambda: not stored()), stored())
    wink.run(f"navigate {later}")
    wink.wait("(the page kept for later)", loaded("History sf-read"))
    wink.run("menu-pick Bookmarks | Remove from Reading List")
    check("(and off the Reading List)", eventually(lambda: not shelved()), shelved())
    wink.run("close-window")
    wink.wait("(this section's window closed)", lambda s: count(s) == first)


@section
def bookmarks_folders(wink, web, secure):
    """The Bookmarks menu lists Wink's own bookmarks, then each folder as a menu of its own, as Safari's and Chrome's
    do: the folders in it, its bookmarks, and Open in New Tabs, which opens its bookmarks and its folders' in tabs
    after the one in front, the first of them in front (a folder heading's, in the Bookmarks view, all behind it, the
    view staying); the first ten load at once, the rest when first shown. Bookmarks › Bookmark All Tabs… keeps a
    window's pages in a new folder, in the order of their tabs, under the name asked for; a page that is a bookmark
    already stays where it is (a page is kept once), so no folder empties."""
    port = web.rsplit(":", 1)[1]
    one, two = (f"http://{host}:{port}" for host in HISTORY_HOSTS)
    database = os.path.join(WORK, "home", "State", "history.sqlite")
    own, work = f"{one}/hv/own1", f"{two}/hv/w1"
    other, third, fourth, fifth = (f"{two}/hv/b{n}" for n in range(2, 6))
    trip = [f"{two}/hv/t{n}" for n in range(1, 13)]
    food = [f"{one}/hv/f1", f"{one}/hv/f2"]
    deep = f"{one}/hv/d1"

    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def menu(path):
        return wink.output(f"menu {path}", "menubar.txt").splitlines()

    def tabs(state):
        return lines(window(state), "tab ")

    def address(line):
        return line.rsplit(" ", 1)[1]

    def field(line, name):
        return line.split(f" {name}=", 1)[1].split(" ", 1)[0] if f" {name}=" in line else None

    def tab_title(line):
        return line.split(" title=", 1)[1].split(" owner=", 1)[0]

    def view(state):
        found = lines(window(state), "bookmarks shown=")
        return found[0] if found else ""

    def notice(state):
        found = lines(window(state), "zoom chip=")
        return found[0].split(" notice=", 1)[1].split(" kept=", 1)[0] if found else "?"

    def query(sql, args=()):
        connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
        try:
            return connection.execute(sql, args).fetchall()
        finally:
            connection.close()

    def kept(url):
        """(title, folder) of the bookmark of `url`, or None."""
        found = query("SELECT title, folder FROM bookmarks WHERE url = ?", (url,))
        return found[0] if found else None

    def in_folder(folder):
        """The addresses in `folder`, the latest added first (as the menu and the view list them)."""
        return [row[0] for row in query("SELECT url FROM bookmarks WHERE folder = ? ORDER BY added DESC, url", (folder,))]

    first = count(wink.state())
    wink.run(f"new-window {one}/hv/start")
    wink.wait("(a window of this section's own)", lambda s: count(s) == first + 1 and loaded("History start")(s))
    listed = menu("Bookmarks")
    check("Bookmarks › Bookmark All Tabs…, after Bookmark This Page; not with one page open",
          listed[:3] == ["Bookmark This Page", "Bookmark All Tabs… (off)", "Show All Bookmarks"], listed[:4])

    # Wink's own, and folders brought from another browser: Trip (and its Food), Work, and Deep, with bookmarks
    # only in its folder Er. One at a time, so that they were added in this order (the latest listed first).
    wink.run(f"bookmarks-add {own} | Own one | ")
    for n, url in enumerate(trip, 1):
        wink.run(f"bookmarks-add {url} | Trip {n} | Trip")
    for n, url in enumerate(food, 1):
        wink.run(f"bookmarks-add {url} | Food {n} | Trip › Food")
    wink.run(f"bookmarks-add {work} | Work page | Work", f"bookmarks-add {deep} | Deep page | Deep › Er")
    check("(they are kept)", eventually(lambda: len(in_folder("Trip")) == 12 and kept(deep) is not None),
          (len(in_folder("Trip")), kept(deep)))

    listed = menu("Bookmarks")
    mine = [line for line in listed if line in ("Own one", "Deep", "Trip", "Work")]
    check("the Bookmarks menu lists Wink's own, then each folder (one with only folders in it too), by name",
          mine == ["Own one", "Deep", "Trip", "Work"], listed)
    listed = menu("Bookmarks | Trip")
    check("...a folder's menu: the folders in it, its bookmarks, the latest first, then Open in New Tabs",
          listed == ["Food"] + [f"Trip {n}" for n in range(12, 0, -1)] + ["-", "Open in New Tabs"], listed)
    listed = menu("Bookmarks | Trip | Food")
    check("...and a folder's in it", listed == ["Food 2", "Food 1", "-", "Open in New Tabs"], listed)
    listed = menu("Bookmarks | Deep")
    check("...one with only a folder in it", listed == ["Er", "-", "Open in New Tabs"], listed)
    # (First a ⌘-click of no consequence, low in the sidebar: the last event AppKit has. An item chosen without a
    # click of its own, as the driver, VoiceOver or Voice Control chooses one, takes no ⌘ from it.)
    wink.run("click 120 700 cmd")
    time.sleep(1.2)
    alone = len(tabs(wink.state()))
    wink.run("menu-pick Bookmarks | Work | Work page")
    wink.wait("choosing a bookmark in a folder's menu opens it here", loaded("History w1"))
    check("...in this tab, whatever click came last", len(tabs(wink.state())) == alone, tabs(wink.state()))

    # Open in New Tabs, from the menu: the folder's bookmarks and its folders', after the tab in front.
    before = [address(line) for line in tabs(wink.state())]
    wink.run("menu-pick Bookmarks | Trip | Open in New Tabs")
    expected = in_folder("Trip") + in_folder("Trip › Food")
    state = wink.wait("Open in New Tabs opens the folder's bookmarks and its folders' in tabs, the first in front",
                      lambda s: len(tabs(s)) == len(before) + 14 and loaded("History t12")(s))
    now = [address(line) for line in tabs(state)]
    at = now.index(work) + 1
    check("...after the tab that was in front, in the folder's order", now[at:at + 14] == expected, (now, expected))
    opened = tabs(state)[at:at + 14]
    check("...the first ten loading at once",
          all(field(line, "asleep") == "false" for line in opened[:10]), [field(line, "asleep") for line in opened])
    check("...the rest when first shown, named by their bookmarks meanwhile",
          [(field(line, "asleep"), tab_title(line)) for line in opened[10:]]
          == [("true", "Trip 2"), ("true", "Trip 1"), ("true", "Food 2"), ("true", "Food 1")],
          [(field(line, "asleep"), tab_title(line)) for line in opened[10:]])
    wink.run("select 8")  # (the last tab)
    wink.wait("...as one is", loaded("History f1"))

    # From a folder heading of the Bookmarks view: all behind the tab in front, the view staying.
    wink.run("bookmarks-view")
    state = wink.wait("(the Bookmarks view)", lambda s: " shown=true " in " " + view(s) + " ")
    in_front = active(state)
    listed = wink.output("bookmarks-view-folder-menu Work", "menu.txt").splitlines()
    check("a folder heading's menu in the Bookmarks view offers Open in New Tabs",
          listed == ["Open in New Tabs", "-", "Delete Folder"], listed)
    listed = wink.output("bookmarks-view-folder-menu", "menu.txt").splitlines()
    check("...Wink's own heading too, with no folder to delete", listed == ["Open in New Tabs"], listed)
    count_before = len(tabs(state))
    wink.run("bookmarks-view-folder-menu Deep | Open in New Tabs")
    state = wink.wait("...which opens them behind the tab in front, the view staying",
                      lambda s: len(tabs(s)) == count_before + 1 and active(s) == in_front
                      and " shown=true " in " " + view(s) + " ")
    check("...(a folder's folders' too)", deep in [address(line) for line in tabs(state)], tabs(state)[-3:])
    wink.run("bookmarks-view")

    # Bookmark All Tabs… in this window, whose pages are all bookmarks now: nothing moves, so no folder empties.
    answer = wink.output("bookmark-all-tabs Saved", "bookmarkalltabs.txt")
    check("Bookmark All Tabs… where every page is a bookmark already keeps nothing", answer == "none", answer)
    wink.wait("...and says so", lambda s: "These pages are all bookmarks already" in notice(s))
    check("...the folders they came from keep them", len(in_folder("Trip")) == 12 and in_folder("Work") == [work],
          (in_folder("Trip"), in_folder("Work")))

    # A window with a page of Wink's own bookmarks, two that aren't bookmarks, a new tab and a page again.
    wink.run(f"new-window {own}")
    wink.wait("(another window, with a page of Wink's own bookmarks)",
              lambda s: count(s) == first + 2 and loaded("History own1")(s))
    for url, title in ((other, "History b2"), (third, "History b3")):
        wink.run(f"open {url}")
        wink.wait(f"(and {title})", loaded(title))
    wink.run("open")
    wink.wait("(a new tab)", lambda s: active(s) == "New Tab")
    wink.run(f"open {other}")
    wink.wait("(a page again)", lambda s: loaded("History b2")(s) and len(tabs(s)) == 5)
    listed = menu("Bookmarks")
    check("with pages open, Bookmark All Tabs… can be chosen", "Bookmark All Tabs…" in listed, listed[:4])
    answer = wink.output("bookmark-all-tabs Reading pile", "bookmarkalltabs.txt")
    check("it keeps the window's pages that aren't bookmarks yet in the folder named",
          answer == "folder=Reading pile added=2", answer)
    check("...each once, in the order of their tabs, named as their tabs are",
          [(url, kept(url)) for url in in_folder("Reading pile")]
          == [(other, ("History b2", "Reading pile")), (third, ("History b3", "Reading pile"))], in_folder("Reading pile"))
    check("...a page that was a bookmark already stays where it was", kept(own) == ("Own one", ""), kept(own))
    wink.wait("...and it says how many, and how many were already",
              lambda s: "2 tabs bookmarked in “Reading pile”; 1 was already" in notice(s))
    answer = wink.output("bookmark-all-tabs", "bookmarkalltabs.txt")
    check("(once they all are, there is nothing more to keep)", answer == "none", answer)
    wink.run(f"open {fourth}")
    wink.wait("(a page that isn't a bookmark)", loaded("History b4"))
    offered = wink.output("bookmark-all-tabs", "bookmarkalltabs.txt")
    check("with no name, it goes into a folder for the day", offered.startswith("folder=Tabs from ")
          and offered.endswith(" added=1"), offered)
    wink.run(f"open {fifth}")
    wink.wait("(and another)", loaded("History b5"))
    again = wink.output("bookmark-all-tabs", "bookmarkalltabs.txt")
    day = offered[len("folder="):-len(" added=1")]
    check("...and the next time, into another of that name, numbered", again == f"folder={day} (2) added=1",
          (offered, again))
    wink.run("close-window")

    # Cleanup: this section's bookmarks, and its windows.
    for folder in ("Reading pile", day, f"{day} (2)", "Trip", "Work", "Deep"):
        wink.run(f"bookmarks-view-folder-menu {folder} | Delete Folder")
    wink.run(f"bookmarks-view-menu {own} | Delete")
    check("(this section's bookmarks taken away)",
          eventually(lambda: query("SELECT COUNT(*) FROM bookmarks WHERE url LIKE '%/hv/%'")[0][0] == 0),
          query("SELECT url, folder FROM bookmarks WHERE url LIKE '%/hv/%'"))
    wink.run("close-window")
    wink.wait("(this section's windows closed)", lambda s: count(s) == first)


@section
def search_suggestions(wink, web, secure):
    """Search suggestions while typing (Settings › Privacy) are off at first; on, the search engine's suggestions for what would be searched come under it, asked with no cookies, never for an address or from a private window."""
    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def rows(state, where="address"):
        line = address(state) if where == "address" else (lines(state, "commandbar ") or [""])[0]
        part = line.split(" rows=", 1)[1] if " rows=" in line else "[]"
        return json.loads(part.split(" dropdown=", 1)[0] if where == "address" else part)

    def summary(state):
        return (lines(state, "suggestions ") or [""])[0]

    def asked(text=None):
        return [q for q, *_ in Site.suggested if text is None or q == text]

    def typing(text):
        """Text typed afresh into the address bar."""
        wink.run("address", "address-type " + text)

    first = count(wink.state())
    Site.suggested.clear()
    Site.suggest_hold.clear()
    wink.run(f"suggest-url {web}/suggest?q=%s")  # (the search engine stands in here, so nothing goes out)
    wink.run(f"navigate {web}/article")
    wink.wait("(a page whose site keeps a cookie, at the address suggestions are asked)",
              lambda s: "loading=false" in front(s) and "/article" in front(s))

    # Off at first: what is typed stays on this Mac.
    typing("quokka")
    state = wink.wait("off at first, the address bar offers to search for what was typed",
                      lambda s: rows(s)[:1] == ["search:quokka"])
    time.sleep(0.8)
    state = wink.state()
    check("...and no suggestion of the engine's", not any(row.startswith("suggestion:") for row in rows(state)), rows(state))
    check("...for nothing was asked", asked() == [] and "on=false asked=0 " in summary(state), (asked(), summary(state)))

    # On: the engine's suggestions, under the search for what was typed.
    wink.run("search-suggestions on")
    typing("quokka")
    state = wink.wait("on, the engine's suggestions come under the search for what was typed",
                      lambda s: rows(s)[:5] == ["search:quokka", "suggestion:quokka one", "suggestion:quokka two",
                                                "suggestion:quokka three", "suggestion:quokka four"])
    check("...not what was typed, nor one twice, one that turns its text, one too long or over two lines; four at most",
          [row for row in rows(state) if row.startswith("suggestion:")]
          == ["suggestion:quokka one", "suggestion:quokka two", "suggestion:quokka three", "suggestion:quokka four"],
          rows(state))
    check("...with Ask Winky still last", rows(state)[-1] == "ask:quokka" and len(rows(state)) <= 7, rows(state))
    check("the text was asked once, as typing paused, not once a letter", asked() == ["quokka"], asked())
    _, cookie, agent, languages, referer = Site.suggested[0]
    check("...with no cookie, though the site keeps one, and no Referer", cookie is None and referer is None,
          (cookie, referer))
    check("...as the browser asks for pages (its user agent and languages)",
          "Chrome/" in agent and "CFNetwork" not in agent and languages == "en-US,fr-FR;q=0.9,de-DE;q=0.8",
          (agent, languages))
    check("(the driver counts it too)", "on=true asked=1 kept=1" in summary(state), summary(state))

    wink.run("address-key down", "address-key down", "address-key enter")
    wink.wait("choosing one searches for it (here it goes nowhere: the test's resolver)",
              lambda s: " https://duckduckgo.com/?q=quokka%20two" in s)

    typing("quokka")
    state = wink.wait("the answer is kept: typed again, the suggestions are there at once",
                      lambda s: "suggestion:quokka one" in rows(s), timeout=3)
    time.sleep(0.5)
    check("...and nothing is asked again", asked() == ["quokka"], asked())

    # Never an address, nor very long text.
    for text in ("quokka.test", "localhost:8080", f"{web}/page/quokka", "https://quokka.example/burrow?q=1",
                 ("quokka " * 15).strip(), "quokka@burrow.example", "write to quokka@burrow.example",
                 "mailto:quokka@burrow.example", "tel:+352621000000"):
        typing(text)
        wink.wait(f"(typed: {text[:40]})", lambda s, text=text: f" text={text} " in address(s) and rows(s))
    time.sleep(0.8)
    check("an address is never asked about, nor text over 100 characters, an email address or a mailto: or tel: link",
          asked() == ["quokka"], asked())

    # An answer for text typed over since never shows.
    typing("held")
    check("(a question that takes its time)", eventually(lambda: asked("held") == ["held"], 5), asked())
    wink.run("address-type x")
    state = wink.wait("the text typed on is asked about, and its answer shows",
                      lambda s: "suggestion:heldx one" in rows(s))
    Site.suggest_hold.set()
    time.sleep(1.0)
    state = wink.state()
    check("...and the late answer for the text before it never does",
          [row for row in rows(state) if row.startswith("suggestion:")][:1] == ["suggestion:heldx one"], rows(state))

    # Nor one that comes once the suggestions were sent away.
    Site.suggest_hold.clear()
    typing("held")
    check("(another question that takes its time)", eventually(lambda: asked("held") == ["held", "held"], 5), asked())
    wink.run("address-key escape")
    wink.wait("Escape puts the address back", lambda s: "dropdown=hidden" in address(s))
    Site.suggest_hold.set()
    time.sleep(1.0)
    state = wink.state()
    check("...and the answer coming after it shows nothing", "dropdown=hidden" in address(state)
          and not any(row.startswith("suggestion:") for row in rows(state)), address(state))
    wink.run("address-key escape")

    # An answer that isn't one shows nothing, and a redirect isn't followed.
    for text in ("broken", "fail", "huge", "moved"):
        typing(text)
        check(f"(asked about “{text}”)", eventually(lambda text=text: text in asked(), 5), asked())
        time.sleep(0.6)
        state = wink.state()
        check(f"an answer that is {'no list' if text == 'broken' else 'a failure' if text == 'fail' else 'too big' if text == 'huge' else 'a redirect'} adds no rows",
              rows(state)[:1] == [f"search:{text}"]
              and not any(row.startswith("suggestion:") for row in rows(state)), rows(state))
    check("...and the redirect wasn't followed", "elsewhere" not in asked(), asked())
    wink.run("address-key escape", "address-key escape")

    # The command bar has them too.
    wink.run("commandbar", "query wombat")
    state = wink.wait("the command bar shows them too",
                      lambda s: rows(s, "commandbar")[:3] == ["search:wombat", "suggestion:wombat one",
                                                               "suggestion:wombat two"])
    check("...asked once", asked("wombat") == ["wombat"], asked())
    check("no question carried a cookie: not the site's, nor the one the engine's answers set, nor a Referer",
          all(cookie is None and referer is None for _, cookie, _, _, referer in Site.suggested),
          [(q, cookie, referer) for q, cookie, _, _, referer in Site.suggested if cookie or referer])
    wink.run("hide-commandbar")

    # A private window never asks, nor shows what was asked before.
    wink.run(f"private {web}/page/burrow")
    wink.wait("(a private window)", lambda s: "private=true" in s and loaded("Page burrow")(s))
    before = len(asked())
    typing("quokka")
    wink.wait("(typed in it)", lambda s: rows(s)[:1] == ["search:quokka"])
    typing("platypus")
    wink.wait("(and something new)", lambda s: rows(s)[:1] == ["search:platypus"])
    time.sleep(0.8)
    state = wink.state()
    check("a private window shows no suggestions, not even those kept",
          not any(row.startswith("suggestion:") for row in rows(state)), rows(state))
    check("...and asks nothing", len(asked()) == before, asked())
    wink.run("address-key escape", "address-key escape", "close-window")
    wink.wait("(the private window closed)", lambda s: count(s) == first)
    wink.run(f"window {first - 1}")

    # Clearing browsing data forgets the answers kept, as does turning suggestions off.
    wink.run(f"clear-data since {time.time():.0f}")
    state = wink.wait("Clear Browsing Data forgets the answers kept", lambda s: " kept=0" in summary(s))
    typing("quokka")
    wink.wait("...so the text is asked about afresh", lambda s: "suggestion:quokka one" in rows(s))
    check("(asked a second time)", asked("quokka") == ["quokka", "quokka"], asked())
    wink.run("address-key escape", "address-key escape")

    # An answer that comes once browsing data was cleared is neither kept nor shown.
    Site.suggest_hold.clear()
    typing("held")
    check("(a question that takes its time, once more)", eventually(lambda: asked("held") == ["held"] * 3, 5), asked())
    wink.run(f"clear-data since {time.time():.0f}")
    wink.wait("(cleared while it was asked: nothing kept)", lambda s: " kept=0" in summary(s))
    Site.suggest_hold.set()
    time.sleep(1.0)
    state = wink.state()
    check("an answer that comes after Clear Browsing Data is neither kept nor shown",
          " kept=0" in summary(state) and not any(row.startswith("suggestion:") for row in rows(state)),
          (summary(state), rows(state)))
    wink.run("address-key escape", "address-key escape")
    typing("quokka")
    wink.wait("(asked afresh, and kept)", lambda s: "suggestion:quokka one" in rows(s) and " kept=1" in summary(s))
    wink.run("address-key escape", "address-key escape", "search-suggestions off")
    state = wink.wait("turning them off forgets them too", lambda s: "on=false" in summary(s) and " kept=0" in summary(s))
    before = len(asked())
    typing("quokka")
    wink.wait("(typed once more)", lambda s: rows(s)[:1] == ["search:quokka"])
    time.sleep(0.8)
    state = wink.state()
    check("...and off, nothing shows or is asked", len(asked()) == before
          and not any(row.startswith("suggestion:") for row in rows(state)), (asked(), rows(state)))

    # Cleanup.
    wink.run("address-key escape", "address-key escape", "suggest-url")


@section
def answers(wink, web, secure):
    """Sums and unit conversions are answered in the address bar as they're typed, worked out on this Mac (nothing is
    asked of the search engine for them): the answer comes right under the row that searches, so Return still searches,
    and the engine's suggestions come under the answer. Choosing it copies the number alone (the test copy's own board)
    and says so for a moment, the page left as it was and the keys back on it. Numbers are read and written the Mac's
    way (where a comma is the decimal mark, "2,5" and "1.000"; "2.5" is read there too). Plain numbers, dates, phone and
    book numbers, addresses and versions get no answer, nor does what has no finite answer, nor very long text. The
    command bar and a private window answer too."""
    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def rows(state, where="address"):
        line = address(state) if where == "address" else (lines(state, "commandbar ") or [""])[0]
        part = line.split(" rows=", 1)[1] if " rows=" in line else "[]"
        return json.loads(part.split(" dropdown=", 1)[0] if where == "address" else part)

    def notice(state):
        found = lines(window(state), "zoom chip=")
        return found[0].split(" notice=", 1)[1].split(" kept=", 1)[0] if found else "?"

    def keys(state):
        found = lines(window(state), "first responder=")
        return found[0].split(" of=", 1)[1].split(" ", 1)[0] if found else "?"

    def copied():
        return wink.output("copied", "copied.txt").split(" types=", 1)[0]

    def typing(text):
        """Text typed afresh into the address bar."""
        wink.run("address", "address-type " + text)

    def answered(texts, locale):
        """Each text's answer as the address bar works it out, with numbers `locale`'s way."""
        wink.run(f"answer-locale {locale}")
        path = os.path.join(DEBUG, "answers-in.txt")
        with open(path, "w") as f:
            f.write("\n".join(texts))
        return dict(zip(texts, wink.output(f"answers {path}", "answers.txt").split("\n")))

    def wrong(expected, found):
        return {text: (want, found.get(text)) for text, want in expected.items() if found.get(text) != want}

    # What is worked out, and how it's written (the United States' way with numbers).
    sums = {
        "2+2": "4|4", "2 + 2 * 3": "8|8", "(2+2)*3": "12|12", "2^10": "1,024|1024", "2**10": "1,024|1024",
        "2^3^2": "512|512", "-2^2": "-4|-4", "2^-1": "0.5|0.5", "15% of 80": "12|12", "80 + 15%": "92|92",
        "80 - 15%": "68|68", "80 * 15%": "12|12", "10!": "3,628,800|3628800", "0!": "1|1", "1/3": "0.3333333333|0.3333333333",
        "0.1+0.2": "0.3|0.3", "sqrt(16)": "4|4", "sqrt 16 + 9": "13|13", "√16": "4|4", "sin(30°)": "0.5|0.5",
        "sin(pi)": "0|0", "ln(e)": "1|1", "log 1000": "3|3", "log2(8)": "3|3", "2(3+4)": "14|14", "(1+2)(3+4)": "21|21",
        "2pi*3": "18.84955592|18.84955592", "3x4": "12|12", "6×7": "42|42", "8÷2": "4|4", "5−3": "2|2", "10 mod 3": "1|1",
        "-7 mod 3": "2|2", "2^40": "1,099,511,627,776|1099511627776", "2^1000": "1.071508607E301|1.071508607E301",
        "1e3*2": "2,000|2000", "1,000*3": "3,000|3000", "2,5*4": "10|10", "1,234.5+0.5": "1,235|1235", "2+2=": "4|4",
        "=2+2": "4|4", "abs -4": "4|4", "round(2.5)": "3|3", "floor(-2.5)": "-3|-3", "e+1": "3.718281828|3.718281828",
        "80 + -15%": "68|68",
    }
    found = answered(list(sums), "en_US")
    check("sums are worked out: + − × ÷, powers right to left, % (80 + 15% adds 15% of 80), !, mod, functions, "
          "pi and e, side by side (2(3+4)), = before or after", not wrong({t: "calculation|" + a for t, a in sums.items()}, found),
          wrong({t: "calculation|" + a for t, a in sums.items()}, found))
    conversions = {
        "10 km in mi": "6.21371 mi|6.21371", "10km→mi": "6.21371 mi|6.21371", "1 mile to km": "1.60934 km|1.60934",
        "100 f in c": "37.7778°C|37.7778", "72°F to °C": "22.2222°C|22.2222", "-40 c in f": "-40°F|-40",
        "0 K in C": "-273.15°C|-273.15", "1 cup in ml": "236.588 mL|236.588", "1 l in cups": "4.22675 cups|4.22675",
        "1 cup as tbsp": "16 tbsp|16", "5 in in cm": "12.7 cm|12.7", "10 cm in in": "3.93701 in|3.93701",
        "6' in cm": "182.88 cm|182.88", "1 kg in lb": "2.20462 lb|2.20462", "100 kmh in mph": "62.1371 mph|62.1371",
        "1 acre in m2": "4,046.86 m²|4046.86", "90 minutes in hours": "1.5 h|1.5", "1 day in hours": "24 h|24",
        "2 weeks in days": "14 days|14", "1 GB in MB": "1,000 MB|1000", "1 Gb in MB": "125 MB|125",
        "1 GiB in MiB": "1,024 MiB|1024", "500 kcal in kJ": "2,092 kJ|2092", "1 atm in psi": "14.6959 psi|14.6959",
        "180 deg in rad": "3.14159 rad|3.14159", "30 mpg in l/100km": "7.84049 L/100 km|7.84049",
        "1/2 cup in ml": "118.294 mL|118.294", "1 imperial gallon in l": "4.54609 L|4.54609", "1 in. in cm": "2.54 cm|2.54",
        "8 fl oz in cups": "1 cup|1", "1 gal in qt": "4 qt|4", "3 tsp in tbsp": "1 tbsp|1", "16 oz in lb": "1 lb|1",
        "1 st in lb": "14 lb|14", "1 knot in km/h": "1.852 km/h|1.852",
    }
    found = answered(list(conversions), "en_US")
    check("units are converted: lengths, weights, temperatures, US cups and gallons (and imperial), speeds, areas, times, "
          "file sizes (a GB is 1000 MB, a GiB 1024 MiB), energy, pressure, angles and fuel use",
          not wrong({t: "conversion|" + a for t, a in conversions.items()}, found),
          wrong({t: "conversion|" + a for t, a in conversions.items()}, found))
    nothing = ["42", "-5", "pi", "2pi", "(5)", "100%", "1 2", "2+", "((1+2)", "1/0", "0/0", "sqrt(-1)", "2^5000", "171!",
               "tan(90°)", "2020-12-13", "13/12/2026", "555-123-4567", "978-3-16-148410-0", "192.168.1.1", "1.2.3",
               "localhost:8080", "example.com", "C++", "1+1=2", "10 usd in eur", "10 km in kg", "1 in 3", "top 10 to do",
               "c to f", "10 km", "1.2.3*2", "1,2,3*2", "1 2+3", "2 of 3", "99999999999!", "2" + "+2" * 80]
    found = answered(nothing, "en_US")
    check("a plain number, a constant, what isn't finished or has no finite answer, a date, a phone or book number, "
          "an address or a version, money, units of two kinds, and text over 160 characters get none",
          all(found.get(text) == "none" for text in nothing), {t: a for t, a in found.items() if a != "none"})
    mac = {
        "2,5*4": "calculation|10|10", "2.5*4": "calculation|10|10", "1.000*3": "calculation|3.000|3000",
        "1,000*3": "calculation|3|3", "1.234,5+0,5": "calculation|1.235|1235", "1/3": "calculation|0,3333333333|0,3333333333",
        "2^40": "calculation|1.099.511.627.776|1099511627776", "1,5 km in m": "conversion|1.500 m|1500",
        "10 km in mi": "conversion|6,21371 mi|6,21371",
    }
    found = answered(list(mac), "de_DE")
    check("where a comma is the decimal mark, numbers are read and written so, and 2.5 is still read",
          not wrong(mac, found), wrong(mac, found))

    # In the address bar.
    first = count(wink.state())
    Site.suggested.clear()
    wink.run(f"suggest-url {web}/suggest?q=%s", "answer-locale en_US")
    wink.run(f"new-window {web}/page/sums")
    wink.wait("(a window of this section's own)", lambda s: count(s) == first + 1 and loaded("Page sums")(s))
    tabs = len(titles(wink.state()))
    typing("2+2")
    state = wink.wait("a sum typed in the address bar is answered right under the row that searches for it",
                      lambda s: rows(s)[:2] == ["search:2+2", "answer:= 4"])
    check("...with Ask Winky still last", rows(state)[-1] == "ask:2+2" and len(rows(state)) <= 7, rows(state))
    wink.run("address-key down", "address-key enter")
    state = wink.wait("choosing it says what it copied, for a moment", lambda s: notice(s) == "Copied 4")
    check("...which is the answer alone, on the board copies go to", copied() == "text=4", copied())
    check("...the page left as it was, in the same tab", loaded("Page sums")(state) and "/page/sums" in front(state)
          and len(titles(state)) == tabs, (front(state), titles(state)))
    check("...the address bar done with, and the keys back on the page", "editing=false" in address(state)
          and keys(state) == "page", (address(state), lines(window(state), "first responder=")))
    time.sleep(0.6)
    check("nothing was asked of the search engine (its suggestions are off)", Site.suggested == [], Site.suggested)

    typing("10 km in mi")
    wink.wait("a conversion is answered there too", lambda s: rows(s)[:2] == ["search:10 km in mi", "answer:= 6.21371 mi"])
    wink.run("address-key down", "address-key enter")
    wink.wait("...and choosing it copies the number", lambda s: notice(s) == "Copied 6.21371")
    check("...alone, without its unit", copied() == "text=6.21371", copied())

    # Right under the search, above the pages that match.
    wink.run(f"navigate {web}/page/6x7")
    wink.wait("(a page with a sum in its name, now in history)", loaded("Page 6x7"))
    wink.run(f"navigate {web}/page/sums")
    wink.wait("(back on the page)", loaded("Page sums"))
    typing("6x7")
    state = wink.wait("the answer comes right under the search, above the pages that match",
                      lambda s: rows(s)[:3] == ["search:6x7", "answer:= 42", "history:Page 6x7"])
    check("...and Ask Winky last", rows(state)[-1] == "ask:6x7", rows(state))
    wink.run("address-key escape", "address-key escape")

    for text in ("42", "2020-12-13", "quokka"):
        typing(text)
        state = wink.wait(f"(typed: {text})", lambda s, text=text: f" text={text} " in address(s) and rows(s))
        check(f"“{text}” gets no answer", not any(row.startswith("answer:") for row in rows(state)), rows(state))
        wink.run("address-key escape", "address-key escape")

    # With the engine's suggestions on, theirs come under the answer.
    wink.run("search-suggestions on")
    typing("6*7")
    state = wink.wait("with the search engine's suggestions on, the answer stays right under the search, theirs under it",
                      lambda s: rows(s)[:4] == ["search:6*7", "answer:= 42", "suggestion:6*7 one", "suggestion:6*7 two"])
    check("...and Ask Winky still last, in the rows there's room for", rows(state)[-1] == "ask:6*7" and len(rows(state)) <= 7,
          rows(state))
    wink.run("address-key enter")
    wink.wait("Return still searches for what was typed (here it goes nowhere: the test's resolver)",
              lambda s: " https://duckduckgo.com/?q=6" in s)
    wink.run("search-suggestions off", f"navigate {web}/page/sums")
    wink.wait("(back on the page)", loaded("Page sums"))

    # The Mac's way with numbers.
    wink.run("answer-locale de_DE")
    typing("1234*1000")
    wink.wait("where a comma is the decimal mark, the answer is written so", lambda s: rows(s)[1:2] == ["answer:= 1.234.000"])
    wink.run("address-key down", "address-key enter")
    wink.wait("(copied)", lambda s: notice(s) == "Copied 1234000")
    check("...and copied without the dots that group its thousands", copied() == "text=1234000", copied())
    typing("2,5*4")
    wink.wait("...and a comma typed there is the decimal mark", lambda s: rows(s)[1:2] == ["answer:= 10"])
    wink.run("address-key escape", "address-key escape", "answer-locale en_US")

    # The command bar.
    wink.run("commandbar", "query 15% of 80")
    state = wink.wait("the command bar answers too", lambda s: rows(s, "commandbar")[:2] == ["search:15% of 80", "answer:= 12"])
    wink.run("commandbar-choose 1")
    state = wink.wait("...and choosing it there copies it", lambda s: notice(s) == "Copied 12")
    check("...the bar gone, no tab opened", copied() == "text=12" and "commandbar visible=false" in state
          and len(titles(state)) == tabs, (copied(), lines(state, "commandbar "), titles(state)))

    # A private window.
    wink.run(f"private {web}/page/private-sums")
    wink.wait("(a private window)", lambda s: "private=true" in s and loaded("Page private-sums")(s))
    typing("2^10")
    wink.wait("a private window answers too: nothing of it is kept or sent", lambda s: rows(s)[:2] == ["search:2^10", "answer:= 1,024"])
    wink.run("address-key escape", "address-key escape", "close-window")
    wink.wait("(the private window closed)", lambda s: count(s) == first + 1)
    wink.run(f"window {first}")

    # Cleanup.
    wink.run("suggest-url", "answer-locale -", "close-window")
    wink.wait("(this section's window closed)", lambda s: count(s) == first)


@section
def frequent_sites(wink, web, secure):
    """The new tab bar (⌘T), before anything is typed, offers the sites visited most after the open tabs, as
    Safari's start page and Chrome's new tab do: one row a site (its page visited most), a site's visits weighing
    less the longer ago they were, a site once it has been visited twice; never a site open in a tab, never a
    search's results (they'd say what was searched), never in a private window, and none with Settings › Privacy
    › Show frequently visited sites off. Choosing one opens it in a new tab."""
    port = web.rsplit(":", 1)[1]
    one, two, once, old = OFTEN_HOSTS
    kept_open = HISTORY_HOSTS[1]

    def count(state):
        return state.count("browser window:")

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def at(host, name):
        return f"http://{host}:{port}/page/{name}"

    def rows(state):
        line = (lines(state, "commandbar ") or [""])[0]
        return json.loads(line.split(" rows=", 1)[1]) if " rows=" in line else []

    def sites(state):  # the rows offered as sites visited often
        return [row.split(":", 1)[1] for row in rows(state) if row.startswith("history:")]

    def tab_count(state):
        head = window(state).splitlines()[:1]
        return int(head[0].split(" tabs=", 1)[1].split()[0]) if head else -1

    def bar(label, until=lambda s: True):
        wink.run("commandbar")
        return wink.wait(label, lambda s: "commandbar visible=true text= " in s and until(s))

    seeds = [(at(one, "inbox"), 5000, 0, "Inbox of one"), (at(one, "front"), 2000, 0, "Front of one"),
             (at(two, "news"), 3000, 0, "News of two"), (at(once, "only"), 1, 0, "Only once"),
             (at(old, "long-ago"), 600000, 400, "Long ago"), (at(kept_open, "often"), 7000, 0, "Open and often"),
             ("https://duckduckgo.com/?q=a+private+matter&t=h_", 8000, 0, "a private matter at DuckDuckGo"),
             ("https://www.google.com/search?sca_esv=1&q=another+matter", 8000, 0, "another matter - Google Search")]
    for url, visits, days, title in seeds:
        wink.run(f"history-visits {url} {visits} {days} {title}")

    before = count(wink.state())
    wink.run(f"new-window {web}/page/frequent")
    wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and loaded("Page frequent")(s))
    wink.run(f"open {at(kept_open, 'open-now')}")
    wink.wait("(a tab on a site visited often, open)", loaded("Page open-now"))

    state = bar("(the new tab bar, nothing typed)", lambda s: len(sites(s)) >= 3)
    listed = rows(state)
    check("after the open tabs come the sites visited most", listed == [r for r in listed if r.startswith("tab:")]
          + [r for r in listed if r.startswith("history:")], listed)
    check("...those visited most lately first; one visited more, but long ago, after them",
          sites(state)[:3] == ["Inbox of one", "News of two", "Long ago"], sites(state))
    check("one row a site, by its page visited most", "Front of one" not in sites(state), sites(state))
    check("a site visited once isn't one visited often", "Only once" not in sites(state), sites(state))
    check("never a search's results, which would say what was searched",
          not [site for site in sites(state) if "matter" in site], sites(state))
    check("never a site open in a tab (it's a tab away)", "Open and often" not in sites(state), sites(state))

    tabs = tab_count(state)
    wink.run(f"commandbar-choose {listed.index('history:Inbox of one')}")
    state = wink.wait("choosing one opens it in a new tab", lambda s: loaded("Page inbox")(s) and tab_count(s) == tabs + 1)
    check("(and the bar goes)", "commandbar visible=false" in state, (lines(state, "commandbar ") or ["?"])[0])
    state = bar("(the new tab bar again)", lambda s: bool(sites(s)))
    check("now that its site is open in a tab, it isn't offered", sites(state)[:2] == ["News of two", "Long ago"],
          sites(state))
    wink.run("hide-commandbar")

    wink.run("frequent-sites off")
    state = bar("(the new tab bar, with Show frequently visited sites off)")
    check("Settings › Privacy › Show frequently visited sites off: none", sites(state) == [], rows(state))
    wink.run("hide-commandbar", "frequent-sites on")

    wink.run(f"private {web}/page/frequent-private")
    wink.wait("(a private window)", lambda s: count(s) == before + 2 and loaded("Page frequent-private")(s))
    state = bar("(its new tab bar)")
    check("a private window is offered none (they come from the history)", sites(state) == [], rows(state))
    wink.run("hide-commandbar", "close-window")
    wink.wait("(the private window closed)", lambda s: count(s) == before + 1)

    urls = [url for url, *_ in seeds]
    wink.run(f"window {before}", f"history-view-menu {' '.join(urls)} | Delete {len(urls)} Pages", "close-window")
    wink.wait("(this section's window closed, and only it)", lambda s: count(s) == before)


@section
def task_manager(wink, web, secure):
    """Window › Task Manager: what each process of Wink's takes, a page's named by its tabs; a page's process ends."""
    port = web.rsplit(":", 1)[1]

    def rows(state):
        line = (lines(state, "task manager ") or [""])[0]
        return json.loads(line.split(" rows=", 1)[1]) if " rows=" in line else []

    def row(state, name):
        return next((r for r in rows(state) if r["name"] == name), None)

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def measured(*names):  # those rows there, each measured twice (its share of the processor known)
        return lambda s: all(row(s, n) and row(s, n)["memory"] > 0 and row(s, n)["cpu"] >= 0 for n in names)

    def stopped(state):  # (crashed, ended)
        line = (lines(window(state), "page questions") or [""])[0]
        crashed = line.split(" crashed=", 1)[-1].split(" ended=", 1)[0]
        return crashed, line.split(" ended=", 1)[-1]

    wink.run(f"navigate {web}/hungry")
    wink.wait("(a page that holds on to 320 MB)", loaded("Hungry page"))
    wink.run(f"open {web}/spinning")
    wink.wait("(one whose worker keeps a processor busy)", loaded("Spinning page"))
    wink.run(f"open http://{THIRD_HOST}:{port}/page/other")
    wink.wait("(one of another site)", loaded("Page other"))
    tabs_before = len(lines(window(wink.state()), "tab "))
    try:
        wink.run("menu-pick Window | Task Manager")
        state = wink.wait("Window › Task Manager opens it, measuring once a second",
                          lambda s: "task manager open=true timer=true" in s)
        state = wink.wait("(each page measured)", measured("Hungry page", "Spinning page", "Page other", "Wink"), timeout=20)
        wink_row, hungry, spinning, other = (row(state, n) for n in ("Wink", "Hungry page", "Spinning page", "Page other"))
        check("Wink's own process is listed, and can't be ended", wink_row["kind"] == "browser" and not wink_row["end"], wink_row)
        engine = [r for r in rows(state) if r["kind"] in ("gpu", "utility")]
        check("so are the engine's, in plain words", {"Graphics", "Network"} <= {r["name"] for r in engine}
              and not any(r["end"] for r in engine), [(r["name"], r["end"]) for r in engine])
        check("a page's process is named by its tab, and can be ended",
              all(r["kind"] == "renderer" and r["end"] and r["tabs"] == [r["name"]] for r in (hungry, spinning, other)),
              (hungry, spinning, other))
        check("with the memory it takes", hungry["memory"] > spinning["memory"] + 200_000_000 and hungry["shown"].endswith(" MB"),
              (hungry["shown"], spinning["shown"]))
        # (Measured each second: a busy Mac can hold the worker back for a moment, so the share is given a few.)
        state = wink.wait("and its share of the processor", lambda s: row(s, "Spinning page")["cpu"] > 50
                          and row(s, "Page other")["cpu"] < 20 and row(s, "Hungry page")["cpu"] < 20, timeout=6)
        memories = [r["memory"] for r in rows(state)]
        check("largest first", rows(state)[0]["name"] == "Hungry page" and memories == sorted(memories, reverse=True),
              [(r["name"], r["memory"]) for r in rows(state)])
        check("every process of Wink's, each once", len({r["pid"] for r in rows(state)}) == len(rows(state)) >= 6,
              [r["pid"] for r in rows(state)])
        # Measured again at once (as End Process has it), a process keeps its share rather than lose it for a second.
        wink.run("task-manager-measure", "wait 0.25", "task-manager-measure")
        time.sleep(0.6)
        state = wink.state()
        check("measured again at once, each process keeps its share", rows(state) and all(r["cpu"] >= 0 for r in rows(state)),
              [(r["name"], r["cpuShown"]) for r in rows(state)])
        wink.run("task-manager-sort cpu")
        wink.wait("a click on % CPU puts the busiest first", lambda s: rows(s) and rows(s)[0]["name"] == "Spinning page")
        wink.run("task-manager-sort memory")

        # A page stuck in a script, from before the Task Manager was opened, still answers to its tab's name.
        wink.run("task-manager-close")
        wink.run(f"open {web}/page/stuck")
        wink.wait("(a page that will get stuck)", loaded("Page stuck"))
        wink.evaluate("setTimeout(() => { for (;;) {} }, 50); 1")
        time.sleep(1.5)
        wink.run("task-manager")
        state = wink.wait("a page stuck in a script is still named by its tab, busy",
                          lambda s: row(s, "Page stuck") and row(s, "Page stuck")["cpu"] > 50, timeout=20)
        wink.run("task-manager-end Page stuck")
        state = wink.wait("End Process ends it", lambda s: stopped(s)[0] == '["Page stuck"]' and row(s, "Page stuck") is None)
        check("its tab says it was ended, not that it crashed", stopped(state)[1] == '["Page stuck"]'
              and "stopped page: This page was ended | Its process was ended in the Task Manager. Reload to load it again."
              in state, (stopped(state), lines(window(state), "stopped page")))
        check("the other tabs go on, measured as before", all(row(state, n) and row(state, n)["cpu"] >= 0
                                                             for n in ("Hungry page", "Spinning page", "Page other")),
              [(r["name"], r["cpuShown"]) for r in rows(state)])
        wink.run("reload")
        state = wink.wait("Reload loads it again", lambda s: loaded("Page stuck")(s) and stopped(s) == ("[]", "[]"))
        state = wink.wait("(and it's listed again)", measured("Page stuck"), timeout=20)
        wink.run("close")
        wink.wait("(closed)", lambda s: active(s) != "Page stuck")

        # Two tabs in one process: a window a page opens shares its process.
        wink.run("popups-allow on")
        try:
            wink.evaluate("window.child = window.open('/page/child'); 1")
            wink.wait("(a page's window, which comes as a tab)", loaded("Page child"))
        finally:
            wink.run("select-title Page other", "popups-allow off")
        state = wink.wait("a process that holds two tabs' pages is named by both",
                          lambda s: row(s, "Page other, Page child") is not None, timeout=20)
        check("and either tab leads to it", row(state, "Page other, Page child")["tabs"] == ["Page other", "Page child"],
              row(state, "Page other, Page child"))
        wink.run("select-title Page child")
        wink.wait("(the window's tab in front)", lambda s: active(s) == "Page child")
        wink.run("close")
        wink.wait("a tab closed while it's open goes from its row", lambda s: row(s, "Page other") is not None
                  and row(s, "Page other, Page child") is None, timeout=20)

        # Another site's frame has a process of its own.
        wink.run(f"open {web}/framing")
        wink.wait("(a page with another site's frame)", loaded("Framing page"))
        framed = f"Frames from {TASK_FRAME_HOST}"
        state = wink.wait("another site's frame is named by its site", lambda s: row(s, framed) is not None, timeout=20)
        check("and leads to its tab", row(state, framed)["tabs"] == ["Framing page"] and row(state, framed)["end"],
              row(state, framed))

        # Double-click: to the tab.
        wink.run("task-manager-show Spinning page")
        state = wink.wait("a double-click goes to the page's tab", lambda s: active(s) == "Spinning page")
        check("(the Task Manager stays open)", "task manager open=true timer=true" in state, lines(state, "task manager ")[0][:60])

        # Wink's own processes can't be ended.
        network = row(state, "Network")["pid"]
        wink.run("task-manager-end Network", "task-manager-end Graphics", "task-manager-end Wink")
        time.sleep(1.5)
        state = wink.state()
        check("Wink's own processes can't be ended from it", row(state, "Network") and row(state, "Network")["pid"] == network
              and stopped(state) == ("[]", "[]"), (row(state, "Network"), stopped(state)))

        # A sleeping tab has no process.
        wink.run("sleep-keep Hungry page")
        state = wink.wait("a sleeping tab has no process to list", lambda s: rows(s) and row(s, "Hungry page") is None, timeout=20)

        # ⌘W closes it, not a tab behind it.
        wink.run("task-manager-close-tab")
        state = wink.wait("⌘W closes it", lambda s: "task manager open=false timer=false" in s)
        check("and no tab", len(lines(window(state), "tab ")) == tabs_before + 1,  # (with the framing page's)
              (tabs_before, len(lines(window(state), "tab "))))
        wink.run("task-manager")
        wink.wait("(open again)", lambda s: "task manager open=true timer=true" in s)
    finally:
        wink.run("task-manager-close")
        for title in ("Page stuck", "Framing page", "Page child", "Page other", "Spinning page", "Hungry page"):
            titles = [l.split(" title=", 1)[-1].split(" owner=", 1)[0] for l in lines(window(wink.state()), "tab ")]
            if title in titles:  # (only those still there: Close closes whichever tab is in front)
                wink.run(f"select-title {title}")
                wink.wait(f"({title} in front)", lambda s, t=title: active(s) == t)
                wink.run("close")
        wink.wait("(its pages closed)", lambda s: not any(t in window(s) for t in ("Spinning page", "Hungry page", "Page child")))
    state = wink.state()
    check("closed, it measures nothing and holds no tab", "task manager open=false timer=false rows=[]" in state,
          lines(state, "task manager ")[0][:90])


@section
def privacy_report(wink, web, secure):
    """Wink › Privacy Report, as Safari's: the trackers and ad servers Wink blocked on the websites visited in the last
    30 days, by website and by tracker, kept on the Mac (privacy-report.json, its owner's only) from one launch to the
    next. Never a private window's websites, nor one whose protections are off; Clear Browsing Data clears it (for a
    time: the websites used in it), Forget This Site forgets its website, and what's older than 30 days (or than
    history is kept) goes. The shield's count for the session counts each request refused, however many come at once."""
    port = web.rsplit(":", 1)[1]
    one, two, plain, hidden, off, burst = REPORT_HOSTS
    analytics, tags, research = REPORT_TRACKERS
    saved_at = os.path.join(WORK, "home", "state", "privacy-report.json")

    def report(state):
        line = (lines(state, "privacy report ") or [""])[0]
        fields = dict(part.split("=", 1) for part in line[len("privacy report "):].split(" ") if "=" in part)
        for key in ("websites", "trackers-list"):
            fields[key] = json.loads(fields.get(key, "[]"))
        return fields

    def blocked(state):  # what the tab in front's shield counts
        found = re.search(r" blocked=(\d+) ", front(state))
        return int(found.group(1)) if found else -1

    def session(state):
        return int(report(state).get("session", "-1"))

    def sites(state):
        return [row[0] for row in report(state)["websites"]]

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def at(host, name, *trackers, copies=1):
        query = urllib.parse.urlencode({"t": ",".join(f"www.{tracker}" for tracker in trackers), "n": copies})
        return f"http://{host}:{port}/report/{name}?{query}"

    def windows(state):
        return state.count("browser window:")

    def tab_count(state):
        head = window(state).splitlines()[:1]
        return int(head[0].split(" tabs=", 1)[1].split()[0]) if head else -1

    def kept():
        try:
            with open(saved_at) as f:
                return json.load(f)
        except FileNotFoundError:
            return None

    def settle():  # (the engine tells what it refused at most five times a second)
        time.sleep(0.8)
        return wink.state()

    before = windows(wink.state())
    try:
        # With its protections off, a website is neither blocked nor in the report.
        wink.run(f"new-window {at(off, 'off-first')}")
        wink.wait("(a window of this section's own)", lambda s: windows(s) == before + 1 and loaded("Report off-first")(s))
        wink.run("shields off", "privacy-report-clear")
        wink.wait("(the website's protections off, and an empty report to start)", lambda s: report(s)["visited"] == "0")
        wink.run(f"navigate {at(off, 'off', analytics)}")
        wink.wait("(a page of it that asks for a tracker)", loaded("Report off"))
        state = settle()
        check("a website whose protections are off has nothing refused", blocked(state) == 0, front(state))
        check("and isn't in the report", report(state)["visited"] == "0" and sites(state) == [], report(state))
        wink.run("shields on")

        start = session(wink.state())
        wink.run(f"open {at('www.' + one, 'one', analytics, analytics, research)}")
        state = wink.wait("a page's trackers refused: its shield counts each request",
                          lambda s: loaded("Report one")(s) and blocked(s) == 3)
        state = wink.wait("and so does the session's count", lambda s: session(s) == start + 3)
        check("the report has the website (a page of www.… is the website's), and the trackers refused on it, each once, "
              "by their sites", report(state)["websites"] == [[one, analytics, research]], report(state)["websites"])
        start = session(state)
        wink.run("reload")
        wink.wait("loaded again, its count starts over, and counts each again",
                  lambda s: loaded("Report one")(s) and blocked(s) == 3 and session(s) == start + 3)
        state = settle()
        check("(and no more: what Chromium asks for twice as it reads the page counts once)",
              blocked(state) == 3 and session(state) == start + 3, (blocked(state), session(state) - start))
        check("another website's picture it shows is no tracker", report(state)["trackers"] == "2"
              and report(state)["visited"] == "1", report(state))

        wink.run(f"open {at(two, 'two', analytics, tags)}")
        wink.wait("(a second website, with one of the same trackers and another)",
                  lambda s: loaded("Report two")(s) and blocked(s) == 2)
        state = wink.wait("a tracker on two websites counts once, on two",
                          lambda s: report(s)["trackers"] == "3" and report(s)["top"] == f"{analytics}:2")
        check("trackers on the most websites first, with the websites", report(state)["trackers-list"][0] == [analytics, one, two],
              report(state)["trackers-list"])
        check("every website visited tried to load them: 100%", report(state)["percent"] == "100"
              and report(state)["with"] == "2", report(state))

        wink.run(f"open {at(plain, 'plain')}")
        wink.wait("a website with no trackers counts as visited",
                  lambda s: loaded("Report plain")(s) and report(s)["visited"] == "3")
        state = settle()
        check("and isn't listed: two of the three websites visited tried to load trackers, 67%",
              report(state)["percent"] == "67" and sites(state) == [one, two], report(state))

        start = session(wink.state())
        wink.run(f"open {at(burst, 'burst', tags, copies=40)}")
        wink.wait("forty refused at once: the shield counts forty", lambda s: loaded("Report burst")(s) and blocked(s) == 40)
        state = wink.wait("and so does the session's count (each request, however many the engine tells of at once)",
                          lambda s: session(s) == start + 40)
        check("a website with forty requests to one tracker has one tracker", report(state)["websites"][-1] == [burst, tags],
              report(state)["websites"])

        visited = report(wink.state())["visited"]
        wink.run(f"private {at(hidden, 'hidden', research)}")
        wink.wait("(a private window's page, its tracker refused)", lambda s: loaded("Report hidden")(s) and blocked(s) == 1)
        state = settle()
        check("a private window's websites aren't in the report", report(state)["visited"] == visited
              and hidden not in json.dumps(report(state)), report(state))
        wink.run("close-window")
        wink.wait("(the private window closed)", lambda s: windows(s) == before + 1)

        menu = wink.output("menu Wink", "menubar.txt").splitlines()
        check("Wink › Privacy Report, after Settings", "Privacy Report" in menu
              and menu.index("Privacy Report") == menu.index("Settings…") + 1, menu)
        state = wink.state()
        tabs = tab_count(state)
        wink.run("privacy-report")
        wink.wait("it opens its window", lambda s: report(s)["open"] == "true")
        spoken = wink.output("ax privacy-report", "ax.txt").splitlines()
        check("which says how many trackers and ad servers were blocked, in how many days",
              any("3" in line and "trackers and ad servers blocked in the last 30 days" in line for line in spoken), spoken)
        check("on how many of the websites visited", any("75%" in line and "of the 4 websites you visited" in line for line in spoken),
              spoken)
        check("and the most widespread", any(analytics in line and "on 2 websites" in line for line in spoken), spoken)
        check("then the websites, with how many trackers each", any(f"{one}, 2 trackers" in line for line in spoken)
              and any(f"{burst}, 1 tracker" in line for line in spoken), spoken)
        check("each closed to start with", f'text "" value="{research}"' not in spoken, spoken)
        wink.run(f"privacy-report-open w {one}")
        spoken = wink.output("ax privacy-report", "ax.txt").splitlines()
        check("a website opened lists the trackers on it", f'text "" value="{research}"' in spoken
              and f'text "" value="{analytics}"' in spoken, spoken)
        wink.run("privacy-report-show trackers")
        wink.wait("(its list of trackers)", lambda s: report(s)["showing"] == "trackers")
        spoken = wink.output("ax privacy-report", "ax.txt").splitlines()
        check("or the trackers, with the websites each was on", any(f"{analytics}, on 2 websites" in line for line in spoken)
              and any(f"{research}, on 1 website" in line for line in spoken), spoken)
        wink.run("privacy-report-close-tab")
        state = wink.wait("⌘W closes it", lambda s: report(s)["open"] == "false")
        check("and no tab", tab_count(state) == tabs, window(state).splitlines()[:1])

        wink.run("privacy-report-save")
        saved = kept() or {}
        check("it's kept on the Mac, the owner's only", os.path.exists(saved_at)
              and oct(os.stat(saved_at).st_mode & 0o777) == "0o600")
        check("the websites visited and the trackers refused on them, nothing of a page's address",
              sorted(saved) == sorted([one, two, plain, burst]) and sorted(saved[one]["trackers"]) == [analytics, research]
              and "/report/" not in json.dumps(saved) and "collect" not in json.dumps(saved), saved)
        wink.run(f"privacy-report-seed wink-report-ancient.test {research} 31")  # (written as if kept from before)
        wink.relaunch()
        state = wink.wait("after a relaunch, the same report", lambda s: report(s)["visited"] == "4" and report(s)["trackers"] == "3")
        check("and what's older than 30 days went as Wink started", "wink-report-ancient.test" not in (kept() or {}), kept())
        wink.run(f"privacy-report-seed wink-report-old.test {tags} 3",
                 f"privacy-report-seed wink-report-ancient.test {research} 31",
                 f"privacy-report-seed {one} stale-tracker.example 31")
        state = wink.wait("a website used three days ago is in the report", lambda s: "wink-report-old.test" in sites(s))
        check("one last used 31 days ago isn't, nor a tracker last refused then", "wink-report-ancient.test" not in sites(state)
              and "stale-tracker.example" not in json.dumps(report(state)), report(state))
        wink.run("privacy-report", "privacy-report-close")
        wink.wait("(the report opened and closed)", lambda s: report(s)["open"] == "false")
        saved = kept() or {}
        check("and once the report has been opened, they aren't kept either", "wink-report-ancient.test" not in saved
              and "stale-tracker.example" not in json.dumps(saved) and "wink-report-old.test" in saved, saved)
        wink.run(f"privacy-report-seed wink-report-ancient.test {research} 31")
        check("(one written as if kept from before)", "wink-report-ancient.test" in (kept() or {}), kept())
        wink.run(f"open {at(two, 'two', analytics)}")
        wink.wait("nor once anything is written: browsing on, without the report ever opened",
                  lambda s: "wink-report-ancient.test" not in (kept() or {}), timeout=10)
        wink.run(f"privacy-report-seed wink-report-week.test {research} 10", "history-retention 7")
        state = wink.wait("with history kept a week, so is the report", lambda s: report(s)["days"] == "7")
        check("a website used ten days ago isn't in it", "wink-report-week.test" not in sites(state)
              and "wink-report-old.test" in sites(state), report(state))
        wink.run("history-retention 90")
        state = wink.wait("(history kept three months again)", lambda s: report(s)["days"] == "30")

        visited = int(report(state)["visited"])
        wink.run("select-title Report plain")
        wink.wait("(the website with no trackers in front)", loaded("Report plain"))
        wink.run("forget-site")
        state = wink.wait("Forget This Site forgets the website in the report", lambda s: plain not in json.dumps(report(s)["websites"])
                          and int(report(s)["visited"]) == visited - 1)
        wink.wait("(its page loaded again)", loaded("Report plain"))
        state = settle()
        check("and loading it again isn't a visit (a reload)", int(report(state)["visited"]) == visited - 1, report(state))

        wink.run("clear-data hour")
        state = wink.wait("Clear Browsing Data for the last hour: the websites used in it go",
                          lambda s: sites(s) == ["wink-report-old.test", "wink-report-week.test"])
        check("the ones used before stay, with their trackers", report(state)["visited"] == "2"
              and report(state)["trackers-list"] == [[tags, "wink-report-old.test"], [research, "wink-report-week.test"]], report(state))
        wink.run("clear-data all")
        state = wink.wait("all of it: the report is empty", lambda s: report(s)["visited"] == "0")
        check("and nothing of it is left on the Mac", kept() is None, kept())
        wink.run("privacy-report")
        wink.wait("(the report opened, empty)", lambda s: report(s)["open"] == "true")
        spoken = wink.output("ax privacy-report", "ax.txt").splitlines()
        check("an empty report says so, and gives no share of no websites", any("Nothing yet" in line for line in spoken)
              and not any("%" in line for line in spoken), spoken)
        wink.run("privacy-report-close")
    finally:
        wink.run("history-retention 90")
        state = wink.state()
        if windows(state) > before:
            wink.run("close-window")
            wink.wait("(the section's window closed)", lambda s: windows(s) == before)


@section
def listen_to_page(wink, web, secure):
    """View › Listen to Page: the page's article read aloud by the Mac's voice for its language, sentence by sentence, the sentence and the word marked on the page as they're said, with a player over the page; it starts where you are (or at a selection), follows along while you do, and stops when its page goes."""
    port = web.rsplit(":", 1)[1]

    def heard(state):
        line = (lines(state, "listening ") or [""])[0]
        out = {key: line.split(f" {key}=", 1)[1].split(" ", 1)[0] if f" {key}=" in line else ""
               for key in ("phase", "reader", "sentence", "of", "first", "speed", "rate", "uttered")}
        for key in ("tab", "voice", "said", "word"):
            out[key] = json.JSONDecoder().raw_decode(line.split(f" {key}=", 1)[1])[0] if f" {key}=" in line else ""
        out["sentences"] = json.loads(line.split(" sentences=", 1)[1]) if " sentences=" in line else []
        out["at"] = int(out["sentence"] or 0)
        return out

    def phase(want):
        return lambda s: heard(s)["phase"] == want

    def marks():  # [the sentence marked, the word marked] on the page in front (None where nothing is)
        return json.loads(wink.evaluate(LISTEN_MARKS).removeprefix("ok "))

    def reader_marks():
        return json.loads(wink.output("reader-eval " + LISTEN_MARKS, "eval.txt").removeprefix("ok "))

    def bar(state):
        return next((l.split("listen bar=", 1)[1] for l in lines(window(state), "listen bar=")), "-")

    def items():  # the View menu's Listen items, as it would open
        return [e for e in wink.output("menu View", "menubar.txt").splitlines() if "Listen" in e]

    def controls():
        return wink.output("ax", "ax.txt").splitlines()

    def named(name, listed):
        return [line for line in listed if line.startswith(f'button "{name}"')]

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def reader_mode(state):  # the tab in front: Reader "on", "available", or "-"
        for line in lines(window(state), "tab "):
            if f" title={active(state)} owner=" in line and " reader=" in line:
                return line.split(" reader=", 1)[1].split(" ", 1)[0]
        return ""

    def plain(text):
        return " ".join(text.split())

    def scroll_y():
        return float(wink.evaluate("scrollY").removeprefix("ok "))

    def mark_in_view():  # the sentence marked is on screen
        return wink.evaluate("(() => { const h = CSS.highlights.get('wink-listen'); if (!h || !h.size) return 'none';"
                             " const box = [...h][0].getBoundingClientRect(); return box.bottom > 0 && box.top < innerHeight"
                             " ? 'in' : 'out'; })()").removeprefix("ok ")

    wink.run("listen-rate 0.9")  # (quick: the synthesizer's own rate, not a speed of the player's)
    try:
        # An article: what it reads, and the marks.
        wink.run(f"navigate {web}/article")
        wink.wait("(an article)", loaded("The Quiet Harbour | Tidewater Journal"))
        check("View › Listen to Page is there for it, and Pause Listening is greyed out",
              items() == ["Listen to Page", "Pause Listening (off)"], items())
        wink.run("listen")
        state = wink.wait("Listen to Page starts reading it", phase("speaking"), timeout=20)
        said = heard(state)
        check("by the Mac's voice for the page's language", said["voice"].startswith("en-"), said["voice"])
        check("the article's title first", said["sentences"][:2] == ["The Quiet Harbour", "The harbour wakes before the town does."],
              said["sentences"][:2])
        everything = " ".join(said["sentences"])
        check("then its words: paragraphs, headings, a caption, a list, a quote",
              all(part in everything for part in ("For an hour the water belongs to the gulls", "Low tide",
                                                  "Boats at rest by the north wall.", "Rope, tarred and coiled",
                                                  "The tide is the only clock here", "Evening is the quietest hour of all.",
                                                  "and nobody can name.")), said["sentences"])
        check("and nothing else: no menu, advert, byline, code, hidden words, share box, comments, sidebar or footer",
              not any(part in everything for part in ("Tidewater", "News", "Sponsored", "Mara Lind", "high water", "marmalade",
                                                      "Share this", "Lovely piece", "Most read", "©")), said["sentences"])
        check("from the start (the page is at its top)", said["first"] == "0", said["first"])
        state = wink.wait("the sentence being said is marked on the page, and the word in it",
                          lambda s: heard(s)["phase"] == "speaking" and (m := marks())[0] == heard(s)["said"]
                          and m[1] and m[1] in m[0], timeout=10)
        check("the page's own scripts can't see Wink's", wink.evaluate("typeof __winkListen") == "ok undefined",
              wink.evaluate("typeof __winkListen"))
        box = bar(state)
        check("a player shows over the page", box != "-", box)
        check("the menu says Stop Listening, and Pause Listening", items() == ["Stop Listening", "Pause Listening"], items())

        # Pause, go on, a sentence on and back.
        wink.run("listen-pause")
        state = wink.wait("Pause pauses it", phase("paused"))
        at = heard(state)["at"]
        time.sleep(1.2)
        state = wink.state()
        check("and it stays on that sentence", heard(state)["phase"] == "paused" and heard(state)["at"] == at, heard(state)["at"])
        check("still marked", marks()[0] == heard(state)["sentences"][at], marks())
        check("the menu says Resume Listening", items() == ["Stop Listening", "Resume Listening"], items())
        wink.run("listen-resume")
        wink.wait("Resume goes on", lambda s: heard(s)["phase"] == "speaking" and heard(s)["at"] > at, timeout=10)
        wink.run("listen-pause")
        state = wink.wait("(paused again)", phase("paused"))
        at = heard(state)["at"]
        wink.run("listen-next")
        state = wink.wait("Next Sentence, paused, goes on to the next one and stays paused",
                          lambda s: heard(s)["phase"] == "paused" and heard(s)["at"] == at + 1)
        wink.wait("(marked)", lambda s: marks()[0] == heard(s)["sentences"][at + 1])
        wink.run("listen-resume")
        wink.wait("and says it when it goes on", lambda s: heard(s)["phase"] == "speaking" and heard(s)["at"] >= at + 1
                  and heard(s)["word"] != "")
        wink.run("listen-pause")
        state = wink.wait("(paused)", phase("paused"))
        at = heard(state)["at"]
        wink.run("listen-previous")
        wink.wait("Previous Sentence goes back one", lambda s: heard(s)["at"] == at - 1 and heard(s)["phase"] == "paused")
        wink.run("listen-resume")
        wink.wait("and says that one", lambda s: heard(s)["phase"] == "speaking" and heard(s)["said"] == heard(s)["sentences"][at - 1])

        # Speed: the player's menu.
        at = heard(wink.state())["at"]
        wink.run("listen-rate off", "listen-speed 1.5")
        state = wink.wait("a faster speed says the sentence being said again, at its rate (not only the ones after it)",
                          lambda s: heard(s)["speed"] == "1.5" and heard(s)["rate"] == "0.590" and heard(s)["uttered"] == "0.590"
                          and heard(s)["at"] <= at + 1, timeout=5)
        kept = subprocess.run(["defaults", "read", "app.wink.browser.test", "listenSpeed"], capture_output=True, text=True).stdout.strip()
        check("and is kept for next time", kept == "1.5", kept)
        wink.run("listen-speed 1", "listen-rate 0.9", "listen-previous", "listen-next")
        wink.wait("(1×)", lambda s: heard(s)["speed"] == "1.0" and heard(s)["uttered"] == "0.900")

        # The player, as VoiceOver finds it (a press is a click on it).
        listed = controls()
        check("the player's buttons have names", all(named(n, listed) for n in ("Pause", "Previous Sentence", "Next Sentence",
                                                                               "Stop Listening")), [l for l in listed if "Sentence" in l or "Listening" in l or "Pause" in l])
        row = named("The Quiet Harbour | Tidewater Journal", listed)
        check("its tab says it's being read, and offers Pause Listening among its actions",
              row and 'value="Reading aloud"' in row[0] and "Pause Listening" in row[0], row)
        wink.output("ax-do Pause | press", "axdo.txt")
        wink.wait("its Pause pauses", phase("paused"))
        row = named("The Quiet Harbour | Tidewater Journal", controls())
        check("(and its tab says so)", row and 'value="Reading aloud, paused"' in row[0] and "Resume Listening" in row[0], row)
        wink.output("ax-do Resume | press", "axdo.txt")
        wink.wait("its Resume goes on", phase("speaking"))
        wink.output("ax-do Stop Listening | press", "axdo.txt")
        state = wink.wait("its Stop stops", lambda s: heard(s)["phase"] == "idle" and bar(s) == "-")
        check("and the marks go", marks() == [None, None], marks())
        check("the menu says Listen to Page again", items() == ["Listen to Page", "Pause Listening (off)"], items())

        # Where it starts: where you are, or at what's selected.
        wink.run(f"navigate {web}/listen/long")
        wink.wait("(a long page)", loaded("Long listen"))
        wink.evaluate("document.getElementById('p20').scrollIntoView(); 1")
        wink.run("listen")
        state = wink.wait("a page scrolled down is read from where it shows", phase("speaking"), timeout=20)
        said = heard(state)
        check("(the first sentence in sight)", said["sentences"][int(said["first"])] == "Paragraph 20 begins here.",
              said["sentences"][int(said["first"]) if said["sentences"] else 0:][:1])
        wink.run("listen-stop")
        wink.wait("(stopped)", phase("idle"))
        wink.evaluate("(() => { const t = document.getElementById('p30').firstChild; const r = document.createRange();"
                      " r.setStart(t, t.data.indexOf('word')); r.setEnd(t, t.data.indexOf('word') + 4);"
                      " getSelection().removeAllRanges(); getSelection().addRange(r); return 1; })()")
        wink.run("listen")
        state = wink.wait("with words selected, from the sentence they start in", phase("speaking"), timeout=20)
        said = heard(state)
        check("(the selection's)", said["sentences"][int(said["first"])] == "It ends with word 30.",
              said["sentences"][int(said["first"]):][:1] if said["sentences"] else said)
        wink.run("listen-stop")
        wink.wait("(stopped)", phase("idle"))

        # Following along: the page scrolls to what's said while you follow it, and not once you've scrolled away.
        last = wink.evaluate("getSelection().removeAllRanges(); scrollTo(0, 0); [...document.querySelectorAll('p')]"
                             ".filter(p => p.getBoundingClientRect().bottom < innerHeight).pop().id").removeprefix("ok ")
        n = int(last.removeprefix("p"))
        wink.evaluate(f"(() => {{ const t = document.getElementById('{last}').firstChild; const r = document.createRange();"
                      " r.setStart(t, t.data.indexOf('It ends')); r.setEnd(t, t.data.indexOf('It ends') + 2);"
                      " getSelection().removeAllRanges(); getSelection().addRange(r); return 1; })()")
        wink.run("listen")
        state = wink.wait("(read from the foot of the window)", phase("speaking"), timeout=20)
        check("(there)", heard(state)["said"] == f"It ends with word {n}.", heard(state)["said"])
        wink.evaluate("getSelection().removeAllRanges(); 1")
        wink.wait("as it reads on past the window's foot, the page scrolls to keep it in sight",
                  lambda s: heard(s)["at"] >= int(heard(s)["first"]) + 3 and scroll_y() > 100 and mark_in_view() == "in", timeout=20)
        wink.evaluate("dispatchEvent(new WheelEvent('wheel', { deltaY: -500 })); scrollTo(0, 0); 1")
        at = heard(wink.state())["at"]
        wink.wait("(it reads on)", lambda s: heard(s)["at"] >= at + 3, timeout=15)
        check("someone who scrolled away is left where they are", scroll_y() < 50 and mark_in_view() == "out",
              (scroll_y(), mark_in_view()))
        wink.evaluate("(() => { const box = [...CSS.highlights.get('wink-listen')][0].getBoundingClientRect();"
                      " scrollBy(0, box.top - innerHeight + 70); return 1; })()")
        before = scroll_y()
        wink.wait("scrolled back to it, it follows again", lambda s: scroll_y() > before + 100 and mark_in_view() == "in", timeout=20)
        wink.run("listen-stop")
        wink.wait("(stopped)", phase("idle"))

        # The end: read to the last word, it stops by itself.
        wink.run(f"navigate {web}/listen/marks")
        wink.wait("(a short page)", loaded("Marks page"))
        wink.run("listen")
        wink.wait("(reading)", phase("speaking"), timeout=20)
        state = wink.wait("read to the end, it stops by itself", lambda s: heard(s)["phase"] == "idle" and bar(s) == "-", timeout=20)
        check("and takes its marks away", marks() == [None, None], marks())

        # Nothing to read.
        wink.run(f"navigate {web}/picture/listen.png")
        wink.wait("(a picture)", lambda s: "loading=false" in front(s) and "listen.png" in active(s))
        wink.run("listen")
        wink.wait("a page with no words says so", lambda s: "notice=Nothing on this page to read aloud" in window(s)
                  and heard(s)["phase"] == "idle", timeout=20)

        # The language: the page's, or the one its words are in.
        wink.run(f"navigate {web}/listen/french")
        wink.wait("(a page in French)", loaded("Le port"))
        wink.run("listen")
        state = wink.wait("a page in French is read by a French voice", lambda s: heard(s)["voice"].startswith("fr-"), timeout=20)
        wink.run("listen-stop", f"navigate {web}/listen/unmarked")
        wink.wait("(a page in German that doesn't say so)", loaded("Der Hafen"))
        wink.run("listen")
        wink.wait("one in German that doesn't say so, by a German voice", lambda s: heard(s)["voice"].startswith("de-"), timeout=20)
        wink.run("listen-stop")

        # Footnote marks, words split across elements, a line break, spaces.
        wink.run(f"navigate {web}/listen/marks")
        wink.wait("(a page with footnotes)", loaded("Marks page"))
        wink.run("listen")
        state = wink.wait("(reading)", phase("speaking"), timeout=20)
        check("a page in British English, by a British voice (the page's language before the one its words seem to be in)",
              heard(state)["voice"].startswith("en-GB "), heard(state)["voice"])
        check("footnote marks are left out, a line break ends a line, and spaces are one space",
              [plain(t) for t in heard(state)["sentences"]] == ["Marks page", "The tide turned at noon.", "Gulls circled the mast.",
                                                               "Ropes were coiled by hand", "A new line starts here.",
                                                               "Spaces and line ends are one space."], heard(state)["sentences"])
        wink.run("listen-pause")
        wink.wait("(paused)", phase("paused"))
        for _ in range(6):  # (to the third sentence)
            at = heard(wink.state())["at"]
            if at == 2:
                break
            wink.run("listen-next" if at < 2 else "listen-previous")
            wink.wait("(moved)", lambda s, at=at: heard(s)["at"] != at)
        wink.wait("a sentence split across a page's elements is marked whole",
                  lambda s: heard(s)["at"] == 2 and marks()[0] == "Gulls circled the mast.")
        wink.run("listen-stop")

        # A page whose style policy (CSP) allows only its own styles: the marks still show, and nothing is refused.
        wink.run(f"navigate {web}/clutter/strict")
        wink.wait("(a page with a strict style policy)", loaded("Strict"))
        wink.run("listen")
        wink.wait("a strict page is marked too", lambda s: heard(s)["phase"] == "speaking" and marks()[0], timeout=20)
        sheet = wink.evaluate("document.adoptedStyleSheets.some(s => [...s.cssRules].some(r => r.cssText.includes('wink-listen')))")
        check("with its sheet", sheet in ("ok true", "ok 1"), sheet)
        check("and nothing refused (or told to the site)", wink.evaluate("JSON.stringify(violations)") == "ok []",
              wink.evaluate("JSON.stringify(violations)"))
        wink.run("listen-stop")

        # Reader: its own page is read, and marked; Reader going stops it.
        wink.run(f"navigate {web}/article")
        wink.wait("(an article again)", lambda s: loaded("The Quiet Harbour | Tidewater Journal")(s) and reader_mode(s) == "available")
        wink.run("menu-pick View | Show Reader")
        wink.wait("(Reader)", lambda s: reader_mode(s) == "on")
        wink.run("listen")
        state = wink.wait("in Reader, Reader's page is read", lambda s: heard(s)["phase"] == "speaking" and heard(s)["reader"] == "true",
                          timeout=20)
        check("its title, then the article", heard(state)["sentences"][:2] == ["The Quiet Harbour", "The harbour wakes before the town does."],
              heard(state)["sentences"][:2])
        wink.wait("and marked there", lambda s: (m := reader_marks())[0] and m[0] == heard(s)["said"], timeout=10)
        wink.run("menu-pick View | Hide Reader")
        wink.wait("Reader closed, it stops", phase("idle"))
        wink.run("listen")
        wink.wait("(the page read)", lambda s: heard(s)["phase"] == "speaking" and heard(s)["reader"] == "false", timeout=20)
        wink.run("menu-pick View | Show Reader")
        wink.wait("Reader opened over the page being read, it stops", lambda s: heard(s)["phase"] == "idle" and reader_mode(s) == "on")
        wink.run("menu-pick View | Hide Reader")
        wink.wait("(Reader closed)", lambda s: reader_mode(s) == "available")

        # It stops when its page goes: another page, the tab closed or asleep. One page is read at a time.
        wink.run("listen")
        wink.wait("(reading)", phase("speaking"), timeout=20)
        wink.run(f"navigate {web}/page/alpha")
        wink.wait("another page in its tab stops it", lambda s: heard(s)["phase"] == "idle" and loaded("Page alpha")(s))
        wink.run(f"navigate {web}/article")
        wink.wait("(the article)", loaded("The Quiet Harbour | Tidewater Journal"))
        wink.run("listen")
        wink.wait("(reading it)", phase("speaking"), timeout=20)
        wink.run(f"open {web}/listen/long")
        state = wink.wait("another tab in front: it reads on", lambda s: loaded("Long listen")(s) and heard(s)["phase"] == "speaking"
                          and heard(s)["tab"] == "The Quiet Harbour | Tidewater Journal")
        check("with no player over the other tab", bar(state) == "-", bar(state))
        row = named("The Quiet Harbour | Tidewater Journal", controls())
        check("and its tab says it's being read", row and 'value="Reading aloud"' in row[0], row)
        check("the menu offers to read this one instead", items() == ["Listen to Page", "Pause Listening"], items())
        wink.run("listen")
        wink.wait("one page at a time: reading this one stops the other", lambda s: heard(s)["phase"] == "speaking"
                  and heard(s)["tab"] == "Long listen", timeout=20)
        wink.run("select-title The Quiet Harbour | Tidewater Journal")
        wink.wait("(back to the article)", lambda s: active(s) == "The Quiet Harbour | Tidewater Journal")
        check("its marks gone from the other page", marks() == [None, None], marks())
        wink.run("select-title Long listen")
        wink.wait("(and to the long page)", lambda s: active(s) == "Long listen" and bar(s) != "-")
        wink.run("close")
        wink.wait("its tab closed, it stops", lambda s: heard(s)["phase"] == "idle" and "Long listen" not in titles(s))
        wink.run(f"open {web}/listen/long")
        wink.wait("(a long page again)", loaded("Long listen"))
        wink.run("listen")
        wink.wait("(reading)", phase("speaking"), timeout=20)
        wink.run("select-title The Quiet Harbour | Tidewater Journal")
        wink.wait("(the article in front)", lambda s: active(s) == "The Quiet Harbour | Tidewater Journal")
        answer = wink.output("ax-do Long listen | Pause Listening", "axdo.txt")
        wink.wait("the Pause Listening of a tab behind pauses it", lambda s: heard(s)["phase"] == "paused" and answer == "done=true")
        wink.output("ax-do Long listen | Resume Listening", "axdo.txt")
        wink.wait("(and Resume Listening goes on)", phase("speaking"))
        wink.run("sleep-keep Long listen")
        wink.wait("its tab put to sleep, it stops", phase("idle"), timeout=15)
    finally:
        wink.run("listen-stop", "listen-rate off", "listen-speed 1")
        for title in ("Long listen",):
            if title in titles(wink.state()):
                wink.run(f"select-title {title}")
                wink.wait(f"({title} in front)", lambda s, t=title: active(s) == t)
                wink.run("close")
    state = wink.wait("(stopped)", phase("idle"))
    check("done, it holds no tab", heard(state)["tab"] == "" and heard(state)["sentences"] == [], lines(state, "listening ")[0][:120])


@section
def picture_in_picture(wink, web, secure):
    """Picture in picture: a video's right-click menu, a stream's too, floats the video clicked in a window of
    its own (Exit Picture in Picture brings it back), at any zoom and from a frame; View › Enter Picture in
    Picture floats the page's playing video, and says when there is none or its page keeps it in; leaving
    the page ends it; a test copy keeps that window out of sight; and pages aren't offered a picture-in-
    picture window of their own HTML (in this engine a blank tab, its request never answered)."""
    closing = ["-", "View Page Source", "Inspect"]

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def floating(state):  # the engine's floating window, as the state lists it
        return [line for line in lines(state, "window ") if "class=NativeWidgetMac" in line and "title=Picture in Picture" in line]

    def floats(state):
        return any("visible=true" in line for line in floating(state))

    def floated(where="document"):
        return wink.evaluate(f"String({where}.pictureInPictureElement && {where}.pictureInPictureElement.id)")

    def menu(target):
        return wink.output("context-menu " + target, "menu.txt").splitlines()

    def notice(state):
        found = lines(window(state), "zoom chip=")
        return found[0].split(" notice=", 1)[1].split(" kept=", 1)[0] if found else "?"

    def tabs(state):
        return len(lines(window(state), "tab "))

    wink.run(f"navigate {web}/page/pip")
    state = wink.wait("(a page of this section's own)", loaded("Page pip"))
    before = tabs(state)
    check("pages aren't offered a picture-in-picture window of their own HTML",
          wink.evaluate("'documentPictureInPicture' in window") == "ok 0")
    # (b is small, so that the point clicked taken at the wrong zoom lands on none of them: the driver
    # clicks 20 points in, at x 420, which is x 525 on the screen at 125%.)
    wink.evaluate("document.body.insertAdjacentHTML('beforeend', '"
                  "<video id=a width=320 height=180 playsinline style=\"position: absolute; left: 0; top: 0\"></video>"
                  "<video id=b width=100 height=60 playsinline style=\"position: absolute; left: 400px; top: 0\"></video>"
                  "<video id=off width=320 height=180 playsinline disablepictureinpicture"
                  " style=\"position: absolute; left: 0; top: 300px\"></video>'); 1")
    playing = wink.evaluate(PLAYING_STREAMS)
    check("(the page's three videos play)", playing == "ok playing", playing)

    offered = menu("#b")
    check("a stream's right-click menu: its controls' items, Enter Picture in Picture (nothing to open, download or copy)",
          offered == ["Pause", "Show Controls", "Enter Full Screen", "Enter Picture in Picture"] + closing, offered)
    refused = menu("#off")
    check("a video whose page turned picture in picture off isn't offered it", "Enter Picture in Picture" not in refused, refused)

    wink.output("context-menu #b | Enter Picture in Picture", "menu.txt")
    state = wink.wait("Enter Picture in Picture floats the video clicked (the second of two) in a window of its own",
                      lambda s: floats(s) and floated() == "ok b")
    check("...which a test copy keeps out of sight", all("alpha=0.0" in line for line in floating(state)), floating(state))
    offered = menu("#b")
    check("its right-click menu then offers Exit Picture in Picture",
          "Exit Picture in Picture" in offered and "Enter Picture in Picture" not in offered, offered)
    wink.output("context-menu #b | Exit Picture in Picture", "menu.txt")
    wink.wait("Exit Picture in Picture puts it back in the page", lambda s: not floats(s) and floated() == "ok null")

    wink.run("menu-pick View | Zoom In")
    wink.run("menu-pick View | Zoom In")
    wink.wait("(the page zoomed in two steps)", lambda s: "zoom=125" in front(s))
    wink.output("context-menu #b | Enter Picture in Picture", "menu.txt")
    wink.wait("zoomed in, it's still the video clicked", lambda s: floats(s) and floated() == "ok b")
    wink.evaluate("document.exitPictureInPicture().then(() => 1)")
    wink.wait("(back in the page)", lambda s: not floats(s))
    wink.run("menu-pick View | Actual Size")
    wink.wait("(the page at actual size again)", lambda s: "zoom=100" in front(s))

    wink.run("menu-pick View | Enter Picture in Picture")
    wink.wait("View › Enter Picture in Picture floats the page's playing video", lambda s: floats(s) and floated() == "ok a")
    wink.run(f"navigate {web}/page/after-pip")
    state = wink.wait("leaving the page ends it", lambda s: loaded("Page after-pip")(s) and not floats(s))
    wink.run("menu-pick View | Enter Picture in Picture")
    wink.wait("on a page with no video, it says so", lambda s: notice(s) == "No video here to show in Picture in Picture")

    wink.run(f"navigate {web}/page/pip-off")
    wink.wait("(a page whose one video keeps itself in)", loaded("Page pip-off"))
    wink.evaluate("document.body.insertAdjacentHTML('beforeend', "
                  "'<video id=kept width=320 height=180 playsinline disablepictureinpicture></video>'); 1")
    playing = wink.evaluate(PLAYING_STREAMS)
    check("(its video plays)", playing == "ok playing", playing)
    wink.run("menu-pick View | Enter Picture in Picture")
    wink.wait("for a video whose page keeps it in, it says that",
              lambda s: notice(s) == "This video’s page keeps it out of Picture in Picture")
    check("...and it stays in the page", floated() == "ok null" and not floats(wink.state()))

    wink.run(f"navigate {web}/page/pip-frame")
    wink.wait("(a page with a video in a frame)", loaded("Page pip-frame"))
    wink.evaluate("document.body.insertAdjacentHTML('beforeend', '<iframe id=frame src=\"/pip-video\" width=320 height=180"
                  " style=\"border: 0\"></iframe>'); 1")
    inner = "document.querySelector('#frame').contentDocument"
    wink.wait("(the frame's video plays)",
              lambda s: wink.evaluate(f"{inner} && {inner}.querySelector('video') && !{inner}.querySelector('video').paused"
                                      f" && {inner}.querySelector('video').readyState > 1") == "ok 1")
    offered = menu("#frame")
    check("a video in a frame is offered it too", "Enter Picture in Picture" in offered, offered)
    wink.output("context-menu #frame | Enter Picture in Picture", "menu.txt")
    wink.wait("...and floats from there", lambda s: floats(s) and floated(inner) == "ok v")
    wink.output("context-menu #frame | Exit Picture in Picture", "menu.txt")
    wink.wait("...and comes back", lambda s: not floats(s) and floated(inner) == "ok null")
    check("no tab was opened along the way", tabs(wink.state()) == before, (before, tabs(wink.state())))


@section
def media_menu(wink, web, secure):
    """A video's or a sound's right-click menu does what its own controls do, for one whose page hid them or
    gave it none, as in Safari: Play or Pause, Mute or Unmute (when it has sound), Loop (not for a live
    stream), Show Controls (a video's: a sound's player without them would vanish, as in Chrome), and a
    video's Enter or Exit Full Screen; to the player clicked, of two with the same file, at any zoom, and in
    a frame; nothing of the kind for one that failed to load."""
    closing = ["-", "View Page Source", "Inspect"]
    sound_file = ["-", "Open Audio in New Tab", "Download Audio", "Copy Audio Address"]

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def menu(target):
        return wink.output("context-menu " + target, "menu.txt").splitlines()

    def choose(target, item):
        wink.output(f"context-menu {target} | {item}", "menu.txt")

    def player(name, where="document"):  # playing or paused, and muted, loop, controls when so
        answer = wink.evaluate(f"(e => (e.paused ? 'paused' : 'playing') + (e.muted ? ',muted' : '')"
                               f" + (e.loop ? ',loop' : '') + (e.controls ? ',controls' : ''))"
                               f"({where}.getElementById('{name}'))")
        return answer[3:] if answer.startswith("ok ") else answer

    def fullscreen(state):  # the window's page full screen, and the page's element in it
        head = window(state).splitlines()[:1]
        shown = head[0].split(" fullscreen=", 1)[1].split()[0] if head else "?"
        return shown, wink.evaluate("String(document.fullscreenElement && document.fullscreenElement.id)")

    wink.run(f"navigate {web}/page/media")
    wink.wait("(a page of this section's own)", loaded("Page media"))
    wink.evaluate("document.body.insertAdjacentHTML('beforeend', "
                  "'<p><video id=film width=320 height=180 playsinline></video></p>'); 1")
    playing = wink.evaluate(PLAYING_STREAMS)
    check("(its video plays a stream)", playing == "ok playing", playing)
    wink.evaluate("document.body.insertAdjacentHTML('beforeend', '<p><audio id=one controls src=\"/silence.wav\"></audio></p>"
                  "<p><audio id=two controls src=\"/silence.wav\"></audio></p>"
                  "<p><video id=broken width=160 height=90 src=\"/missing.mp4\"></video></p>'); 1")
    wink.wait("(two players of one sound, ready; a video whose file is missing)", lambda s: wink.evaluate(
        "document.querySelector('#one').readyState > 0 && document.querySelector('#two').readyState > 0"
        " && !!document.querySelector('#broken').error") == "ok 1")

    offered = menu("#two")
    check("a sound's player: Play, Mute, Loop, then its file's own items (no Show Controls: without them it would "
          "vanish)", offered == ["Play", "Mute", "Loop"] + sound_file + closing, offered)
    choose("#two", "Play")
    wink.wait("Play plays the player clicked, of two with the same file", lambda s: player("two") == "playing,controls")
    check("...and not the other", player("one") == "paused,controls", player("one"))
    offered = menu("#two")
    check("playing, it offers Pause", offered[:1] == ["Pause"], offered)
    choose("#two", "Mute")
    wink.wait("Mute mutes it", lambda s: player("two") == "playing,muted,controls")
    offered = menu("#two")
    check("...and its menu then offers Unmute", offered[:2] == ["Pause", "Unmute"], offered)
    choose("#two", "Unmute")
    wink.wait("Unmute brings its sound back", lambda s: player("two") == "playing,controls")
    choose("#two", "Loop")
    wink.wait("Loop has it start again at its end", lambda s: player("two") == "playing,loop,controls")
    offered = menu("#two")
    check("...and its menu then marks Loop", offered[:3] == ["Pause", "Mute", "Loop \u2713"], offered)
    choose("#two", "Loop")
    wink.wait("chosen again, Loop is off", lambda s: player("two") == "playing,controls")
    choose("#two", "Pause")
    wink.wait("Pause pauses it", lambda s: player("two") == "paused,controls")
    check("(the other untouched all along)", player("one") == "paused,controls", player("one"))

    offered = menu("#film")
    check("a playing stream: Pause, Show Controls, Enter Full Screen (no Mute: it has no sound; no Loop: a live "
          "stream can't)", offered == ["Pause", "Show Controls", "Enter Full Screen", "Enter Picture in Picture"]
          + closing, offered)
    choose("#film", "Show Controls")
    wink.wait("Show Controls gives a video whose page left them out its controls",
              lambda s: player("film") == "playing,muted,controls")
    offered = menu("#film")
    check("...and its menu then marks Show Controls", offered[:2] == ["Pause", "Show Controls \u2713"], offered)
    choose("#film", "Show Controls")
    wink.wait("chosen again, they go", lambda s: player("film") == "playing,muted")
    choose("#film", "Enter Full Screen")
    wink.wait("Enter Full Screen puts the video clicked in full screen", lambda s: fullscreen(s) == ("true", "ok film"))
    offered = menu("#film")
    check("in full screen it offers Exit Full Screen (and no Show Controls, as in Chrome)",
          offered == ["Pause", "Exit Full Screen", "Enter Picture in Picture"] + closing, offered)
    choose("#film", "Exit Full Screen")
    wink.wait("Exit Full Screen leaves it", lambda s: fullscreen(s) == ("false", "ok null"))
    choose("#film", "Pause")
    wink.wait("Pause pauses a stream too", lambda s: player("film") == "paused,muted")
    choose("#film", "Play")
    wink.wait("...and Play plays it again", lambda s: player("film") == "playing,muted")

    offered = menu("#broken")
    check("a video whose file failed to load: nothing to play, only its address", offered == [
        "Open Video in New Tab", "Download Video", "Copy Video Address"] + closing, offered)

    wink.run("menu-pick View | Zoom In")
    wink.run("menu-pick View | Zoom In")
    wink.wait("(the page zoomed in two steps)", lambda s: "zoom=125" in front(s))
    choose("#one", "Play")
    wink.wait("zoomed in, Play still plays the player clicked", lambda s: player("one") == "playing,controls")
    check("...and only that one", player("two") == "paused,controls", player("two"))
    choose("#one", "Pause")
    wink.wait("(paused again)", lambda s: player("one") == "paused,controls")
    wink.run("menu-pick View | Actual Size")
    wink.wait("(the page at actual size again)", lambda s: "zoom=100" in front(s))

    wink.evaluate("document.body.insertAdjacentHTML('beforeend', '<iframe id=frame src=\"/pip-video\" width=320 height=180"
                  " style=\"border: 0\"></iframe>'); 1")
    inner = "document.querySelector('#frame').contentDocument"
    wink.wait("(a frame whose video plays)",
              lambda s: wink.evaluate(f"{inner} && {inner}.querySelector('video') && !{inner}.querySelector('video').paused"
                                      f" && {inner}.querySelector('video').readyState > 1") == "ok 1")
    offered = menu("#frame")
    check("a video in a frame has the same items", offered[:3] == ["Pause", "Show Controls", "Enter Full Screen"], offered)
    choose("#frame", "Pause")
    wink.wait("...and Pause pauses it there", lambda s: player("v", inner) == "paused,muted")


@section
def now_playing(wink, web, secure):
    """A hidden Wink (this test copy, or an agent's own browser) keeps out of the Mac's Now Playing and media
    keys while its page plays sound, so the play/pause key stays with whoever is at the Mac. (An everyday
    Wink keeps the engine's: a tab's sound shows in Now Playing, with the page's title, artist and album.)"""
    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    wink.run(f"navigate {web}/page/sound")
    wink.wait("(a page of this section's own)", loaded("Page sound"))
    wink.evaluate("document.body.insertAdjacentHTML('beforeend', '<audio id=s src=\"/silence.wav\" loop></audio>');"
                  " navigator.mediaSession.metadata = new MediaMetadata({title: 'Quiet Song', artist: 'The Testers'}); 1")
    wink.run("gesture document.querySelector('#s').play()")
    wink.wait("(its sound plays: ten seconds of silence, heard by no one)",
              lambda s: wink.evaluate("(a => !a.paused && a.currentTime > 0.5)(document.querySelector('#s'))") == "ok 1")
    told = wink.output("now-playing", "playing.txt").splitlines()
    check("the Mac's Now Playing isn't told of it: no title, no artist, no state", told == ["state=0"], told)
    wink.evaluate("document.querySelector('#s').pause(); 1")


@section
def autoplay(wink, web, secure):
    """A page can't play sound by itself before it's clicked, as in Safari and Chrome (its own play() is
    refused), though muted video plays; once clicked, it may."""
    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def heard(name):
        return wink.evaluate(f"(e => e.paused ? 'paused' : 'playing')(document.getElementById('{name}'))")

    wink.run(f"navigate {web}/autoplay")
    wink.wait("(a page that tries to play sound by itself: silence, heard by no one)", loaded("Autoplay"))
    wink.wait("(its muted video plays by itself)", lambda s: heard("quiet") == "ok playing")
    check("its sound that would play by itself doesn't", heard("sound") == "ok paused", heard("sound"))
    wink.wait("its own play() for sound is refused", lambda s: wink.evaluate("window.tried") == "ok NotAllowedError")
    wink.run("gesture 1")
    played = wink.evaluate("document.querySelector('#asked').play().then(() => 'played', e => e.name)")
    check("once the page is clicked, it plays", played == "ok played", played)
    wink.evaluate("document.querySelector('#asked').pause(); 1")



@section
def address_drag(wink, web, secure):
    """At rest, a press on the address bar that moves takes the page's link along, as in Safari: its address, with
    its title to name it by (a .webloc on the desktop, a link in Mail, Notes or Messages); a click still edits, the
    whole address chosen. Only a web page's link goes. Never a real drag here: AppKit's would take the Mac's own
    pointer along, so `address-drag` says what the drag would carry, and where the bar is."""
    page = f"{web}/clutter"

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def carried():
        return wink.output("address-drag", "drag.txt").splitlines()

    def spot():
        found = [line for line in carried() if line.startswith("bar=")]
        return [int(n) for n in found[0].removeprefix("bar=").split()] if found else [0, 0]

    def editing(state):
        return "address editing=true" in address(state)

    wink.run(f"new-window {page}")
    wink.wait("a page", loaded("Clutter"))
    got = carried()
    check("a drag from the bar carries the page's link", f"public.url={page}" in got and f"public.utf8-plain-text={page}" in got, got)
    check("with its title, which names it (a .webloc on the desktop is called that)", "public.url-name=Clutter" in got, got)
    check("(and a card with its icon and title to show as it goes)",
          any(line.startswith("image=") and line.endswith(" drawn=true") and int(line.split("=")[1].split("x")[1].split()[0]) == 28
              for line in got), got)

    x, y = spot()
    check("(the bar is on screen)", x > 0 and y > 0, carried())
    wink.run(f"click {x} {y}")
    state = wink.wait("a click on the bar at rest still edits", editing)
    check("the whole address chosen", f"text={page} " in address(state) and f"selection={{0, {len(page)}}}" in address(state),
          address(state))
    wink.run("address-key escape")
    wink.wait("(back at rest)", lambda s: not editing(s))
    wink.run(f"press {x} {y}")
    time.sleep(0.5)
    state = wink.state()
    check("a press alone doesn't edit yet: it may still become a drag", not editing(state), address(state))
    wink.run(f"release {x} {y}")
    check("it edits as it ends", wink.wait("(edits)", editing))
    wink.run("address-key escape")
    wink.wait("(at rest again)", lambda s: not editing(s))
    wink.run(f"press {x} {y}", f"drag {x + 1} {y + 1}", f"release {x + 1} {y + 1}")
    check("a press that hardly moves is a click too", wink.wait("(edits)", editing))
    wink.run("address-key escape")
    wink.wait("(at rest)", lambda s: not editing(s))

    dropped = wink.output(f"link-drop address-own url {page}", "drop.txt")
    time.sleep(0.5)
    state = wink.state()
    check("dragged out and let go of on the bar again, it's no new page there: the bar doesn't take its own",
          dropped.endswith("taken=false") and loaded("Clutter")(state) and "back=false" in front(state), (dropped, front(state)[:160]))

    wink.run("new-window")
    wink.wait("an empty tab", lambda s: "loading=false" in front(s) and wink.output("address-drag", "drag.txt").startswith("none"))
    check("an empty tab has no link to give", carried()[0] == "none", carried())
    wink.run("close-window")
    wink.wait("(closed)", lambda s: loaded("Clutter")(s))

    wink.run(f"private {page}")
    wink.wait("the page in a private window", lambda s: "private=true" in s and loaded("Clutter")(s))
    got = carried()
    check("a private window's page goes along too, as in Safari: the drag is the person's own",
          f"public.url={page}" in got and "public.url-name=Clutter" in got, got)
    wink.run("close-window")
    wink.wait("(closed)", lambda s: "private=true" not in s)
    wink.run("close-window")


@section
def page_zoom(wink, web, secure):
    """Settings › General › Page zoom, as Safari's and Chrome's: the zoom every site shows unless you zoomed it yourself.
    Chromium takes it as Wink starts; until then Wink brings each page to it itself, and the sites it brings there keep
    nothing of it once Wink has started again (they're at the engine's default by then)."""
    port = web.rsplit(":", 1)[1]
    one, two = (f"http://{host}:{port}" for host in HISTORY_HOSTS)
    hand, open_before, fresh, private_site, after = (
        f"http://pz-{name}.{host}:{port}/hv/{name}" for name, host in
        (("hand", HISTORY_HOSTS[0]), ("open", HISTORY_HOSTS[0]), ("fresh", HISTORY_HOSTS[1]),
         ("private", HISTORY_HOSTS[1]), ("after", HISTORY_HOSTS[1])))
    level_125 = math.log(1.25) / math.log(1.2)

    def count(state):
        return state.count("browser window:")

    def zoom_of(state, title):
        found = [line for line in lines(window(state), "tab ") if f" title={title} owner=" in line]
        return found[-1].split(" zoom=", 1)[1].split()[0] if found else "?"

    def chip(state):
        found = lines(window(state), "zoom chip=")
        return found[0].split("zoom chip=", 1)[1].split(" notice=", 1)[0] if found else "?"

    def kept(state):
        """The sites the everyday profile keeps a zoom of their own for."""
        found = lines(window(state), "zoom chip=")
        listed = found[0].split(" kept=[", 1)[1].rsplit("]", 1)[0] if found else "?"
        return [host for host in listed.split(",") if host.startswith("pz-")] if listed else []

    def setting(state):
        found = lines(state, "page-zoom setting=")
        return tuple(part.split("=", 1)[1] for part in found[0].split()[1:3]) if found else ("?", "?")

    def menu():
        return [line for line in wink.output("menu View", "menubar.txt").splitlines() if "Zoom" in line or "Actual" in line]

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def ratio():
        answer = wink.evaluate("devicePixelRatio")
        return round(float(answer.removeprefix("ok ")), 2) if answer.startswith("ok ") else answer

    before = count(wink.state())
    wink.run(f"new-window {hand}")
    state = wink.wait("(a window of this section's own)", lambda s: count(s) == before + 1 and loaded("History hand")(s))
    check("(every site at 100% at first)", setting(state) == ("100", "100") and zoom_of(state, "History hand") == "100",
          (setting(state), zoom_of(state, "History hand")))
    # A site zoomed by hand first, and another open at the default.
    wink.run("menu-pick View | Zoom In")
    wink.wait("(a site zoomed by hand: 110%)", lambda s: zoom_of(s, "History hand") == "110")
    wink.run(f"open {open_before}")
    wink.wait("(another site, at 100%)", lambda s: loaded("History open")(s) and zoom_of(s, "History open") == "100")
    base = ratio()  # (the screen's own pixels to a point: 2 on a Retina screen)

    wink.run("page-zoom 125")
    state = wink.wait("Settings › Page zoom 125%: a page already open follows at once",
                      lambda s: zoom_of(s, "History open") == "125")
    check("...drawn a quarter bigger", ratio() == round(base * 1.25, 2), (ratio(), base))
    check("...and the bar shows no zoom, since that's the default", chip(state) == "-", chip(state))
    check("...nor can Actual Size, which goes back to the default, be chosen",
          menu() == ["Actual Size (off)", "Zoom In", "Zoom Out"], menu())
    check("a site zoomed by hand keeps its own zoom", zoom_of(state, "History hand") == "110", zoom_of(state, "History hand"))
    kept_default = json.loads(wink.output("engine-pref partition.default_zoom_level", "pref.txt") or "{}")
    check("the profile keeps it for the engine, which takes it as Wink next starts",
          abs(kept_default.get("x", 0) - level_125) < 0.001 and setting(state) == ("125", "100"), (kept_default, setting(state)))

    wink.run(f"open {fresh}")
    state = wink.wait("a site shown for the first time since is at the default too",
                      lambda s: loaded("History fresh")(s) and zoom_of(s, "History fresh") == "125")
    check("(with no zoom in the bar)", chip(state) == "-", chip(state))
    wink.run("menu-pick View | Zoom In")
    wink.wait("zoomed by hand from there, a step bigger (150%), and the bar says so",
              lambda s: zoom_of(s, "History fresh") == "150" and chip(s).startswith("150% at="))
    check("(now Actual Size can be chosen)", menu() == ["Actual Size", "Zoom In", "Zoom Out"], menu())
    wink.run("menu-pick View | Actual Size")
    wink.wait("View › Actual Size goes back to the default (125%), not to 100%",
              lambda s: zoom_of(s, "History fresh") == "125" and chip(s) == "-")

    wink.run(f"private {private_site}")
    state = wink.wait("a private window follows too", lambda s: "private=true" in s and loaded("History private")(s))
    check("(at 125%)", zoom_of(state, "History private") == "125", zoom_of(state, "History private"))
    wink.run("close-window")
    wink.wait("(the private window closed)", lambda s: "private=true" not in s)

    # Wink starts again: the engine holds the default itself.
    wink.relaunch()
    wink.run(f"new-window {after}")
    state = wink.wait("(after Wink starts again, a site never shown)", loaded("History after"))
    check("after Wink starts again, the engine holds the default itself",
          setting(state) == ("125", "125") and zoom_of(state, "History after") == "125", (setting(state), zoom_of(state, "History after")))
    check("...and of this section's sites, only the one zoomed by hand keeps a zoom of its own",
          kept(state) == ["pz-hand.wink-history-one.test"], kept(state))
    wink.run(f"navigate {hand}")
    wink.wait("(the site zoomed by hand)", loaded("History hand"))
    state = wink.wait("...still at its own 110%", lambda s: zoom_of(s, "History hand") == "110")

    # Back to 100%: pages follow at once, and from the next start the engine's default is 100% again.
    wink.run("menu-pick View | Actual Size")
    wink.wait("(the site zoomed by hand, back to the default)", lambda s: zoom_of(s, "History hand") == "125")
    wink.run(f"navigate {after}")
    wink.wait("(a site at the default)", loaded("History after"))
    wink.run("page-zoom 100")
    state = wink.wait("Settings › Page zoom back to 100%: the page follows at once",
                      lambda s: zoom_of(s, "History after") == "100" and chip(s) == "-")
    check("...drawn at its size", ratio() == base, (ratio(), base))
    wink.relaunch()
    wink.run(f"new-window {fresh}")
    state = wink.wait("(Wink started again)", loaded("History fresh"))
    check("from the next start the engine's default is 100% again, and no site keeps a zoom from this section",
          setting(state) == ("100", "100") and zoom_of(state, "History fresh") == "100" and kept(state) == [],
          (setting(state), zoom_of(state, "History fresh"), kept(state)))
    while count(wink.state()) > before:
        n = count(wink.state())
        wink.run("close-window")
        wink.wait("(this section's windows closed)", lambda s, n=n: count(s) < n)


@section
def page_translation(wink, web, secure):
    """Translate Page, as Safari's and Chrome's: a page in a language you don't read is offered in yours (the bar's
    button, View › Translate to …), translated on the Mac where its words are, links and bold words keeping theirs,
    what comes later as it comes, and put back with Show Original. The tab goes on translating that language."""
    status = wink.output("translate-status es en", "translate.txt")
    if status != "installed":  # (a Mac without macOS 26.4, or without Spanish and English downloaded: a runner's)
        check(f"(Translate Page needs Spanish and English on this Mac: {status}; not tried here)", True)
        return

    # How translated words go back to the page's pieces of text, whatever a translation makes of them.
    def align(runs, pieces, source=None, target=None):
        value = {"runs": runs, "pieces": pieces}
        if target:
            value.update(source=source, target=target)
        return json.loads(wink.output("translate-align " + json.dumps(value), "translate.txt"))
    plain, styled, kept = False, True, True
    given = align([[0, "I ", False], [2, "read ", False], [1, "the book ", False], [2, "you ", False],
                   [3, "recommended ", False], [2, "to me ", False], [0, "yesterday", False], [4, ".", False]],
                  [[0, False, plain], [1, False, styled], [2, False, plain], [3, False, styled], [4, False, plain]])
    check("words a translation moves go to the plain words around a link, in the order they read",
          given == ["I read ", "the book", " you ", "recommended", " to me yesterday."], given)
    given = align([[5, "Run ", False], [6, "npm install", True], [None, " ", False], [7, "and then restart the server.", False]],
                  [[5, False, plain], [6, kept, plain], [7, False, plain]])
    check("code stays as it is, and the words after it after it", given == ["Run ", None, " and then restart the server."], given)
    given = align([[None, "Hello world", False]], [[0, False, plain], [1, False, styled]])
    check("words the translation doesn't place go to plain words, not into a link", given == ["Hello world", ""], given)
    given = align([[0, "Feral cats are a ", False], [2, "harmful ", False], [1, "pest ", False], [2, "to the environment.", False]],
                  [[0, False, plain], [1, False, styled], [2, False, plain]])
    check("a link keeps its own words when the translation puts others' before them (una plaga perjudicial: a harmful pest)",
          given == ["Feral cats are a harmful ", "pest", " to the environment."], given)
    given = align([[0, "The domestic cat ", False], [1, "(", False], [2, "Felis catus),[", False], [5, "1", False], [6, "] ", False],
                   [7, "commonly called a cat.", False]],
                  [[0, False, plain, "El gato doméstico"], [1, False, plain, " ("], [2, False, styled, "Felis catus"],
                   [3, False, plain, "),"], [4, False, styled, "["], [5, False, styled, "1"], [6, False, styled, "]"],
                   [7, False, plain, " llamado comúnmente gato."]])
    check("brackets and commas a translation glues onto the words before them go back to their own place (not into italics)",
          given == ["The domestic cat ", "(", "Felis catus", "),", "[", "1", "]", " commonly called a cat."], given)
    given = align([[0, "See ", False], [2, "[note", False], [3, "]", False]],
                  [[0, False, plain, "Ver "], [1, False, styled, "["], [2, False, styled, "nota"], [3, False, styled, "]"]])
    check("...and onto the words after them", given == ["See ", "[", "note", "]"], given)
    given = align([[0, "economy", False]], [[0, False, styled, "Wirtschaft"]], "de", "en")
    check("a menu's label keeps its capital letter (Wirtschaft: economy, as the framework has it)", given == ["Economy"], given)
    given = align([[0, "économie", False]], [[0, False, styled, "Wirtschaft"]], "de", "fr")
    check("(in any language)", given == ["Économie"], given)
    given = align([[0, "to edit", False]], [[0, False, styled, "Editar"]], "es", "en")
    check("...and a one-word label in the infinitive reads as one in English (Editar: Edit, not to edit)", given == ["Edit"], given)
    given = align([[0, "To look for", False]], [[0, False, plain, "Buscar"]], "es", "en")
    check("(a verb and its words)", given == ["Look for"], given)
    given = align([[0, "to read the article", False]], [[0, False, plain, "Leer el artículo"]], "es", "en")
    check("(longer words keep theirs)", given == ["To read the article"], given)
    given = align([[0, "40 cities protest", False]], [[0, False, plain, "40 Städte protestieren"]], "de", "en")
    check("(a block that starts with a number stays as it is)", given == ["40 cities protest"], given)
    given = align([[0, "iPhone sales fall", False]], [[0, False, plain, "Ventas del iPhone caen"]], "es", "en")
    check("(and a word with capitals of its own)", given == ["iPhone sales fall"], given)
    given = align([[0, "economy", False]], [[0, False, styled, "経済"]], "ja", "en")
    check("(from a language without capital letters too)", given == ["Economy"], given)
    given = align([[0, "www.example.com", False]], [[0, False, plain, "ウェブサイト"]], "ja", "en")
    check("(but not an address)", given == ["www.example.com"], given)
    given = align([[0, "(", False], [1, "see note", False], [2, ")", False]],
                  [[0, False, plain, "("], [1, False, styled, "Ver nota"], [2, False, plain, ")"]], "es", "en")
    check("(the first words after a bracket)", given == ["(", "See note", ")"], given)

    def button(state):
        found = lines(window(state), "translate button=")
        return found[0].split("translate button=", 1)[1] if found else "?"

    def chip(state):  # the bar's button: its help and where it is, or "-"
        return button(state).split(" tab=", 1)[0]

    def offer(state):  # what the page in front can do: "none", "offered es>en"…
        return button(state).split(" tab=", 1)[1].split(" keeps=", 1)[0] if " tab=" in button(state) else "?"

    def keeps(state):
        return button(state).split(" keeps=", 1)[1].split(" download=", 1)[0] if " keeps=" in button(state) else "?"

    def requests(state):  # how many requests the Translation framework had for the page
        return int(button(state).split(" requests=", 1)[1].split()[0]) if " requests=" in button(state) else -1

    def at(path):  # the page at that address, loaded (in a tab that translates as it goes, its title changes)
        return lambda s: "loading=false" in front(s) and wink.evaluate("location.pathname") == f"ok {path}"

    def attribute(element, name):
        answer = wink.evaluate(f"document.getElementById('{element}').getAttribute('{name}')")
        return answer.removeprefix("ok ") if answer.startswith("ok ") else answer

    def loaded(title):
        return lambda s: active(s) == title and "loading=false" in front(s)

    def menu():
        return [line for line in wink.output("menu View", "menubar.txt").splitlines() if "Transl" in line or "Original" in line]

    def text(element, html=False):
        answer = wink.evaluate(f"document.getElementById('{element}').{'innerHTML' if html else 'textContent'}")
        return answer.removeprefix("ok ") if answer.startswith("ok ") else answer

    def click_chip(state):
        at = chip(state).split(" at=", 1)[1].split(",")
        wink.run(f"click {at[0]} {at[1]}")

    wink.run("translate-languages en")  # (the languages this copy takes you to read)
    before = len(lines(wink.state(), "browser window:"))
    wink.run(f"new-window {web}/tr/es")
    wink.wait("(a page in Spanish)", lambda s: len(lines(s, "browser window:")) == before + 1 and loaded("Página española")(s))
    state = wink.wait("a page in a language you don't read is offered in yours", lambda s: offer(s) == "offered es>en", timeout=10)
    check("...with a button in the bar that says so",
          chip(state).startswith("This page is in Spanish. Click to translate it to English at="), chip(state))
    check("...and View › Translate to English", menu() == ["Translate to English"], menu())

    original_two = text("two", html=True)
    click_chip(state)
    state = wink.wait("a click on it translates the page, on the Mac", lambda s: offer(s) == "translated es>en", timeout=60)
    check("(and the click doesn't start editing the address)", "address editing=false" in window(state),
          lines(window(state), "address editing="))
    check("...where its words are", "cat" in text("one").lower() and "gato" not in text("one"), text("one"))
    check("(headings and lists too)", "cat" in text("heading").lower() and "apples" in text("list").lower(),
          (text("heading"), text("list")))
    link, bold, two = text("book"), text("bold"), text("two")
    check("a link keeps its own words, translated, and goes where it went",
          link.strip() and "libro" not in link and wink.evaluate("document.getElementById('book').getAttribute('href')") == "ok /tr/libro",
          (link, text("two", html=True)))
    check("...and a bold word its own", bold.strip() and bold != "recomendaste", (bold, text("two", html=True)))
    check("...in a sentence that reads in its order", "book" in two and two.index(link.strip()) < two.index(bold.strip())
          and not any(word in two for word in ("Ayer", "leí", "semana")), two)
    check("code stays as it is", text("cmd") == "npm install" and "server" in text("run"), text("run", html=True))
    check('words a page marks translate="no" or notranslate stay as they are',
          text("keep") == "Bienvenidos a la casa de Juan" and text("note") == "Hasta luego, amigos míos", (text("keep"), text("note")))
    check("what's typed in a field isn't touched", wink.evaluate("document.getElementById('field').value") == "ok Hola, ¿cómo estás?",
          wink.evaluate("document.getElementById('field').value"))
    check("(numbers stay in their place)", "3" in text("count") and "brothers" in text("count").lower(), text("count"))
    state = wink.wait("the tab's name is translated too", lambda s: "page" in active(s).lower() and "Página" not in active(s))
    recent = wink.output("menu History", "menubar.txt")
    check("...but History keeps the page's own", "Página española" in recent and active(state) not in recent, recent)
    check("the button says it's translated", chip(state).startswith("Translated from Spanish. Click to show the original"), chip(state))
    check("...and the menu offers the original", menu() == ["Show Original"], menu())

    wink.run("eval later()")
    wink.wait("what the page shows later is translated as it comes", lambda s: "library" in text("later").lower(), timeout=10)
    wink.run("eval change()")
    wink.wait("...and words the page changes itself", lambda s: "dog" in text("one").lower(), timeout=10)

    wink.run("menu-pick View | Show Original")
    state = wink.wait("Show Original puts the page's words back", lambda s: offer(s) == "offered es>en" and text("heading") == "El gato duerme en el sofá")
    check("...links and all, as they were", text("two", html=True) == original_two, (text("two", html=True), original_two))
    wink.wait("...and the tab's name", lambda s: active(s) == "Página española")
    check("...what it showed later too", text("later") == "La biblioteca abre a las nueve de la mañana.", text("later"))
    check("...but the words the page changed itself are the page's", text("one") == "El perro come en la cocina.", text("one"))
    check("(and the bar offers to translate it again)", chip(state).startswith("This page is in Spanish."), chip(state))
    wink.run("eval later()")
    time.sleep(2)
    check("(after which nothing more is translated)", wink.evaluate("document.querySelectorAll('#later')[1].textContent")
          == "ok La biblioteca abre a las nueve de la mañana.", wink.evaluate("document.querySelectorAll('#later')[1].textContent"))

    # The tab goes on translating Spanish, until Show Original.
    wink.run("menu-pick View | Translate to English")
    wink.wait("(translated again)", lambda s: offer(s) == "translated es>en", timeout=60)
    wink.run(f"navigate {web}/tr/es2")
    wink.wait("(another page in Spanish, in that tab)", at("/tr/es2"))
    state = wink.wait("the tab translates the next page in that language by itself, as Chrome does",
                      lambda s: offer(s) == "translated es>en" and "children" in text("one").lower(), timeout=60)
    wink.run(f"navigate {web}/tr/en")
    state = wink.wait("a page in a language you read is offered nothing", lambda s: loaded("English page")(s) and offer(s) == "none")
    time.sleep(2.5)  # (its second look)
    state = wink.state()
    check("...no button, and the menu's item can't be chosen", chip(state) == "-" and menu() == ["Translate Page (off)"],
          (chip(state), menu()))
    check("(but the tab still translates Spanish)", keeps(state) == "es", keeps(state))
    wink.run(f"navigate {web}/tr/mislabeled")
    wink.wait("a page that says it's English but is written in Spanish is taken by its words",
              lambda s: at("/tr/mislabeled")(s) and offer(s) == "translated es>en", timeout=60)
    wink.run("menu-pick View | Show Original")
    wink.wait("(Show Original)", lambda s: offer(s) == "offered es>en" and keeps(s) == "-")
    wink.run(f"navigate {web}/tr/libro")
    wink.wait("(another page in Spanish)", lambda s: loaded("El libro")(s) and offer(s) == "offered es>en", timeout=10)
    time.sleep(2.5)
    check("after Show Original, the next page in Spanish is only offered", offer(wink.state()) == "offered es>en"
          and "libro" in text("one"), (offer(wink.state()), text("one")))

    # A language you read isn't offered.
    wink.run("translate-languages en,fr", f"navigate {web}/tr/fr")
    wink.wait("(a page in French)", loaded("Page française"))
    time.sleep(2.8)
    check("a page in another language you read isn't offered", offer(wink.state()) == "none", offer(wink.state()))
    wink.run("translate-languages en", "reload")
    wink.wait("(one you don't, again)", lambda s: loaded("Page française")(s) and offer(s) == "offered fr>en", timeout=10)

    # Settings › General › "Offer to translate pages in other languages", off: no button, the menu still translates.
    wink.run("offer-translation off", f"navigate {web}/tr/es2")
    state = wink.wait("(a page in Spanish, with the offer turned off)", lambda s: loaded("Segunda página")(s) and offer(s) == "offered es>en",
                      timeout=10)
    check("with the offer turned off in Settings, the bar shows no button", chip(state) == "-", chip(state))
    check("...but View › Translate to English is there", menu() == ["Translate to English"], menu())
    wink.run("menu-pick View | Translate to English")
    state = wink.wait("...and translates", lambda s: offer(s) == "translated es>en", timeout=60)
    check("(then the button shows, to go back)", chip(state).startswith("Translated from Spanish."), chip(state))
    wink.run("menu-pick View | Show Original", "offer-translation on")
    wink.wait("(the original, and the offer on again)", lambda s: offer(s) == "offered es>en" and chip(s).startswith("This page is in Spanish."))

    # What's on screen comes first, the page's text before its menu, each block's words as soon as they're done.
    # (The framework does one thing at a time: what goes to it first shows first.)
    wink.run(f"navigate {web}/tr/order")
    wink.wait("(a page with a menu above two long paragraphs and a short one)",
              lambda s: loaded("Orden")(s) and offer(s) == "offered es>en", timeout=10)
    wink.run("menu-pick View | Translate to English")
    next_then, deadline = None, time.time() + 40
    while next_then is None and time.time() < deadline:
        if not text("long").startswith("El pueblo"):
            next_then = text("next")
        else:
            time.sleep(0.1)
    check("each block's words show as soon as they're done: the first paragraph while the next is still at work",
          next_then is not None and next_then.startswith("El pueblo"), (next_then or "(the first never was)")[:90])
    wink.wait("(the whole page)", lambda s: offer(s) == "translated es>en", timeout=90)
    order = json.loads(wink.evaluate("JSON.stringify(window.order)").removeprefix("ok "))
    check("the page's own text comes first, from the top down, and its menu after it, though the menu is above it",
          order[:3] == ["long", "next", "short"] and sorted(order[3:9]) == ["m1", "m2", "m3", "m4", "m5", "m6"], order)
    check("...then what VoiceOver reads on screen, before the text further down; and what it reads there after that",
          order[9:] == ["b1", "far", "b2"], order)
    wink.run("menu-pick View | Show Original")
    wink.wait("(the original)", lambda s: offer(s) == "offered es>en" and text("short") == "El sol sale por el este.")

    # An encyclopedia's references: the framework glues their brackets onto the words beside them.
    wink.run(f"navigate {web}/tr/ref")
    wink.wait("(an encyclopedia's paragraph, with references)", lambda s: loaded("Referencias")(s) and offer(s) == "offered es>en",
              timeout=10)
    wink.run("menu-pick View | Translate to English")
    wink.wait("(translated)", lambda s: offer(s) == "translated es>en" and "cat" in text("lead").lower(), timeout=60)
    check("references keep their brackets, and the words in italics before them only their own",
          text("r1") == "[1]" and text("r2") == "[2]" and text("sci").strip() and not any(c in text("sci") for c in "[](),"),
          text("lead", html=True))
    wink.run("menu-pick View | Show Original")
    wink.wait("(the original)", lambda s: offer(s) == "offered es>en" and text("sci") == "Felis catus")
    wink.run(f"navigate {web}/tr/pair")
    wink.wait("(links side by side, a space apart)", lambda s: loaded("Pares")(s) and offer(s) == "offered es>en", timeout=10)
    wink.run("menu-pick View | Translate to English")
    wink.wait("(translated)", lambda s: offer(s) == "translated es>en" and "naturalist" in text("pair").lower(), timeout=60)
    check("two links side by side keep the space between them, each its own word",
          "Carlos Linneo" in text("pair") and text("first") == "Carlos" and text("last") == "Linneo", text("pair", html=True))
    wink.run("menu-pick View | Show Original")
    wink.wait("(the original)", lambda s: offer(s) == "offered es>en" and text("pair").startswith("Lo describió"))

    # A news site's page: one-word labels keep their capitals, and words in attributes are translated, those that
    # show and those read out; a box being typed in, and the styles and scripts the page adds later, aren't.
    wink.run(f"navigate {web}/tr/labels")
    wink.wait("(a news site's page)", lambda s: loaded("Noticias del día")(s) and offer(s) == "offered es>en", timeout=10)
    wink.run("menu-pick View | Translate to English")
    state = wink.wait("(translated)", lambda s: offer(s) == "translated es>en" and "government" in text("headline").lower(), timeout=60)
    menu_labels = [text(item) for item in ("m1", "m2", "m3")]
    check("a menu's one-word labels keep their capital letters", all(label[:1].isupper() for label in menu_labels)
          and not any(label in ("Portada", "Comunidad", "Ayuda") for label in menu_labels), menu_labels)
    check("...and a label in the infinitive reads as one (Editar: Edit)", text("edit") == "Edit", text("edit"))
    check("a search box's placeholder is translated", "search" in attribute("search", "placeholder").lower(),
          attribute("search", "placeholder"))
    check("...and a button's label, as a label (Buscar: not to look for)", attribute("go", "value") not in ("Buscar", "")
          and attribute("go", "value")[:1].isupper() and not attribute("go", "value").lower().startswith("to "), attribute("go", "value"))
    check("...but not a button's the form sends with it", attribute("named", "value") == "Enviar", attribute("named", "value"))
    check("(a reset button's)", attribute("clear", "value") not in ("Borrar todo", ""), attribute("clear", "value"))
    check("a picture's description is translated (for VoiceOver, and when it can't show)",
          "cat" in attribute("pic", "alt").lower(), attribute("pic", "alt"))
    check("...a tooltip", "share" in attribute("share", "title").lower(), attribute("share", "title"))
    check("...and what VoiceOver reads for a button or a link", "close" in attribute("close", "aria-label").lower()
          and "share" in attribute("share", "aria-label").lower(), (attribute("close", "aria-label"), attribute("share", "aria-label")))
    check("(an abbreviation's meaning)", "united nations" in attribute("org", "title").lower(), attribute("org", "title"))
    check('(but not those a page marks translate="no")', attribute("own", "title") == "El nombre de la casa", attribute("own", "title"))
    check("(nor a style's title, which names its set of styles)",
          wink.evaluate("document.querySelector('style[title]').title") == "ok Estilo de la página"
          and wink.evaluate("getComputedStyle(headline).color") == "ok rgb(1, 2, 3)",
          (wink.evaluate("document.querySelector('style[title]').title"), wink.evaluate("getComputedStyle(headline).color")))
    check("a box being typed in isn't translated", text("draft") == "Escribe aquí tu comentario sobre la noticia.", text("draft"))
    check("a language switcher's codes stay as they are (a translation reads ES | EN | DE as is | in | of)",
          text("langs") == "ES | EN | DE", text("langs"))
    check("words the page says are in another language stay as they are, in a sentence that's translated",
          text("word") == "Gemütlichkeit" and "winter" in text("quote").lower(), text("quote"))
    check("...and links to the page in other languages, by their own names", text("others") == "FrançaisDeutsch", text("others"))
    wink.run("eval late()")
    wink.wait("a field the page adds later has its placeholder translated as it comes",
              lambda s: "mail" in attribute("late-field", "placeholder").lower(), timeout=10)
    time.sleep(1.5)  # (another round of the translator's)
    check("...but not the words typed in a box", text("draft") == "Hola, escribo esto ahora mismo en la caja."
          and text("typed") == "Y una línea nueva que acabo de escribir.", (text("draft"), text("typed")))
    check("...nor a style the page adds", text("late-style").startswith("/* La nota en rojo")
          and wink.evaluate("getComputedStyle(own).color") == "ok rgb(200, 0, 0)", text("late-style"))
    check("...nor a script", text("late-script").startswith("/* Cuenta las veces"), text("late-script"))
    wink.run("eval relabel()")
    wink.wait("a placeholder the page changes is translated again", lambda s: "recipe" in attribute("search", "placeholder").lower(),
              timeout=10)
    wink.run("menu-pick View | Show Original")
    wink.wait("Show Original puts the attributes' words back too",
              lambda s: offer(s) == "offered es>en" and attribute("go", "value") == "Buscar" and attribute("pic", "alt")
              == "Un gato negro durmiendo en una silla" and active(s) == "Noticias del día")
    check("...each as the page had it", [attribute(e, n) for e, n in (("share", "title"), ("share", "aria-label"), ("close", "aria-label"),
                                                                      ("clear", "value"), ("late-field", "placeholder"))]
          == ["Compartir en las redes sociales", "Compartir este artículo", "Cerrar la ventana", "Borrar todo", "Tu correo electrónico"],
          [attribute(e, n) for e, n in (("share", "title"), ("share", "aria-label"), ("close", "aria-label"), ("clear", "value"),
                                         ("late-field", "placeholder"))])
    check("...and the one the page changed itself is the page's", attribute("search", "placeholder") == "Buscar recetas de cocina"
          and text("m1") == "Portada", (attribute("search", "placeholder"), text("m1")))

    # A label the page repeats goes to the framework once.
    wink.run(f"navigate {web}/tr/repeat")
    wink.wait("(a page with the same label in a dozen places)", lambda s: loaded("Repetidos")(s) and offer(s) == "offered es>en",
              timeout=10)
    wink.run("menu-pick View | Translate to English")
    state = wink.wait("(translated)", lambda s: offer(s) == "translated es>en", timeout=60)
    more = json.loads(wink.evaluate("JSON.stringify([...document.querySelectorAll('.more')].map(p => p.textContent)"
                                    ".concat(document.getElementById('more').title))").removeprefix("ok "))
    check("a label the page repeats is translated in every place, a tooltip too", len(more) == 13 and len(set(more)) == 1
          and "read" in more[0].lower(), more)
    check("...with one request to the framework for it (three for the page, its heading and title too)", requests(state) == 3,
          requests(state))
    wink.run("menu-pick View | Show Original")
    wink.wait("(the original)", lambda s: offer(s) == "offered es>en" and text("top").startswith("Las noticias"))

    # A private window: on the Mac, so as anywhere.
    wink.run(f"private {web}/tr/es2")
    wink.wait("(a private window)", lambda s: "private=true" in s and loaded("Segunda página")(s))
    wink.wait("a private window's page is offered too", lambda s: offer(s) == "offered es>en", timeout=10)
    wink.run("menu-pick View | Translate to English")
    wink.wait("...and translated", lambda s: offer(s) == "translated es>en" and "children" in text("one").lower(), timeout=60)
    wink.run("close-window")
    wink.wait("(the private window closed)", lambda s: "private=true" not in s)

    wink.run("translate-languages system")
    while len(lines(wink.state(), "browser window:")) > before:
        n = len(lines(wink.state(), "browser window:"))
        wink.run("close-window")
        wink.wait("(this section's windows closed)", lambda s, n=n: len(lines(s, "browser window:")) < n)


def main():
    web = serve(Site)
    certificate = self_signed()
    secure, either = serve(Site, certificate), serve_either(Site, certificate)
    web_url = f"http://127.0.0.1:{web.server_address[1]}"
    secure_url = f"https://127.0.0.1:{secure.server_address[1]}"
    global WEB_PORT, DOOR, EAR, TRUSTED_KEYS
    WEB_PORT, DOOR, EAR = web.server_address[1], Door(), Ear()
    trusted_certificate, TRUSTED_KEYS = trusted_signed()
    trusted = serve(Site, trusted_certificate)
    plain, tls, nothing = WEB_PORT, secure.server_address[1], closed_port()
    for host, https_port in ((PLAIN_HOST, nothing), (SILENT_HOST, DOOR.port), (UNSIGNED_HOST, tls), (SECURE_HOST, tls),
                             (LONE_HOST, nothing)):
        RULES.extend([f"MAP {host}:443 127.0.0.1:{https_port}", f"MAP {host}:80 127.0.0.1:{plain}"])
    # The first rule that fits wins: the HTTPS-only name's own two ports go before its catch-all.
    RULES[:0] = [f"MAP {STRICT_HOST}:443 127.0.0.1:{tls}", f"MAP {STRICT_HOST}:80 127.0.0.1:{plain}"]
    RULES.append(f"MAP {VAULT_HOST}:{VAULT_PORT} 127.0.0.1:{either.server_address[1]}")
    RULES.append(f"MAP {TRUSTED_HOST}:443 127.0.0.1:{trusted.server_address[1]}")
    # A name that doesn't exist; and should the engine ask Google about the
    # network after a certificate error, the question ends up here, on record.
    RULES.extend([f"MAP {MISSING_HOST} ~NOTFOUND", f"MAP *.gstatic.com:80 127.0.0.1:{plain}",
                  f"MAP *.google.com:80 127.0.0.1:{plain}", f"MAP {FRAME_HOST} 127.0.0.1", f"MAP {THIRD_HOST} 127.0.0.1"])
    RULES.extend(rule for host in TRACE_HOSTS for rule in (f"MAP {host} 127.0.0.1", f"MAP *.{host} 127.0.0.1"))
    RULES.extend(f"MAP {host} 127.0.0.1" for host in (BEFORE_HOST, DURING_HOST, BOTH_HOST, NAP_HOST, NAP_WORKER_HOST))
    RULES.extend(rule for host in HISTORY_HOSTS for rule in (f"MAP {host} 127.0.0.1", f"MAP *.{host} 127.0.0.1"))
    RULES.extend(f"MAP {host} 127.0.0.1" for host in OFTEN_HOSTS)
    RULES.append(f"MAP {TASK_FRAME_HOST} 127.0.0.1")
    RULES.extend(rule for host in REPORT_HOSTS for rule in (f"MAP {host} 127.0.0.1", f"MAP *.{host} 127.0.0.1"))
    # (Should a tracker get past the blocker, what it's asked goes to this Mac, never to the tracker.)
    RULES.extend(rule for host in REPORT_TRACKERS for rule in (f"MAP {host} 127.0.0.1", f"MAP *.{host} 127.0.0.1"))
    # Google's online spelling service, and where Chromium elsewhere fetches its dictionaries from:
    # whatever is asked of them is noted down (and nothing should be).
    RULES.extend([f"MAP www.googleapis.com 127.0.0.1:{EAR.port}", f"MAP *.gvt1.com 127.0.0.1:{EAR.port}"])
    # The search engine: a search a test makes goes nowhere (where the tab was sent is all a test looks at).
    RULES.extend(["MAP duckduckgo.com ~NOTFOUND", "MAP *.duckduckgo.com ~NOTFOUND"])
    wink = Wink()
    try:
        for function in sections:
            if ONLY and function.__name__ not in ONLY:
                continue
            print(f"— {function.__name__}: {function.__doc__.strip().splitlines()[0]}", flush=True)
            launches, before = wink.launches, ended(wink.state())
            function(wink, web_url, secure_url)
            # Only a page that holds on to its tab has its process ended, and only these sections make one.
            if function.__name__ not in ("dialogs", "crashed", "stuck"):
                now = ended(wink.state())
                check("and no page's process was ended to get past it", now == (before if wink.launches == launches else 0),
                      f"{before} -> {now}")
    finally:
        Site.release.set()
        Site.signal.set()
        wink.quit()
        if failures or os.environ.get("WINK_UX_KEEP"):
            print("kept " + WORK)
        else:
            shutil.rmtree(WORK, ignore_errors=True)
    if failures:
        print(f"\n{len(failures)} failed: " + "; ".join(failures))
        sys.exit(1)
    print("\nall passed")


if __name__ == "__main__":
    main()
