<p align="center">
  <a href="https://wink.minnebo.ai"><img src="docs/images/banner.jpg" alt="Wink: a private browser where AI agents work in plain sight" width="100%"></a>
</p>

<p align="center">
  <b>A private, agentic web browser for macOS, built on Chromium.</b><br>
  Give Claude Code a real browser, and watch it work.
</p>

<p align="center">
  <a href="https://github.com/wink-browser/releases/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/wink-browser/releases?style=flat-square&label=release&labelColor=12151F&color=065FB1"></a>
  <a href="https://github.com/wink-browser/wink/actions/workflows/ci.yml"><img alt="CI" src="https://img.shields.io/github/actions/workflow/status/wink-browser/wink/ci.yml?branch=main&style=flat-square&label=CI&labelColor=12151F"></a>
  <a href="LICENSE"><img alt="Apache 2.0" src="https://img.shields.io/badge/license-Apache--2.0-065FB1?style=flat-square&labelColor=12151F"></a>
  <img alt="macOS 14 or later on Apple silicon" src="https://img.shields.io/badge/macOS-14%2B%20%C2%B7%20Apple%20silicon-FC9A7C?style=flat-square&logo=apple&logoColor=white&labelColor=12151F">
  <a href="docs/AGENTS.md#tools"><img alt="37 MCP tools" src="https://img.shields.io/badge/MCP-37%20tools-FC9A7C?style=flat-square&labelColor=12151F"></a>
  <img alt="Chromium 156" src="https://img.shields.io/badge/engine-Chromium%20156-065FB1?style=flat-square&labelColor=12151F">
</p>

<p align="center">
  <a href="https://wink.minnebo.ai/download"><b>Download for Mac</b></a>
  &nbsp;·&nbsp;
  <a href="https://wink.minnebo.ai">Website</a>
  &nbsp;·&nbsp;
  <a href="https://wink.minnebo.ai/vs-playwright">Wink vs Playwright</a>
  &nbsp;·&nbsp;
  <a href="plugin">Claude plugin</a>
  &nbsp;·&nbsp;
  <a href="docs/AGENTS.md">Agent docs</a>
  &nbsp;·&nbsp;
  <a href="CONTRIBUTING.md">Contribute</a>
</p>

<br>

<p align="center">
  <img src="docs/images/wink-at-work.jpg" alt="Wink while Claude Code fills in a sign-up form on localhost. A soft aurora rims the page, Wink's eye points at the Create workspace button, and an activity log lists every step above Pause and Stop." width="100%">
</p>

