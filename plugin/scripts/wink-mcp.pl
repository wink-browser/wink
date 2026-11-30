#!/usr/bin/perl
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
# Without Wink, the script answers Claude itself, with one tool, "setup", that
# says how to get Wink. Once Wink is installed, the next call hands the session
# over to the real server, so nothing needs restarting.
#
# The script opens no network connection and writes no file. Besides Wink it
# runs codesign (step 2) and, only while Wink is missing, sysctl, to ask
# whether this is a Mac with Apple silicon. It needs nothing but the Perl that
# comes with macOS.
#
# Optional, from the environment Claude starts in:
#   WINK_APP             Use this Wink.app instead: a build of your own. Its
#                        signature is not checked.
#   WINK_MCP_HEADLESS=1  Give the agent a private, invisible Wink with a
#                        throwaway profile instead of your own browser.

use strict;
use warnings;
use utf8;
use JSON::PP;
use POSIX ();

# The plugin's version, as in its manifest.
my $VERSION = '1.1.0';

# Wink's releases are signed with this Developer ID.
my $SIGNED_BY_WINK = 'anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6]'
    . ' and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "PVCW4PP6LW"';

my @options = @ARGV;
unshift @options, '--headless' if ($ENV{WINK_MCP_HEADLESS} // '') eq '1';

sub system_name    { $^O }                                             # darwin on a Mac
sub darwin_version { ((POSIX::uname())[2] =~ /^(\d+)/)[0] // 0 }       # 23 is macOS 14

# Runs a program with no input and no way to the terminal or to Claude.
# Returns whether it succeeded and what it printed.
sub run {
    my @command = @_;
    my $pid = open(my $output, '-|');
    return (0, '') unless defined $pid;
    if ($pid == 0) {
        open(STDIN, '<', '/dev/null');
        open(STDERR, '>', '/dev/null');
        exec { $command[0] } @command or POSIX::_exit(127);
    }
    my $printed = do { local $/; <$output> } // '';
    close($output);
    return ($? == 0, $printed);
}

# Where Wink's MCP program is, or why there is none: missing, unsigned (a Wink
# that Wink's developer didn't sign), override (WINK_APP points nowhere) or
# platform (not a Mac that can run Wink).
sub find_wink {
    if (length($ENV{WINK_APP} // '')) {
        my $bridge = "$ENV{WINK_APP}/Contents/MacOS/wink-mcp";
        return -x $bridge ? ($bridge, '') : ('', 'override');
    }
    my $why = 'missing';
    for my $app ('/Applications/Wink.app', ($ENV{HOME} // '/var/empty') . '/Applications/Wink.app') {
        my $bridge = "$app/Contents/MacOS/wink-mcp";
        next unless -x $bridge;
        my ($signed) = run('/usr/bin/codesign', '--verify', "-R=$SIGNED_BY_WINK", $bridge);
        return ($bridge, '') if $signed;
        $why = 'unsigned';
    }
    return ('', $why) if $why ne 'missing';
    # Wink needs Apple silicon and macOS 14. hw.optional.arm64 is the Mac's
    # own answer, also when this runs under Rosetta.
    return ('', 'platform') if system_name() ne 'darwin' || darwin_version() < 23;
    my (undef, $arm64) = run('/usr/sbin/sysctl', '-n', 'hw.optional.arm64');
    return ('', $arm64 =~ /^1\s*$/ ? 'missing' : 'platform');
}

my ($bridge, $why) = find_wink();
if ($bridge) {
    exec { $bridge } $bridge, @options;
    die "wink plugin: couldn't start $bridge: $!\n";
}

# --- Wink isn't here: answer Claude ourselves ---------------------------------
#
# What follows is a very small MCP server: one JSON-RPC message per line, read
# from stdin and written to stdout.

print STDERR "wink plugin: no Wink to start ($why); offering the setup tool\n";

my @PROTOCOLS = ('2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05');

# What to tell Claude: when the session starts (about), on the tool (hint) and
# when the tool is called (help).
my %TEXT = (
    missing => {
        about => 'Wink, the browser this plugin drives, isn\'t installed on this Mac yet, so its browser tools aren\'t available, only the setup tool. When the user wants to browse, test or automate a page with Wink, call setup and pass on what it says.',
        hint  => 'Wink isn\'t installed on this Mac yet, so its browser tools (tab_open, find, click, batch, screenshot and the rest) are missing. Call this to learn how the user can install Wink. Call it again once Wink is installed: the browser tools then appear in this session, with no restart.',
        help  => <<'TEXT',
Wink isn't installed on this Mac yet.

Wink is a free, open-source browser for macOS. Claude drives it through this plugin, the user watches every step in its window, and Wink asks them before anything consequential.

Tell the user, and offer both ways to get it:
1. /wink-browser:setup installs it for them. It downloads the notarized Wink.dmg from github.com/wink-browser/releases, checks Apple's notarization and Wink's Developer ID, and copies Wink to the Applications folder.
2. Or they download Wink from https://wink.minnebo.ai/download and drag it to Applications themselves.

Then call this tool again: Wink's browser tools appear in this session, with no restart.
TEXT
    },
    unsigned => {
        about => 'A Wink app is installed on this Mac, but the Wink plugin won\'t start it, because its wink-mcp program isn\'t signed by Wink\'s developer. Only the setup tool is available: call it when the user wants to use Wink, and pass on what it says.',
        hint  => 'A Wink app is installed, but this plugin won\'t start it: its wink-mcp program isn\'t signed by Wink\'s developer, so the browser tools are missing. Call this to learn what the user can do about it.',
        help  => <<'TEXT',
A Wink app is in the Applications folder, but its wink-mcp program isn't signed with Wink's Developer ID (team PVCW4PP6LW), so this plugin won't start it.

Tell the user. If they built Wink themselves, they can point the plugin at their build: set WINK_APP to the path of that Wink.app in the environment Claude starts from, then start a new session. Otherwise they can replace it with the official build from https://wink.minnebo.ai/download and call this tool again.
TEXT
    },
    override => {
        about => 'WINK_APP is set, but there is no Wink app at that path, so Wink\'s browser tools aren\'t available, only the setup tool. Call it when the user wants to use Wink, and pass on what it says.',
        hint  => 'WINK_APP is set, but there is no Wink app at that path, so the browser tools are missing. Call this to learn how the user can fix it.',
        help  => <<'TEXT',
WINK_APP is set, but there is no Wink app at that path: this plugin looks for Contents/MacOS/wink-mcp inside it.

Tell the user to correct WINK_APP, or to unset it so the plugin uses the Wink in Applications, and then to start a new session.
TEXT
    },
    platform => {
        about => 'Wink needs a Mac with Apple silicon and macOS 14 or later, and this session isn\'t running on one, so Wink\'s browser tools aren\'t available here, only the setup tool. Call it if the user asks for Wink, and pass on what it says.',
        hint  => 'Wink runs on Macs with Apple silicon and macOS 14 or later. This session runs somewhere else, so Wink\'s browser tools aren\'t available here. Call this for what to tell the user.',
        help  => <<'TEXT',
Wink is a browser for Macs with Apple silicon on macOS 14 or later, and this session isn't running on one: it may be on Linux or Windows, on an Intel Mac, on an older macOS, or on a remote machine. Wink's browser tools aren't available here.

Tell the user. To use Wink, they can run Claude Code on the Mac where Wink is installed. More about Wink: https://wink.minnebo.ai
TEXT
    },
);

my $READY = <<'TEXT';
Wink is installed and connected. Its browser tools are available in this session now: tab_open opens a page, find and snapshot look at it, click, type and fill_form act on it, and batch runs a whole flow in one call. Wink opens by itself on the first call and asks the user whether this agent may browse.

If the tools don't show up, ask the user to start a new session.
TEXT

my $json = JSON::PP->new->utf8->canonical;
my $buffer = '';        # what has been read from Claude and not handled yet
my $introduction;       # Claude's initialize, without its id, for the real server

sub write_all {
    my ($to, $bytes) = @_;
    while (length $bytes) {
        my $written = syswrite($to, $bytes);
        if (!defined $written) {
            next if $!{EINTR};
            return 0;
        }
        substr($bytes, 0, $written, '');
    }
    return 1;
}

sub say_to_claude { write_all(\*STDOUT, $json->encode($_[0]) . "\n") or exit 0 }

# Answers a request. A notification has no id and gets no answer.
sub reply {
    my ($id, $result) = @_;
    say_to_claude({ jsonrpc => '2.0', id => $id, result => $result }) if defined $id;
}

sub tool_result {
    my ($text, $failed) = @_;
    chomp $text;
    return { content => [{ type => 'text', text => $text }], isError => $failed ? JSON::PP::true : JSON::PP::false };
}

# Wink is here now: the real server takes the rest of the session. It first
# hears who the client is (an initialize without an id needs no answer, so
# nothing is answered twice), then the messages meant for it, then everything
# Claude sends from here on, which a small relay passes along.
sub hand_over {
    my ($bridge, @waiting) = @_;
    pipe(my $from_relay, my $to_bridge) or die "wink plugin: pipe: $!\n";
    my $child = fork();
    die "wink plugin: fork: $!\n" unless defined $child;
    if ($child == 0) {
        # A child of its own, so that nothing is left for the real server to reap.
        POSIX::_exit(0) if fork();
        close($from_relay);
        open(STDOUT, '>', '/dev/null');
        $SIG{PIPE} = 'IGNORE';
        my $first = join('', $introduction // (),
                         $json->encode({ jsonrpc => '2.0', method => 'notifications/initialized' }) . "\n",
                         @waiting, $buffer);
        if (write_all($to_bridge, $first)) {
            while (1) {
                my $read = sysread(STDIN, my $bytes, 65536);
                next if !defined $read && $!{EINTR};
                last unless $read && write_all($to_bridge, $bytes);
            }
        }
        POSIX::_exit(0);
    }
    waitpid($child, 0);
    close($to_bridge);
    open(STDIN, '<&', $from_relay) or die "wink plugin: stdin: $!\n";
    close($from_relay);
    exec { $bridge } $bridge, @options;
    die "wink plugin: couldn't start $bridge: $!\n";
}

sub handle {
    my ($line) = @_;
    my $message = eval { $json->decode($line) };
    return unless ref $message eq 'HASH';
    my $id = $message->{id};
    my $method = $message->{method} // '';
    my $params = ref $message->{params} eq 'HASH' ? $message->{params} : {};

    if ($method eq 'initialize') {
        my %without_id = %$message;
        delete $without_id{id};
        $introduction = $json->encode(\%without_id) . "\n";
        my $asked = $params->{protocolVersion} // '';
        reply($id, {
            protocolVersion => (grep { $_ eq $asked } @PROTOCOLS) ? $asked : $PROTOCOLS[0],
            capabilities    => { tools => { listChanged => JSON::PP::true } },
            serverInfo      => { name => 'wink', title => 'Wink Browser', version => $VERSION,
                                 websiteUrl => 'https://wink.minnebo.ai' },
            instructions    => $TEXT{$why}{about},
        });
    } elsif ($method eq 'tools/list') {
        ($bridge, $why) = find_wink();
        hand_over($bridge, $line) if $bridge;
        reply($id, { tools => [{
            name        => 'setup',
            title       => 'Set up Wink',
            description => $TEXT{$why}{hint},
            inputSchema => { type => 'object', properties => {}, additionalProperties => JSON::PP::false },
            annotations => { title => 'Set up Wink', readOnlyHint => JSON::PP::true, destructiveHint => JSON::PP::false,
                             idempotentHint => JSON::PP::true, openWorldHint => JSON::PP::false },
        }] });
    } elsif ($method eq 'tools/call') {
        return unless defined $id;
        my $tool = $params->{name} // '';
        ($bridge, $why) = find_wink();
        if (!$bridge) {
            reply($id, tool_result($TEXT{$why}{help}, $tool ne 'setup'));
        } elsif ($tool eq 'setup') {
            reply($id, tool_result($READY, 0));
            say_to_claude({ jsonrpc => '2.0', method => 'notifications/tools/list_changed' });
            hand_over($bridge);
        } else {
            say_to_claude({ jsonrpc => '2.0', method => 'notifications/tools/list_changed' });
            hand_over($bridge, $line);
        }
    } elsif ($method eq 'ping' || $method eq 'logging/setLevel') {
        reply($id, {});
    } elsif ($method eq 'resources/list') {
        reply($id, { resources => [] });
    } elsif ($method eq 'resources/templates/list') {
        reply($id, { resourceTemplates => [] });
    } elsif ($method eq 'prompts/list') {
        reply($id, { prompts => [] });
    } elsif ($method ne '' && $method !~ m{^notifications/} && defined $id) {
        say_to_claude({ jsonrpc => '2.0', id => $id, error => { code => -32601, message => 'Method not found' } });
    }
}

while (1) {
    my $newline = index($buffer, "\n");
    if ($newline >= 0) {
        handle(substr($buffer, 0, $newline + 1, ''));
        next;
    }
    my $read = sysread(STDIN, $buffer, 65536, length $buffer);
    next if !defined $read && $!{EINTR};
    last unless $read;
}
handle($buffer) if length $buffer;      # a last line without a line end
