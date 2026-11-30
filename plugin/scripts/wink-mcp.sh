#!/bin/sh
# Wink's MCP server, as the Wink plugin for Claude starts it.
#
# The server itself lives inside the Wink app, a browser for macOS:
# Wink.app/Contents/MacOS/wink-mcp relays between Claude and the browser over
# a Unix socket that only you can reach. All this script does is find that
# program, check who signed it, and hand over to it:
#
#   1. Look for Wink in /Applications and ~/Applications.
#   2. Check that its wink-mcp carries Wink's Developer ID (team PVCW4PP6LW).
#   3. Replace itself with it (exec). From then on Claude talks to Wink.
#
# Without Wink, the script answers Claude itself, with one tool, `setup`, that
# says how to get Wink. Once Wink is installed, the next call hands the session
# over to the real server, so nothing needs restarting.
#
# The script opens no network connection and writes no file. Besides Wink it
# runs codesign (step 2) and, only while Wink is missing, awk to read Claude's
# messages, cat to pass them on, and uname, sysctl and sw_vers to say why.
#
# Optional, from the environment Claude starts in:
#   WINK_APP             Use this Wink.app instead: a build of your own. Its
#                        signature is not checked.
#   WINK_MCP_HEADLESS=1  Give the agent a private, invisible Wink with a
#                        throwaway profile instead of your own browser.

set -u

# The plugin's version, as in .claude-plugin/plugin.json.
VERSION=1.0.0

# Wink's releases are signed with this Developer ID.
SIGNED_BY_WINK='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "PVCW4PP6LW"'

if [ "${WINK_MCP_HEADLESS:-}" = 1 ]; then set -- --headless "$@"; fi

# Sets BRIDGE to Wink's MCP program, or WHY to the reason there is none:
# missing, unsigned (a Wink that Wink's developer didn't sign), override
# (WINK_APP points nowhere) or platform (not a Mac that can run Wink).
# Nothing it runs may read stdin: that is where Claude's messages arrive.
find_wink() {
    BRIDGE=
    WHY=missing
    if [ -n "${WINK_APP:-}" ]; then
        if [ -x "$WINK_APP/Contents/MacOS/wink-mcp" ]; then
            BRIDGE=$WINK_APP/Contents/MacOS/wink-mcp
        else
            WHY=override
        fi
        return
    fi
    for app in /Applications/Wink.app "${HOME:-/var/empty}/Applications/Wink.app"; do
        [ -x "$app/Contents/MacOS/wink-mcp" ] || continue
        if /usr/bin/codesign --verify "-R=$SIGNED_BY_WINK" "$app/Contents/MacOS/wink-mcp" </dev/null 2>/dev/null; then
            BRIDGE=$app/Contents/MacOS/wink-mcp
            return
        fi
        WHY=unsigned
    done
    [ "$WHY" = missing ] || return
    # Wink needs Apple silicon and macOS 14. hw.optional.arm64 is the Mac's
    # own answer, also when this shell runs under Rosetta.
    if [ "$(uname -s 2>/dev/null)" != Darwin ] ||
        [ "$(/usr/sbin/sysctl -n hw.optional.arm64 </dev/null 2>/dev/null)" != 1 ]; then
        WHY=platform
        return
    fi
    macos=$(/usr/bin/sw_vers -productVersion </dev/null 2>/dev/null)
    case ${macos%%.*} in
        '' | *[!0-9]*) ;;
        *) if [ "${macos%%.*}" -lt 14 ]; then WHY=platform; fi ;;
    esac
}

find_wink
if [ -n "$BRIDGE" ]; then exec "$BRIDGE" "$@"; fi

# --- Wink isn't here: answer Claude ourselves ---------------------------------
#
# What follows is a very small MCP server: newline-delimited JSON-RPC on stdin
# and stdout. Every text it sends is a JSON string, written out by hand below.

printf 'wink plugin: no Wink to start (%s); offering the setup tool\n' "$WHY" >&2

NL='
'