Wink is a native Mac browser (AppKit and SwiftUI) on the Chromium engine. Agents are first-class: a built-in [MCP](https://modelcontextprotocol.io) server lets Claude Code, or any MCP client, browse with Wink, in fewer steps than Playwright. You see every step, and Wink asks before anything consequential.

## Why Wink

<table>
  <tr>
    <td width="33%" valign="top">
      <h3>Built for agents</h3>
      Every action reports only what it changed, refs survive re-renders, and <code>batch</code> does a whole task in one call. Agents need fewer turns and tokens than with Playwright MCP.
    </td>
    <td width="33%" valign="top">
      <h3>In plain sight</h3>
      A soft aurora rims the page, Wink's eye glides to each step, and an activity log offers Pause and Stop. Wink asks before an agent sends, buys, deletes or connects.
    </td>
    <td width="33%" valign="top">
      <h3>Private by default</h3>
      93k tracker and ad domains blocked, click IDs taken out of links, HTTPS upgrades, no third-party cookies, Global Privacy Control. No account, no debugging port, the Chromium sandbox on.
    </td>
  </tr>
</table>

## Quick start

**1. Install.** Pick one:

- **From Claude Code, with the plugin.** Wink has a [plugin for Claude](plugin): the browser tools, plus skills that teach Claude to use them well.

  ```
  /plugin install wink-browser --marketplace wink-browser/wink
  ```

  Then run `/wink-browser:setup`. Claude says what it is about to download, and installs the signed, notarized Wink app once you agree.

- **By hand.** [Download Wink](https://wink.minnebo.ai/download) (signed and notarized), drag it to Applications and open it once. If [Claude Code](https://claude.com/claude-code) is on your Mac and doesn't have the plugin, Wink adds itself to Claude Code's MCP servers.

Either way, nothing opens until an agent uses a tool; then Wink opens by itself.

**2. Ask.** In any Claude Code session:

> Open localhost:3000 in Wink, sign up with a test account, and tell me what errors show up in the console.

The first time, Wink asks whether to let Claude Code browse.

**3. Go headless (optional).** For parallel sessions or CI, give each agent a private, invisible, throwaway Wink. With the plugin, start Claude with `WINK_MCP_HEADLESS=1` in its environment. Without it:

```sh
claude mcp add --scope user wink-headless -- /Applications/Wink.app/Contents/MacOS/wink-mcp --headless
```

<details>
<summary>Adding Wink by hand, or to another MCP client</summary>

<br>

```sh
claude mcp add --scope user wink -- /Applications/Wink.app/Contents/MacOS/wink-mcp
```

Any client that speaks MCP over stdio works the same way:

```json
{ "mcpServers": { "wink": { "command": "/Applications/Wink.app/Contents/MacOS/wink-mcp" } } }
```

To stop Wink adding itself, turn it off in **Settings › Agents** or run `claude mcp remove wink`; it won't add itself again.

</details>

## With flock

<p align="center">
  <a href="https://theflock.sh"><img src="docs/images/flock.png" width="96" alt="flock"></a>
</p>

[flock](https://theflock.sh) runs a room of coding agents side by side: flock is where agents work, Wink is where they check it. Every Claude Code agent in flock can use Wink with no setup, and each one shows up under its own name and project ("Nova · storefront") with its own tabs, so **Close All** closes just that agent's. flock shows the page each agent has open in Wink on its thread.

## Wink vs Playwright

Same agent, same prompts, both browsers headless and private. Claude Sonnet 5.5 ran eleven browser tasks three times in each. Wink 0.8.1 was against Playwright MCP 0.0.85, with Playwright's network, storage, PDF and DevTools options turned on.

| | Tool calls | Time | Input tokens | Tasks done |
|---|:---:|:---:|:---:|:---:|
| **Wink** | **21% fewer** | **28% less** | **46% fewer** | 33 / 33 |
| Playwright MCP | | | | 33 / 33 |

Wink was faster on each of the eleven tasks and never needed more steps. Two more comparisons:

- **Real websites:** on six public sites (Sauce Demo, The Internet, TodoMVC, Hacker News, GitHub, MDN), Wink needed 16% fewer steps and 30% fewer tokens with Sonnet, and 56% fewer steps and 53% fewer tokens with Haiku.
- **Many at once:** eight scripted sessions side by side finished about 3× faster, using 31% less memory.

<p align="center">
  <a href="https://wink.minnebo.ai/vs-playwright"><img src="docs/images/vs-playwright.jpg" alt="Seconds per task, Wink against Playwright MCP, for eleven tasks: Wink is faster on each, for example 7.2 against 13.0 seconds for a file upload and 9.1 against 15.3 for going offline." width="560"></a>
</p>

**When Playwright is still the tool:** Wink runs on Macs, on Chromium. For test suites on Linux or Windows servers, in Firefox's and Safari's own engines, or headless by the hundred on a server farm, use Playwright. Wink's `export_test` writes the Playwright tests those servers run, so you can use both. Full method and every number: [wink.minnebo.ai/vs-playwright](https://wink.minnebo.ai/vs-playwright).

## What agents can do

Each of the 37 tools is built to save a model turn. `find` returns just the matching controls in milliseconds. Each action replies with what changed: dialogs that opened, controls that changed state, text that updated. `batch` runs up to 40 steps across page loads, by CSS selector, visible text or field label.

| | Tools |
|---|---|
| **Tabs** | `tabs_list` `get_active_tab` `tab_open` `tab_close` `tab_focus` |
| **Navigate** | `navigate` `go_back` `go_forward` `reload` `wait_for` |
| **Look** | `find` `snapshot` `read_page` `screenshot` `get_selection` |
| **Act** | `click` `type` `fill_form` `select_option` `press_key` `hover` `scroll` `drag` `upload_file` `handle_dialog` `batch` |
| **Develop** | `console_logs` `network_requests` `evaluate` `emulate` `mock_network` `storage` |
| **Keep** | `verify` `export_test` `trace` `record` `save_pdf` |

Web developers get a workbench on `localhost`: requests in full with headers and bodies, mocks and offline mode, cookies and storage, phone sizes and dark mode, and JavaScript without prompts. `export_test` turns an agent's exploration into a Playwright test, and Wink's own CI runs those tests in Chromium, Firefox and WebKit. Details in [docs/AGENTS.md](docs/AGENTS.md).

## You stay in charge

- **You see it.** A thin aurora rims the page an agent is using, Wink's eye moves to each target and winks on every click, and the activity pill lists every step.
- **You can stop it.** Pause or Stop in the pill, <kbd>⇧⌘.</kbd> stops every agent, and clicking into an agent's page pauses it.
- **It asks first.** Before an agent sends, buys, deletes, uploads or connects, Wink asks you. After a burst of such actions on one site, it checks in.
- **It sees only what you share.** Agents use the tabs they open or the tabs you share with <kbd>⇧⌘E</kbd>, and nothing else.

## And it's a good browser

- **Native and fast.** No web-based browser chrome. Ready in about 265 ms, instant tab switching, and idle tabs sleep (five tabs: 858 MB → 421 MB), sooner when your Mac runs short of memory or is in Low Power Mode. A tab that sleeps keeps its Back and Forward and where you were on the page, as in Chrome; one with something typed in it stays awake, and so does one whose sleep would break another tab of the site. Wink follows the Mac's display settings as Apple's apps do: with Increase Contrast its lines firm up and the tab in front is outlined, with Reduce Transparency it goes solid, with Reduce Motion it holds still, and pages are told of each.
- **Winky, an assistant on the page.** Press <kbd>⌘J</kbd> and a prompt bar floats over the page, running on Claude or your local Claude Code. <kbd>⌥⌘J</kbd> opens her sidebar for longer conversations.
- **The everyday things, done carefully.** Downloads go to the folder you choose in Settings, or Wink asks where to save each one, as Safari and Chrome can; they pause, resume and try again, and carry on when you close their tab. A private window's downloads never show in an everyday window's list, and leave it when the private window closes; Clear Browsing Data clears the list too, as in Safari. Settings › Privacy › Manage Website Data… lists the sites that keep cookies or other data on your Mac, and removes a site's without visiting it. Finder and the Dock's Downloads stack show how far along a file is (Finder's ✕ stops it), and Wink's Dock icon how many are on their way. <kbd>⇧⌘T</kbd> brings back the tab or window you just closed, and the History menu lists the others. A tab keeps its Back and Forward, and where you were on its page, when Wink quits and opens again, when it's reopened and in a duplicate, as in Safari and Chrome; a page behind or ahead loads only when you go to it. <kbd>⇧⌘⌫</kbd> clears the last hour, today, or everything. Right-click selected words for a link that opens the page on them, highlighted (Copy Link with Highlight). A page that failed says why in plain words (offline, not found, the site's own trouble) and loads by itself once the network is back, and a site with a bad certificate is stopped with a plain explanation. Type a name and Wink tries HTTPS first, and plain http only where a site has nothing else. Turn on search suggestions (Settings › Privacy) and your search engine suggests searches as you type, never for an address or from a private window, and never with your cookies. Type a sum or a conversion ("15% of 84.50", "2^10", "10 km in mi", "72 °F to °C", "1 cup in ml") and the answer is right under it, worked out on your Mac and written your Mac's way; choose it to copy the number. PDFs open right in the tab, in Chromium's viewer, without its Google Drive button. A video's right-click menu floats it in Picture in Picture over your other windows, a streamed video too, as in Safari and Chrome, and View › Enter Picture in Picture floats the page's playing video. What a tab plays shows in Control Center's Now Playing, with the page's title and artist, as in Chrome; an agent's hidden Wink never shows there or takes your media keys. A page can't play sound by itself until you've clicked or typed in it, as in Safari and Chrome (muted video still plays). <kbd>⌘D</kbd> bookmarks a page: the Bookmarks menu lists the latest, then each folder as a menu of its own, which Open in New Tabs opens whole, and the address bar finds them all, with those brought over from another browser. Bookmarks › Bookmark All Tabs… keeps a window's pages in a folder of their own. Bookmarks › Show All Bookmarks (<kbd>⌥⌘B</kbd>) shows them all over the page, by folder, with a search: open, rename or delete them (a whole folder at once, from its heading's menu), and Edit › Undo puts back what you deleted. Bookmarks › Add to Reading List keeps a page to read later, as in Safari, or a link from its right-click menu: the Reading List shows what you haven't read yet first, and keeps a copy of each page, so it still opens when you're offline, on a plane say. History › Show All History (⌘Y) shows your history over the page, by the day of each visit, with a search: open a page from it, or delete pages, or every page of a site. Hold Back or Forward for the pages further along, and export any page as a PDF, or save it whole as one file (File › Save Page As…, <kbd>⇧⌘S</kbd>) that Wink, Chrome and Edge open again with no network. The mouse's other buttons work as in Chrome: the middle button closes the tab it's pressed on and opens a link, or Back's page, in a new tab (as ⌘-click does), and a mouse's own Back and Forward buttons work anywhere in the window. <kbd>⌘←</kbd> and <kbd>⌘→</kbd> go back and forward too, as in Safari and Chrome, unless you're typing, and Chrome's <kbd>⌥⌘←</kbd> and <kbd>⌥⌘→</kbd> switch tabs and <kbd>⇧⌘J</kbd> shows downloads. A tab's menu also closes the tabs below it. What a site may use, such as your camera, microphone or location, is asked once and lasts until you quit, in every window; the privacy shield lists those answers and can ask again. A site that starts several downloads at once asks first. A window that a page opens by itself is held back, the address bar says so, and it is still a click away. A link that belongs to another app asks before it leaves Wink, naming the app. What a page asks with an alert or a question shows on its own tab, so the other tabs stay in reach, and a page that keeps asking can be silenced. A tab or window behind that needs a sign-in or your answer waits with a mark until you go to it, instead of pulling you away from what you're doing. Reloading a page that came from a form asks before sending the form again, and Back to one that its site didn't let be kept says so and offers to send it. A page stuck in a script still reloads, goes back or takes a new address: Wink waits a few seconds, then puts it out of the way. No page can keep you in it: <kbd>⌘W</kbd>, <kbd>⌘T</kbd>, <kbd>⌘N</kbd>, <kbd>⇧⌘T</kbd>, switching tabs and <kbd>⌘Q</kbd> are Wink's before any page sees them, as in Chrome, while every other shortcut goes to the page first, so a web app's own <kbd>⌘S</kbd> or <kbd>⌘F</kbd> still works. Spelling is checked as you type, by the Mac's own spelling checker, and a misspelled word's fixes come first in the right-click menu, in the word's own language. Selected words can be looked up in the Mac's dictionary or translated by the Mac, from the same menu, as in Safari. The Edit menu has Safari's and Chrome's typing commands, in a page's fields as in Wink's own: Delete, Check Document Now (<kbd>⌘;</kbd>) and the Spelling panel (<kbd>⌘:</kbd>), Smart Quotes, Smart Dashes and Text Replacement, and Make Upper Case, Make Lower Case and Capitalize. VoiceOver reads every tab and button by its name: a tab, in the sidebar or along the top, is one button that says what it's up to (playing sound, muted, waiting for an answer), with Close Tab among its actions, as in Safari. Settings can set a page zoom for every site, as in Safari and Chrome, at once in every window; a site you zoom yourself keeps its own. A page in a language you don't read can be translated where it is, on your Mac (View › Translate to English, or the button in the address bar), as in Safari and Chrome: what's on screen first, the page's text before its menus, links and bold words keeping their words, the tab's name, search boxes' hints, buttons, tooltips and what VoiceOver reads, what the page shows later as it comes (never what you type), and the tab goes on translating that language until you choose Show Original. Settings can also set a smallest font size, for pages whose text is too small to read; a page already open follows when it loads again. With the Mac's Reduce Motion on, Wink's own movement holds still: the light around an agent's tab stops turning, its eye stops blinking and appears where it acts instead of gliding there, and what would slide or grow fades in. File › Share… and the right-click menus send a page, a link or a picture through the Mac's Share picker: AirDrop, Messages, Mail, Notes. Handoff offers the page in front to your iPhone or iPad, and a page from Safari on them carries on in Wink, never a private window's page. A tab moves to a window of its own (Window › Move Tab to New Window, or the tab's own menu) with its page as it is, and Window › Merge All Windows brings them back together. Or drag it: onto another window's tabs or into another window, it moves there; let go of outside Wink, it gets a window of its own, right where you let go. A link, an address, a few words or a file opens where you drop it: on a tab, in that tab; on the address bar, in the tab in front; around the tabs, in a new tab. The page's own link goes the other way, as in Safari: drag it from the address bar to the desktop, Mail, Notes or Messages, and it goes with its title. An article can be read on its own in Reader (View › Show Reader, <kbd>⌥⌘R</kbd>, or the button in the address bar): its words and pictures in Wink's own type, light or dark, with no menus, adverts, scripts or trackers, and a link in it opens in the tab. View › Hide Distracting Items… hides a cookie banner, a sign-up box, an ad or a bar that follows you down the page with a click, as in Safari. It stays hidden whenever that page comes back, before it's drawn, even on sites that allow no styles but their own, and the address bar's chip brings it back. Zoom is kept per site and stays after you quit: every tab of the site follows it, the address bar shows it while a page isn't at actual size, and a click there sets it back. A private window starts from the site's zoom and keeps its own changes to itself, and Reader has a zoom of its own, the same for every article. A picture's right-click menu can copy the words in it, read on your Mac as Live Text reads them. Click the lock before the address to see whether the connection is secure, whom the site's certificate was issued to and by, and the certificate itself. ⌘T offers the sites you visit most before you type, from your history on this Mac. Right-click a video or a sound to play or pause it, mute it, loop it, show its controls or put it in full screen, even when its page hid them. Window › Task Manager shows what each tab takes of memory and of the processor, as Chrome's does, and ends a page that runs away with them: its tab says so, and Reload brings it back. View › Listen to Page reads a page's article aloud in the Mac's own voice for its language, marking each sentence and word on the page as it goes, from where you're reading or from what you've selected; a small player over the page pauses it, skips a sentence and sets the speed. Wink › Privacy Report shows the trackers and ad servers Wink blocked on the websites you visited in the last 30 days, by website and by tracker, kept on your Mac alone.
- **Easy to switch.** File › Import from Another Browser… brings logins, history and bookmarks over from Chrome, Arc, Brave, Edge or Vivaldi, on your Mac only, leaving tracker cookies behind. From Safari or Firefox, File › Import Bookmarks from File… takes the bookmarks they export (Safari's .zip as it is, its Reading List into Wink's), and File › Export Bookmarks… writes yours as a file any browser imports.
- **Video that plays.** H.264, AAC and HEVC are built in. DRM streaming (Netflix, Spotify) needs Widevine, which isn't in yet.
- **Updates itself.** Signed Sparkle updates. A daily update check carries anonymous usage counts you can switch off ([details](docs/PRIVACY.md#updates-and-anonymous-counts)).

<details>
<summary>Keyboard shortcuts</summary>

<br>

<table>
  <tr><td><kbd>⌘T</kbd></td><td>Command bar: open, search, switch tab, or ask Wink (<kbd>⌘↩</kbd>)</td></tr>
  <tr><td><kbd>⌘L</kbd></td><td>Edit the address in place, with suggestions as you type</td></tr>
  <tr><td><kbd>⌘J</kbd></td><td>Ask Winky, in a prompt bar over the page</td></tr>
  <tr><td><kbd>⌥⌘J</kbd></td><td>Winky's sidebar, for longer conversations</td></tr>
  <tr><td><kbd>⌘S</kbd></td><td>Toggle the sidebar (hover the left edge to peek)</td></tr>
  <tr><td><kbd>⇧⌘.</kbd></td><td>Stop all agents</td></tr>
  <tr><td><kbd>⇧⌘E</kbd></td><td>Share the current tab with agents</td></tr>
  <tr><td><kbd>⌘1</kbd>…<kbd>⌘9</kbd>, <kbd>⌃Tab</kbd></td><td>Switch tabs</td></tr>
  <tr><td><kbd>⇧⌘T</kbd></td><td>Reopen the tab or window you closed last</td></tr>
  <tr><td><kbd>⌘D</kbd></td><td>Bookmark the page, or remove its bookmark</td></tr>
  <tr><td><kbd>⌘Y</kbd></td><td>Show all history: search it, open from it, delete from it</td></tr>
  <tr><td><kbd>⌥⌘B</kbd></td><td>Show all bookmarks: search, open, rename and delete them</td></tr>
  <tr><td><kbd>⌥⌘L</kbd></td><td>Downloads</td></tr>
  <tr><td><kbd>⌘F</kbd>, <kbd>⌘G</kbd></td><td>Find in page</td></tr>
  <tr><td><kbd>⌘E</kbd></td><td>Find what is selected (shared with other Mac apps)</td></tr>
  <tr><td><kbd>⌥⇧⌘V</kbd></td><td>Paste without the formatting</td></tr>
  <tr><td><kbd>⌥⌘R</kbd></td><td>Reader: the article on its own</td></tr>
  <tr><td><kbd>⌘+</kbd>, <kbd>⌘−</kbd>, <kbd>⌘0</kbd></td><td>Zoom in, zoom out, back to the page zoom of Settings (kept per site)</td></tr>
  <tr><td><kbd>⌘O</kbd></td><td>Open a file from your Mac</td></tr>
  <tr><td><kbd>⇧⌘S</kbd></td><td>Save the page as one file, pictures and all</td></tr>
  <tr><td><kbd>⌥⌘U</kbd></td><td>View the page's source</td></tr>
  <tr><td><kbd>⌥⌘I</kbd></td><td>Developer tools</td></tr>
</table>

</details>

## How it's built

```mermaid
flowchart LR
  client["Claude Code<br/>or any MCP client"] -- stdio --> bridge["wink-mcp"]
  bridge -- "unix socket, 0600" --> server
  subgraph app ["Wink.app"]
    server["MCP server"] --> hub["AgentHub<br/>consent · guardrails · activity"]
    winky["Winky (⌘J)"] --> hub
    hub --> tools["BrowserTools<br/>37 tools"]
    tools -- "CDP, in-process, no port" --> engine["WinkEngine<br/>Objective-C++"]
    shell["AppKit + SwiftUI shell"] --> engine
    engine --> cef["Chromium 156 via CEF"]
  end
  classDef ext fill:#F6EFE0,stroke:#065FB1,color:#065FB1
  classDef wink fill:#FC9A7C,stroke:#065FB1,color:#12151F
  class client,bridge ext
  class server,hub,winky,tools,engine,shell,cef wink
```

Wink embeds real Chromium through CEF instead of forking it: Blink, V8, site isolation and the multi-process sandbox are unchanged, while the interface is native. Swift only sees an Objective-C facade over the engine, so the engine can be swapped without touching the app.

| Path | What's there |
|---|---|
| [`App/`](App) | The Swift browser: windows and tabs, the interface, agents (`App/Agent`: MCP server, tools, consent), services |
| [`Engine/`](Engine) | Objective-C++ over CEF: runtime, the per-tab web view, profiles, the network privacy core |
| [`Bridge/`](Bridge) | `wink-mcp`, the stdio ⇄ socket relay that MCP clients launch, including `--headless` |
| [`plugin/`](plugin) | The Wink plugin for Claude: a launcher that finds Wink and starts `wink-mcp`, and three skills |
| [`Helper/`](Helper) | Every sandboxed Chromium child process |
| [`Tests/`](Tests) | Engine unit tests and the end-to-end agent suite that CI runs headless |
| [`docs/`](docs) | [Architecture](docs/ARCHITECTURE.md), [Agents](docs/AGENTS.md), [Privacy](docs/PRIVACY.md), [Releasing](docs/RELEASING.md) |

## Build from source

You need macOS 14 or later, the Command Line Tools or Xcode, CMake 3.29 or later and Ninja (`brew install cmake ninja`).

```sh
git clone https://github.com/wink-browser/wink && cd wink
make bootstrap   # download the pinned Chromium engine (CEF 156, checksum-verified)
make             # build build/Wink.app
make run         # launch it (or `make run-debug` for logs in the terminal)
make test        # unit tests for the engine's privacy core
```

The first build compiles CEF's C++ wrapper (about two minutes on an M3); after that, builds take seconds. To run a test copy next to your everyday Wink, see [Development hooks](docs/ARCHITECTURE.md#development-hooks).

## Roadmap

Wink is an early build. Next up: Widevine for DRM streaming, fingerprinting defenses, delta updates, per-site agent permissions, extensions, and a Keychain-backed password manager. The full list is in [Architecture › Roadmap](docs/ARCHITECTURE.md#roadmap).

## Contributing

Issues and pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) covers the build, the tests and the sign-off (`git commit -s`). Every pull request is built and tested on macOS, including the headless agent suite. CI also scans for secrets and checks the sign-off.

- **Found a bug or have an idea?** [Open an issue](https://github.com/wink-browser/wink/issues/new/choose).
- **Found a security problem?** Report it privately, as [SECURITY.md](SECURITY.md) describes.
- **Taking part** means following the [Code of Conduct](CODE_OF_CONDUCT.md).

## License

Wink is open source under the [Apache License 2.0](LICENSE). The Wink name, the eye logo and the Winky portrait are not; see [TRADEMARKS.md](TRADEMARKS.md).

Wink stands on [Chromium](https://www.chromium.org) and the [Chromium Embedded Framework](https://github.com/chromiumembedded/cef), [Sparkle](https://sparkle-project.org), the codecs build of CEF from [OpenArch](https://github.com/dpfaffenbauer/OpenArch), and the [EasyList](https://easylist.to) authors' blocklists. Notices are in [NOTICE](NOTICE).

<br>

<p align="center">
  <img src="Resources/WinkEye.png" alt="" width="72"><br>
  <sub>Wink is ready in about a quarter of a second. That is roughly one wink.</sub>
</p>
