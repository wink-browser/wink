---
name: setup
description: Install, check or repair Wink, the browser this plugin drives. Use when the user runs /wink-browser:setup, asks to install or update Wink, when the Wink setup tool says Wink is not installed, or when the Wink browser tools are missing, listed twice or not connecting.
compatibility: Needs Claude running on the user's own Mac (Claude Code, or Cowork in the desktop app), with Apple silicon and macOS 14 or later.
---

# Set up Wink

Wink is a browser for macOS that you drive through this plugin's MCP server. The plugin holds only a small launcher; the browser is a separate app the user installs once. This skill gets it installed and connected.

If you aren't running on the user's Mac (a chat on claude.ai, a cloud session), say so and stop: Wink can only be installed and used from Claude Code or Cowork on that Mac.

## 1. See where things stand

Run the status check. It only reads; it changes nothing.

```
sh ${CLAUDE_SKILL_DIR}/scripts/status.sh
```

It reports whether this Mac can run Wink, whether Wink is installed and signed by its developer, whether it is running, and whether Claude Code has a second Wink connection.

## 2. If Wink isn't installed

Tell the user what installing does, then wait for their go-ahead. Don't install on your own initiative. If they already asked you to install Wink, that is the go-ahead.

What the installer does: it downloads the signed, notarized `Wink.dmg` (about 110 MB) from github.com/wink-browser/releases, checks its SHA-256, its Developer ID and Apple's notarization, copies Wink to the Applications folder, and tells Wink it is already connected to Claude through this plugin. It asks for no password and starts nothing.

```
sh ${CLAUDE_SKILL_DIR}/scripts/install-wink.sh
```

If they would rather do it by hand: download Wink from https://wink.minnebo.ai/download and drag it to Applications.

Afterwards, call the Wink MCP server's `setup` tool. It notices Wink and makes the browser tools appear in this session. If they don't appear, ask the user to start a new session.

## 3. If Wink is installed

Report the version and that Wink keeps itself up to date. Then deal with whatever the status check or the user brought up:

- **Only a `setup` tool, no browser tools.** The session began before Wink was installed. Call `setup` once, or start a new session.
- **Every Wink tool twice** (names starting with `mcp__wink__` as well as `mcp__plugin_wink-browser_wink__`, or the status check says so). Wink also added itself to Claude Code as an MCP server of its own, as it does when it is installed by hand. One connection is enough. Offer to remove the other, and run this only if the user agrees: `claude mcp remove --scope user wink`. Wink notices and doesn't add it back. The change shows in the next session.
- **"Couldn't open Wink".** Ask the user to open Wink once and check Settings › Agents › Let agents connect.
- **Wink asks the user to allow the agent, or an action.** That is Wink's consent model, not a fault. Wait for them; never work around it.
- **"Not signed by Wink's developer".** The Wink in Applications isn't the official build. The official one is at https://wink.minnebo.ai/download. Someone running their own build can set `WINK_APP` to its path before starting Claude.

## 4. Offer a first step

Once the browser tools are there, suggest something small, such as opening a page of the user's choice and reading it back, or running /wink-browser:check on their local app.

## Good to know

- **A private browser.** With `WINK_MCP_HEADLESS=1` in the environment Claude starts from, each session gets its own invisible Wink with a throwaway profile instead of the user's browser. Good for CI and for agents working in parallel.
- **Removing it.** `/plugin uninstall wink-browser` removes the plugin. The app is removed like any other: quit Wink and move it to the Trash.
- **Privacy.** The plugin sends nothing anywhere. What the Wink app itself does is in https://github.com/wink-browser/wink/blob/main/docs/PRIVACY.md.
