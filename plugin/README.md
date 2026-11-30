# Wink for Claude

Give Claude a real browser on your Mac, and watch it work.

[Wink](https://wink.minnebo.ai) is a private, open-source browser for macOS, built so that AI agents can use it in plain sight. This plugin connects Claude to it. Claude opens pages, reads them, fills in forms, and tests and debugs your web apps. You see every step in Wink's window, with Pause and Stop, and Wink asks you before an agent sends, buys, deletes, connects or uploads anything.

## What you need

- A Mac with Apple silicon, on macOS 14 or later.
- Claude Code, or Cowork in the Claude desktop app. Wink's tools run on your own Mac, so they aren't available in a chat on claude.ai.
- The Wink app. It is free, and `/wink-browser:setup` installs it for you.

## Install

In Claude Code:

```
/plugin install wink-browser --marketplace wink-browser/wink
```

Or add the marketplace first with `/plugin marketplace add wink-browser/wink`, then `/plugin install wink-browser@wink-browser`. In the Claude desktop app, choose **Customize > Plugins > Add > Add marketplace** and enter `https://github.com/wink-browser/wink`.

Then run `/wink-browser:setup`. If Wink isn't on your Mac yet, Claude says what it is about to download and installs it once you agree. You can also [download Wink](https://wink.minnebo.ai/download) yourself and drag it to Applications.

## Use it

Ask in your own words. Wink opens by itself, and the first time it asks whether Claude may browse.

- "Open localhost:3000 in Wink, sign up with a test account, and tell me what errors show up in the console."
- "Check my pricing page on a phone and in dark mode. Is anything cut off?"
- "Go through the checkout on staging with the test card, then save what you did as a Playwright test."
- "Find the three most recent posts about MCP on Hacker News and summarize the discussion."

`/wink-browser:check <url>` runs a quick pass over a page: console errors, failed requests, the phone layout and dark mode.

## What's inside

- **Wink's MCP server**, with 37 browser tools: tabs and navigation, `find`, `snapshot` and `read_page` to look, `click`, `type`, `fill_form` and `batch` to act, and a web developer's workbench (console, network, mocks, storage, device emulation, PDF, video, traces, and `export_test`, which turns a session into a Playwright test). Each action reports what it changed, so tasks take few steps. The [agent docs](https://github.com/wink-browser/wink/blob/main/docs/AGENTS.md) list every tool.
- **Three skills.** `browse` teaches Claude to use the tools in few steps. `check` (`/wink-browser:check`) checks a page and reports what is broken. `setup` (`/wink-browser:setup`) installs or repairs Wink.

## What the plugin runs, and what it sends

Nothing leaves your Mac because of this plugin. It collects no data, has no account and uses no analytics.

- **`scripts/wink-mcp.pl`** starts with each Claude session, run by the Perl that comes with macOS. It looks for Wink in `/Applications` and `~/Applications`, checks that Wink's `wink-mcp` program is signed with Wink's Developer ID (team PVCW4PP6LW), and hands over to it. That program talks to the browser over a Unix socket only you can reach; no network port is opened. While Wink isn't installed, the script answers Claude itself with one tool, `setup`, that explains how to get it. The script opens no connection and writes no file.
- **`skills/setup/scripts/install-wink.sh`** runs only when you ask Claude to install Wink. It downloads `Wink.dmg` from [github.com/wink-browser/releases](https://github.com/wink-browser/releases), checks its SHA-256, its Developer ID and Apple's notarization, copies the app to Applications, and sets one preference of Wink's so it doesn't also add itself to Claude Code. It asks for no password.
- **`skills/setup/scripts/status.sh`** only reads: the Mac's model and system version, Wink's version and signature, and whether Claude Code has a second Wink connection.

The pages Claude visits in Wink are loaded by the Wink app, like in any browser. What the app itself does, including its daily update check, is in Wink's [privacy notes](https://github.com/wink-browser/wink/blob/main/docs/PRIVACY.md).

## A private browser for agents

Set `WINK_MCP_HEADLESS=1` in the environment Claude starts from, and each session gets its own invisible Wink with a fresh, throwaway profile instead of your browser. It is deleted when the session ends. Use it in CI on a Mac, or for agents working side by side.

`WINK_APP=/path/to/Wink.app` makes the plugin use a build of your own. Its signature isn't checked.

## If something is off

- **Claude only has a `setup` tool.** Wink isn't installed, or was installed after the session began. Run `/wink-browser:setup`.
- **Every Wink tool appears twice.** Wink can also add itself to Claude Code as an MCP server of its own; it does when you install it by hand. With the plugin, one connection is enough: remove the other with `claude mcp remove --scope user wink`. Wink won't add it back.
- **"Couldn't open Wink".** Open Wink once and check Settings › Agents › Let agents connect.
- **Not on a Mac?** Wink runs on macOS only. On other systems the plugin says so and does nothing else.

Questions and bugs: [github.com/wink-browser/wink/issues](https://github.com/wink-browser/wink/issues). Security problems: please report them privately, as [SECURITY.md](https://github.com/wink-browser/wink/blob/main/SECURITY.md) describes.

## License

Apache License 2.0, like Wink itself: see [LICENSE](LICENSE). The Wink name and the eye logo aren't covered by that license; see [TRADEMARKS.md](https://github.com/wink-browser/wink/blob/main/TRADEMARKS.md).