# Reads one JSON-RPC message from $1 into METHOD, ID (as JSON; empty for a
# notification), PROTOCOL (params.protocolVersion), TOOL (params.name) and, for
# initialize, REPLAY: the same message without its id, which the real server
# takes as an introduction that needs no answer.
read_message() {
    message=$(printf '%s\n' "$1" | LC_ALL=C awk '
# Only the top of the message matters: its id and method, and two members of
# params. Everything else is walked past, one character at a time, keeping
# track of strings and of how deep the braces go. The line is taken in pieces
# of 4096 characters, so that a long message costs time in proportion to its
# length in every awk, also the ones whose substr is slow on long strings.
function value(from, to, quoted) {
    if (depth == 1 && object[1]) {
        if (key[1] == "id") { id = substr(s, from, to - from + 1); idFrom = keyAt[1]; idTo = to }
        else if (key[1] == "method" && quoted) method = substr(s, from + 1, to - from - 1)
    } else if (depth == 2 && object[1] && object[2] && key[1] == "params" && quoted) {
        if (key[2] == "protocolVersion") protocol = substr(s, from + 1, to - from - 1)
        else if (key[2] == "name") tool = substr(s, from + 1, to - from - 1)
    }
}
function a_string(from, to) {               # a key or a value
    if (depth > 0 && object[depth] && wantKey[depth]) {
        wantKey[depth] = 0
        if (depth == 1 || (depth == 2 && key[1] == "params")) {
            key[depth] = substr(s, from + 1, to - from - 1); keyAt[depth] = from
        }
    } else if (depth <= 2) value(from, to, 1)
}
{
    s = $0; n = length(s)
    depth = 0; method = ""; id = ""; protocol = ""; tool = ""; idFrom = 0; idTo = 0
    in_string = 1; escaped = 2; in_word = 3   # a word: a number, true, false or null
    state = 0
    for (base = 0; base < n; base += 4096) {
        piece = substr(s, base + 1, 4096); m = length(piece)
        for (q = 1; q <= m; q++) {
            c = substr(piece, q, 1); at = base + q
            if (state == in_string) {
                if (c == "\\") state = escaped
                else if (c == "\"") { state = 0; a_string(began, at) }
                continue
            }
            if (state == escaped) { state = in_string; continue }
            if (state == in_word) {
                if (index(",}] \t\r", c) == 0) continue
                state = 0
                if (depth <= 2) value(began, at - 1, 0)
            }
            if (c == "\"") { began = at; state = in_string }
            else if (c == "{" || c == "[") {
                depth++; object[depth] = (c == "{"); wantKey[depth] = (c == "{"); key[depth] = ""
            }
            else if (c == "}" || c == "]") depth--
            else if (c == ",") { if (depth > 0 && object[depth]) wantKey[depth] = 1 }
            else if (c != ":" && c != " " && c != "\t" && c != "\r") { began = at; state = in_word }
        }
    }
    gsub(/\\\//, "/", method)               # some clients write tools\/call
    replay = ""
    if (method == "initialize") {
        from = idFrom; to = idTo
        if (from > 0) {                     # cut the id and one comma beside it
            k = to + 1
            while (k <= n && index(" \t\r", substr(s, k, 1)) > 0) k++
            if (k <= n && substr(s, k, 1) == ",") to = k
            else {
                k = from - 1
                while (k >= 1 && index(" \t\r", substr(s, k, 1)) > 0) k--
                if (k >= 1 && substr(s, k, 1) == ",") from = k
            }
            replay = substr(s, 1, from - 1) substr(s, to + 1)
        } else replay = s
    }
    print method; print id; print protocol; print tool; print replay; print "."
}')
    METHOD=${message%%"$NL"*}
    message=${message#*"$NL"}
    ID=${message%%"$NL"*}
    message=${message#*"$NL"}
    PROTOCOL=${message%%"$NL"*}
    message=${message#*"$NL"}
    TOOL=${message%%"$NL"*}
    message=${message#*"$NL"}
    REPLAY=${message%"$NL".}
}

# Answers request $1 with result $2 (JSON). A notification has no id and gets
# no answer.
reply() {
    if [ -n "$1" ]; then printf '{"jsonrpc":"2.0","id":%s,"result":%s}\n' "$1" "$2"; fi
}

# A tool result: text $1, and whether it is an error ($2: true or false).
says() { printf '{"content":[{"type":"text","text":"%s"}],"isError":%s}' "$1" "$2"; }

# What to tell Claude: when the session starts (ABOUT), on the tool (HINT) and
# when the tool is called (HELP).
explain() {
    case $WHY in
    unsigned)
        ABOUT='A Wink app is installed on this Mac, but the Wink plugin will not start it, because its wink-mcp program is not signed by the developer of Wink. Only the setup tool is available: call it when the user wants to use Wink, and pass on what it says.'
        HINT='A Wink app is installed, but this plugin will not start it: its wink-mcp program is not signed by the developer of Wink, so the browser tools are missing. Call this to learn what the user can do about it.'
        HELP='A Wink app is in the Applications folder, but its wink-mcp program is not signed with the Wink Developer ID (team PVCW4PP6LW), so this plugin will not start it.\n\nTell the user. If they built Wink themselves, they can point the plugin at their build: set WINK_APP to the path of that Wink.app in the environment Claude starts from, then start a new session. Otherwise they can replace it with the official build from https://wink.minnebo.ai/download and call this tool again.'
        ;;
    override)
        ABOUT='WINK_APP is set, but there is no Wink app at that path, so the Wink browser tools are not available, only the setup tool. Call it when the user wants to use Wink, and pass on what it says.'
        HINT='WINK_APP is set, but there is no Wink app at that path, so the browser tools are missing. Call this to learn how the user can fix it.'
        HELP='WINK_APP is set, but there is no Wink app at that path: this plugin looks for Contents/MacOS/wink-mcp inside it.\n\nTell the user to correct WINK_APP, or to unset it so the plugin uses the Wink in Applications, and then to start a new session.'
        ;;
    platform)
        ABOUT='Wink needs a Mac with Apple silicon and macOS 14 or later, and this session is not running on one, so the Wink browser tools are not available here, only the setup tool. Call it if the user asks for Wink, and pass on what it says.'
        HINT='Wink runs on Macs with Apple silicon and macOS 14 or later. This session runs somewhere else, so the Wink browser tools are not available here. Call this for what to tell the user.'
        HELP='Wink is a browser for Macs with Apple silicon on macOS 14 or later, and this session is not running on one: it may be on Linux or Windows, on an Intel Mac, on an older macOS, or on a remote machine. The Wink browser tools are not available here.\n\nTell the user. To use Wink, they can run Claude Code on the Mac where Wink is installed. More about Wink: https://wink.minnebo.ai'
        ;;
    *)
        ABOUT='Wink, the browser this plugin drives, is not installed on this Mac yet, so its browser tools are not available, only the setup tool. When the user wants to browse, test or automate a page with Wink, call setup and pass on what it says.'
        HINT='Wink is not installed on this Mac yet, so its browser tools (tab_open, find, click, batch, screenshot and the rest) are missing. Call this to learn how the user can install Wink. Call it again once Wink is installed: the browser tools then appear in this session, with no restart.'
        HELP='Wink is not installed on this Mac yet.\n\nWink is a free, open-source browser for macOS. Claude drives it through this plugin, the user watches every step in its window, and Wink asks them before anything consequential.\n\nTell the user, and offer both ways to get it:\n1. /wink:setup installs it for them. It downloads the notarized Wink.dmg from github.com/wink-browser/releases, checks its Apple notarization and its Developer ID, and copies Wink to the Applications folder.\n2. Or they download Wink from https://wink.minnebo.ai/download and drag it to Applications themselves.\n\nThen call this tool again: the Wink browser tools appear in this session, with no restart.'
        ;;
    esac
}

READY='Wink is installed and connected. Its browser tools are available in this session now: tab_open opens a page, find and snapshot look at it, click, type and fill_form act on it, and batch runs a whole flow in one call. Wink opens by itself on the first call and asks the user whether this agent may browse.\n\nIf the tools do not show up, ask the user to start a new session.'

INITIALIZE=

# A line may end in a carriage return: the scan takes that for blank space, and
# so does Wink.
while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    read_message "$line"
    # A message the real server should get once it takes over, if it does.
    FORWARD=
    case $METHOD in
    initialize)
        INITIALIZE=$REPLAY
        case $PROTOCOL in
            2025-11-25 | 2025-06-18 | 2025-03-26 | 2024-11-05) ;;
            *) PROTOCOL=2025-11-25 ;;
        esac
        explain
        reply "$ID" '{"protocolVersion":"'"$PROTOCOL"'","capabilities":{"tools":{"listChanged":true}},"serverInfo":{"name":"wink","title":"Wink Browser","version":"'"$VERSION"'"},"instructions":"'"$ABOUT"'"}'
        continue
        ;;
    tools/list)
        find_wink
        if [ -z "$BRIDGE" ]; then
            explain
            reply "$ID" '{"tools":[{"name":"setup","title":"Set up Wink","description":"'"$HINT"'","inputSchema":{"type":"object","properties":{},"additionalProperties":false},"annotations":{"title":"Set up Wink","readOnlyHint":true,"destructiveHint":false,"idempotentHint":true,"openWorldHint":false}}]}'
            continue
        fi
        FORWARD=$line
        ;;
    tools/call)
        [ -n "$ID" ] || continue
        find_wink
        if [ -z "$BRIDGE" ]; then
            explain
            if [ "$TOOL" = setup ]; then
                reply "$ID" "$(says "$HELP" false)"
            else
                reply "$ID" "$(says "$HELP" true)"
            fi
            continue
        fi
        if [ "$TOOL" = setup ]; then
            reply "$ID" "$(says "$READY" false)"
        else
            FORWARD=$line
        fi
        printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}'
        ;;
    ping | logging/setLevel)
        reply "$ID" '{}'
        continue
        ;;
    resources/list)
        reply "$ID" '{"resources":[]}'
        continue
        ;;
    resources/templates/list)
        reply "$ID" '{"resourceTemplates":[]}'
        continue
        ;;
    prompts/list)
        reply "$ID" '{"prompts":[]}'
        continue
        ;;
    '' | notifications/*)
        continue    # a notification, or an answer to something never asked
        ;;
    *)
        if [ -n "$ID" ]; then
            printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$ID"
        fi
        continue
        ;;
    esac

    # Wink is here now: the real server takes the rest of the session. It first
    # hears who the client is, then the message meant for it, then everything
    # that follows on stdin.
    {
        if [ -n "$INITIALIZE" ]; then
            printf '%s\n%s\n' "$INITIALIZE" '{"jsonrpc":"2.0","method":"notifications/initialized"}'
        fi
        if [ -n "$FORWARD" ]; then printf '%s\n' "$FORWARD"; fi
        exec cat
    } | "$BRIDGE" "$@"
    exit $?
done
