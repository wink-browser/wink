#!/bin/sh
# Says where Wink stands on this Mac, for /wink-browser:setup. It only looks: at the
# Mac, at the Wink app and its signature, at whether Wink is running, and at
# whether Claude Code also has a "wink" MCP server of its own (it asks the
# claude command; it does not read Claude's files).

set -u

SIGNED_BY_WINK='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "PVCW4PP6LW"'

say() { printf '%s\n' "$*"; }

# --- The Mac -------------------------------------------------------------------

if [ "$(uname -s)" != Darwin ]; then
    say "Mac: no. This is $(uname -s), and Wink is a macOS app. Wink can't run here."
    exit 0
fi
macos=$(/usr/bin/sw_vers -productVersion)
if [ "$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" != 1 ]; then
    say "Mac: Intel, macOS $macos. Wink needs Apple silicon, so it can't run here."
    exit 0
fi
if [ "${macos%%.*}" -lt 14 ]; then
    say "Mac: Apple silicon, macOS $macos. Wink needs macOS 14 or later, so it can't run here."
    exit 0
fi
say "Mac: Apple silicon, macOS $macos. Fine for Wink."

# --- The app ---------------------------------------------------------------------

found=
if [ -n "${WINK_APP:-}" ]; then
    if [ -x "$WINK_APP/Contents/MacOS/wink-mcp" ]; then
        found=$WINK_APP
        say "Wink: $WINK_APP (from WINK_APP; used as it is, signature not checked)."
    else
        say "Wink: WINK_APP is set to $WINK_APP, but there is no Wink there. Correct or unset it."
    fi
else
    for app in /Applications/Wink.app "$HOME/Applications/Wink.app"; do
        [ -e "$app" ] || continue
        version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist" 2>/dev/null || echo '?')
        if /usr/bin/codesign --verify "-R=$SIGNED_BY_WINK" "$app/Contents/MacOS/wink-mcp" 2>/dev/null; then
            found=$app
            say "Wink: $app, version $version, signed by Wink's developer."
            break
        fi
        say "Wink: $app, version $version, is NOT signed by Wink's developer. The plugin won't start it."
    done
    if [ -z "$found" ]; then say "Wink: not installed."; fi
fi

if [ -n "$found" ]; then
    if /usr/bin/pgrep -x Wink >/dev/null 2>&1; then
        say "Running: yes."
    else
        say "Running: no. It opens by itself when Claude uses one of its tools."
    fi
fi

# --- A second connection -----------------------------------------------------------

# Installed by hand, Wink adds itself to Claude Code as an MCP server named
# wink. With the plugin as well, Claude sees every tool twice.
claude=${CLAUDE_CODE_EXECPATH:-claude}
own=$("$claude" mcp get wink 2>&1)
if [ $? -ge 126 ]; then
    say "Claude Code: couldn't ask the claude command about its MCP servers."
elif printf '%s\n' "$own" | grep -q 'Command: .*/Contents/MacOS/wink-mcp'; then
    say "Claude Code: also has its own \"wink\" MCP server, besides this plugin's, so every Wink tool shows up twice."
    say "  Remove it with: claude mcp remove --scope user wink"
else
    say "Claude Code: no second Wink connection."
fi
