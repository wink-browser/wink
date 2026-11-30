#!/bin/sh
# Installs Wink, the browser the Wink plugin drives, from its official release.
# /wink-browser:setup runs this once you have said yes. In full, it:
#
#   1. Downloads Wink.dmg and Wink.dmg.sha256 from the latest release at
#      github.com/wink-browser/releases, into a temporary folder.
#   2. Checks the download: its SHA-256, that the disk image is signed with
#      Wink's Developer ID (team PVCW4PP6LW), and that Gatekeeper accepts it,
#      which means Apple notarized it.
#   3. Opens the image read-only, checks the app inside the same way, and
#      copies Wink.app to /Applications (or to ~/Applications when that folder
#      isn't yours to write to).
#   4. Notes in Wink's own preferences that Claude already reaches Wink through
#      this plugin, so Wink doesn't add itself to Claude Code a second time.
#   5. Closes the image and deletes the temporary folder.
#
# It asks for no password, starts nothing and changes nothing else. Wink opens
# by itself the first time Claude uses one of its tools.

set -eu

RELEASE=https://github.com/wink-browser/releases/releases/latest/download

# Wink's releases are signed with this Developer ID.
SIGNED_BY_WINK='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "PVCW4PP6LW"'

say() { printf '%s\n' "$*"; }

fail() {
    printf 'Wink was not installed: %s\n' "$*" >&2
    exit 1
}

version_of() { /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$1/Contents/Info.plist" 2>/dev/null || echo '?'; }

# --- Can this Mac run Wink, and is it there already? ---------------------------

[ "$(uname -s)" = Darwin ] || fail "Wink is a macOS app, and this is $(uname -s)."
[ "$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ] || fail "Wink needs a Mac with Apple silicon."
macos=$(/usr/bin/sw_vers -productVersion)
[ "${macos%%.*}" -ge 14 ] || fail "Wink needs macOS 14 or later, and this Mac runs macOS $macos."

for app in /Applications/Wink.app "$HOME/Applications/Wink.app"; do
    [ -e "$app" ] || continue
    if /usr/bin/codesign --verify "-R=$SIGNED_BY_WINK" "$app/Contents/MacOS/wink-mcp" 2>/dev/null; then
        say "Wink $(version_of "$app") is already installed at $app. It keeps itself up to date."
        exit 0
    fi
    fail "there is a Wink.app at $app that Wink's developer didn't sign. Move it out of the way and run this again."
done

# --- Download and check ----------------------------------------------------------

tmp=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/wink-install.XXXXXX")
volume=$tmp/volume
opened=

cleanup() {
    if [ -n "$opened" ]; then /usr/bin/hdiutil detach "$volume" -quiet -force >/dev/null 2>&1 || true; fi
    /bin/rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

fetch() {
    /usr/bin/curl --fail --location --silent --show-error --proto '=https' --proto-redir '=https' --retry 2 \
        --output "$2" "$1"
}

say "Downloading Wink from github.com/wink-browser/releases (about 110 MB)."
fetch "$RELEASE/Wink.dmg.sha256" "$tmp/Wink.dmg.sha256" || fail "the download failed. Check the connection and try again."
fetch "$RELEASE/Wink.dmg" "$tmp/Wink.dmg" || fail "the download failed. Check the connection and try again."

say "Checking it: SHA-256, Wink's Developer ID, Apple's notarization."
expected=$(cut -d ' ' -f 1 "$tmp/Wink.dmg.sha256")
actual=$(/usr/bin/shasum -a 256 "$tmp/Wink.dmg" | cut -d ' ' -f 1)
if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
    fail "the download is damaged: its SHA-256 doesn't match the release's. Try again."
fi
/usr/bin/codesign --verify --strict "-R=$SIGNED_BY_WINK" "$tmp/Wink.dmg" 2>/dev/null ||
    fail "the disk image isn't signed by Wink's developer."
/usr/sbin/spctl --assess --type open --context context:primary-signature "$tmp/Wink.dmg" 2>/dev/null ||
    fail "Gatekeeper doesn't accept the disk image, which should be notarized by Apple."

/usr/bin/hdiutil attach "$tmp/Wink.dmg" -nobrowse -readonly -noautoopen -mountpoint "$volume" -quiet ||
    fail "the disk image wouldn't open."
opened=1
[ -d "$volume/Wink.app" ] || fail "the disk image has no Wink.app in it."
/usr/bin/codesign --verify --deep --strict "-R=$SIGNED_BY_WINK" "$volume/Wink.app" 2>/dev/null ||
    fail "the app in the disk image isn't signed by Wink's developer."
/usr/sbin/spctl --assess --type execute "$volume/Wink.app" 2>/dev/null ||
    fail "Gatekeeper doesn't accept the app, which should be notarized by Apple."

# --- Install -----------------------------------------------------------------------

if [ -w /Applications ]; then
    destination=/Applications
else
    destination=$HOME/Applications
    /bin/mkdir -p "$destination"
fi
say "Copying Wink to $destination."
staging=$destination/.Wink.app.installing
/bin/rm -rf "$staging"
if ! /usr/bin/ditto "$volume/Wink.app" "$staging"; then
    /bin/rm -rf "$staging"
    fail "copying to $destination failed."
fi
/bin/mv "$staging" "$destination/Wink.app"

# Claude reaches Wink through the plugin. Left to itself, Wink would also add
# its own entry to Claude Code's MCP servers when it first opens, and Claude
# would then see every tool twice. "declined" is what Wink records when you
# take that entry out yourself; Settings › Agents in Wink brings it back.
if ! /usr/bin/defaults read app.wink.browser claudeCode.link >/dev/null 2>&1; then
    /usr/bin/defaults write app.wink.browser claudeCode.link -string declined
fi

say "Installed Wink $(version_of "$destination/Wink.app") in $destination."
say "It opens by itself the first time Claude uses one of its tools, and asks whether Claude may browse."
