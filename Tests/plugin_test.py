#!/usr/bin/env python3
"""The Wink plugin for Claude: its files, and the launcher that starts Wink's MCP server.

    python3 -I Tests/plugin_test.py [path/to/Wink.app]

Without an app, everything runs against stand-ins, on any system with Perl
(WINK_TEST_PERL names another one than the first on PATH). With an app (macOS), the launcher also starts that Wink, private and invisible,
and an agent session goes through it: straight away, and after a session that
began without Wink.
"""
import http.server
import json
import os
import queue
import re
import shlex
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import threading

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PLUGIN = os.path.join(ROOT, "plugin")
LAUNCHER = os.path.join(PLUGIN, "scripts", "wink-mcp.pl")
APP = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else None
PERL = shlex.split(os.environ.get("WINK_TEST_PERL", "perl"))

failures = []


def check(label, condition, detail=""):
    print(("ok   " if condition else "FAIL ") + label + ("" if condition else f"\n     {str(detail)[:600]}"))
    if not condition:
        failures.append(label)


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


# --- The plugin's files -------------------------------------------------------

manifest = json.loads(read(os.path.join(PLUGIN, ".claude-plugin", "plugin.json")))
marketplace = json.loads(read(os.path.join(ROOT, ".claude-plugin", "marketplace.json")))
servers = json.loads(read(os.path.join(PLUGIN, ".mcp.json")))["mcpServers"]
launcher = read(LAUNCHER)

check("the plugin is named wink-browser", manifest["name"] == "wink-browser", manifest.get("name"))
for field in ("displayName", "version", "description", "author", "license", "homepage", "repository", "icon"):
    check(f"plugin.json has {field}", manifest.get(field), manifest)
version = manifest["version"]
check("the launcher reports the plugin's version", f"\nmy $VERSION = '{version}';\n" in launcher)
entry = next((p for p in marketplace["plugins"] if p["name"] == "wink-browser"), None)
check("the marketplace knows the plugin's first name", marketplace.get("renames") == {"wink": "wink-browser"}, marketplace.get("renames"))
check("the marketplace lists the plugin from ./plugin", entry and entry["source"] == "./plugin", marketplace)
check("the marketplace entry and the plugin agree on the version",
      entry and entry.get("version", version) == version, entry)
check("the MCP server is the launcher, run by perl",
      servers == {"wink": {"command": "perl", "args": ["${CLAUDE_PLUGIN_ROOT}/scripts/wink-mcp.pl"]}}, servers)
check("the manifest has only fields the plugin directory takes from anyone", "network" not in manifest)


def image_size(path):
    with open(path, "rb") as f:
        data = f.read()
    if data[:8] == b"\x89PNG\r\n\x1a\n":
        return struct.unpack(">II", data[16:24])
    if data[:2] == b"\xff\xd8":  # JPEG: the first start-of-frame segment has the size
        i = 2
        while i < len(data):
            marker, length = data[i + 1], struct.unpack(">H", data[i + 2:i + 4])[0]
            if 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC):
                height, width = struct.unpack(">HH", data[i + 5:i + 9])
                return width, height
            i += 2 + length
    return None


icon = os.path.join(PLUGIN, manifest["icon"])
size = image_size(icon) if os.path.isfile(icon) else None
check("the icon is a square PNG or JPEG, 512 to 2048 px, under 2 MB",
      size and size[0] == size[1] and 512 <= size[0] <= 2048 and os.path.getsize(icon) < 2 * 1024 * 1024, size)

# What the plugin directory checks before it lists a plugin.
words = len(re.sub(r"```.*?```", "", read(os.path.join(PLUGIN, "README.md")), flags=re.S).split())
check("the README has at least 40 words outside code blocks", words >= 40, words)
check("the plugin has a LICENSE", os.path.isfile(os.path.join(PLUGIN, "LICENSE")))
check("no top-level bin/ (claude.ai and Cowork would refuse the plugin)", not os.path.exists(os.path.join(PLUGIN, "bin")))
files = [os.path.join(folder, name) for folder, _, names in os.walk(PLUGIN) for name in names]
check("at most 512 files", len(files) <= 512, len(files))
IMAGES = (".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg")
TEXT = (".md", ".json", ".sh", ".pl", ".txt", "LICENSE")
for path in files:
    name = os.path.relpath(path, PLUGIN)
    if os.path.basename(path) in (".DS_Store", "Thumbs.db", "desktop.ini") or os.path.islink(path):
        check(f"{name} belongs in a plugin", False)
    elif not name.lower().endswith(IMAGES):
        check(f"{name} is a text file under 256 KiB",
              name.endswith(TEXT) and os.path.getsize(path) < 256 * 1024 and b"\0" not in open(path, "rb").read())

skills = sorted(os.listdir(os.path.join(PLUGIN, "skills")))
for skill in skills:
    text = read(os.path.join(PLUGIN, "skills", skill, "SKILL.md"))
    front = re.match(r"---\n(.*?)\n---\n", text, re.S)
    fields = dict(line.split(": ", 1) for line in front.group(1).splitlines() if ": " in line) if front else {}
    check(f"skill {skill} has a name and a description",
          fields.get("name") == skill and len(fields.get("description", "")) > 40, fields)

scripts = [path for path in files if path.endswith((".sh", ".pl"))]
for path in scripts:
    done = subprocess.run((PERL + ["-c"] if path.endswith(".pl") else ["sh", "-n"]) + [path], capture_output=True, text=True)
    check(f"{os.path.relpath(path, PLUGIN)} parses", done.returncode == 0, done.stderr)
    check(f"{os.path.relpath(path, PLUGIN)} is executable", os.stat(path).st_mode & stat.S_IXUSR)


# --- The launcher, against stand-ins --------------------------------------------
#
# A copy of the launcher looks in a sandbox instead of /Applications, asks
# stand-ins for codesign and sysctl, and takes the kind of machine it is on
# from the test. Everything else is the script as it ships.

sandbox = tempfile.mkdtemp(prefix="wink-plugin-")
bin_dir = os.path.join(sandbox, "bin")
home = os.path.join(sandbox, "home")
os.makedirs(bin_dir)
os.makedirs(home)


def executable(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    os.chmod(path, 0o755)


patched = launcher
for real, stand_in in (("('/Applications/Wink.app', ", "('" + sandbox + "/Applications/Wink.app', "),
                       ("'/usr/bin/codesign'", "'" + bin_dir + "/codesign'"),
                       ("'/usr/sbin/sysctl'", "'" + bin_dir + "/sysctl'"),
                       ("sub system_name    { $^O }", "sub system_name    { $ENV{FAKE_SYSTEM} // 'darwin' }"),
                       ("sub darwin_version { ((POSIX::uname())[2] =~ /^(\\d+)/)[0] // 0 }",
                        "sub darwin_version { $ENV{FAKE_DARWIN} // 24 }")):
    check(f"the launcher has {real.split(' {')[0].strip()} once, for the test to replace", patched.count(real) == 1, patched.count(real))
    patched = patched.replace(real, stand_in)
executable(os.path.join(sandbox, "wink-mcp.pl"), patched)

# "Signed by Wink" is a file beside the app: Wink.app.signed.
executable(os.path.join(bin_dir, "codesign"),
           '#!/bin/sh\nfor last; do :; done\ncase $2 in -R=*PVCW4PP6LW*) ;; *) exit 2 ;; esac\n'
           '[ -e "${last%/Contents/MacOS/wink-mcp}.signed" ]\n')
executable(os.path.join(bin_dir, "sysctl"), '#!/bin/sh\n[ "${FAKE_ARM64:-1}" = 1 ] || exit 1\necho 1\n')

# A stand-in for Wink's own wink-mcp: it notes how it was started and all it
# hears, and answers requests so a test can tell who replied.
FAKE_BRIDGE = r'''#!/usr/bin/env python3
import json, os, sys
log = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "heard.log"), "a")
log.write("ARGS " + json.dumps(sys.argv[1:]) + "\n"); log.flush()
for line in sys.stdin:
    log.write(line); log.flush()
    message = json.loads(line)
    if "id" in message:
        print(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": {"from": "wink", "method": message["method"]}}), flush=True)
'''


def install_fake(app, signed=True):
    executable(os.path.join(app, "Contents", "MacOS", "wink-mcp"), FAKE_BRIDGE)
    if signed:
        open(app + ".signed", "w").close()


def heard(app):
    path = os.path.join(app, "Contents", "MacOS", "heard.log")
    return read(path).splitlines() if os.path.exists(path) else []


class Session:
    """One MCP client talking to the launcher."""

    def __init__(self, script=None, args=(), inherit=False, **env):
        environment = dict(os.environ) if inherit else {"HOME": home, "PATH": os.environ["PATH"]}
        for name in ("WINK_APP", "WINK_MCP_HEADLESS"):
            environment.pop(name, None)
        environment.update(env)
        self.process = subprocess.Popen(PERL + [script or os.path.join(sandbox, "wink-mcp.pl"), *args],
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                        env=environment)
        self.lines = queue.Queue()
        self.raw = []
        self.said = []  # stderr: the launcher's, the bridge's and Wink's own log
        threading.Thread(target=self._pump, daemon=True).start()
        threading.Thread(target=self._listen, daemon=True).start()

    def _pump(self):
        for line in self.process.stdout:
            self.lines.put(line)
        self.lines.put(None)

    def _listen(self):
        for line in self.process.stderr:  # read as it comes: a full pipe would stall Wink
            self.said.append(line.decode(errors="replace").rstrip())

    def log(self, answer):
        """What a failed check should show: the answer, and the end of the log."""
        return f"{str(answer)[:300]}\n     log: " + "\n          ".join(self.said[-12:])

    def send(self, text):
        self.process.stdin.write(text.encode() + b"\n")
        self.process.stdin.flush()

    def receive(self, timeout=20):
        try:
            line = self.lines.get(timeout=timeout)
        except queue.Empty:
            return None
        if line is None:
            return None
        self.raw.append(line)
        try:
            return json.loads(line)
        except ValueError:
            return {"unparsable": line.decode(errors="replace")}

    def rpc(self, method, params=None, id=1, timeout=20):
        message = {"jsonrpc": "2.0", "id": id, "method": method}
        if params is not None:
            message["params"] = params
        self.send(json.dumps(message))
        return self.result(id, timeout)

    def result(self, id, timeout=20):
        while True:
            message = self.receive(timeout)
            if message is None or message.get("id") == id:
                return message

    def nothing(self, timeout=0.4):
        return self.receive(timeout) is None

    def close(self):
        try:
            self.process.stdin.close()
        except OSError:
            pass
        try:
            self.process.wait(timeout=15)
        except subprocess.TimeoutExpired:
            self.process.kill()
        return self.process.returncode


INIT = {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "plugin-test", "version": "1"}}


def text_of(message):
    return "".join(c["text"] for c in message["result"]["content"])


# Wink isn't installed.
s = Session()
init = s.rpc("initialize", INIT)
check("without Wink: the handshake answers", init and init["result"]["serverInfo"] ==
      {"name": "wink", "title": "Wink Browser", "version": version, "websiteUrl": "https://wink.minnebo.ai"}, init)
check("without Wink: the protocol version is the client's", init and init["result"]["protocolVersion"] == "2025-06-18", init)
check("without Wink: the instructions say so", init and "isn't installed" in init["result"]["instructions"], init)
check("without Wink: tools can change", init and init["result"]["capabilities"] == {"tools": {"listChanged": True}}, init)
s.send('{"jsonrpc":"2.0","method":"notifications/initialized"}')
check("a notification gets no answer", s.nothing())
listed = s.rpc("tools/list", id=2)
tools = listed["result"]["tools"] if listed else []
check("without Wink: one tool, setup", [t["name"] for t in tools] == ["setup"], listed)
check("setup has a title and says what it changes",
      tools and tools[0]["annotations"] == {"title": "Set up Wink", "readOnlyHint": True, "destructiveHint": False,
                                            "idempotentHint": True, "openWorldHint": False}, tools)
called = s.rpc("tools/call", {"name": "setup", "arguments": {}}, id=3)
check("setup says how to get Wink", called and "/wink-browser:setup" in text_of(called) and "wink.minnebo.ai/download" in text_of(called)
      and called["result"]["isError"] is False, called)
called = s.rpc("tools/call", {"name": "tab_open", "arguments": {"url": "https://example.com"}}, id=4)
check("any other tool fails with the same explanation", called and called["result"]["isError"] is True and "isn't installed" in text_of(called), called)
check("ping", s.rpc("ping", id=5) == {"jsonrpc": "2.0", "id": 5, "result": {}})
check("resources and prompts are empty", s.rpc("resources/list", id=6)["result"] == {"resources": []}
      and s.rpc("prompts/list", id=7)["result"] == {"prompts": []})
unknown = s.rpc("server/discover", id=8)
check("an unknown method is refused", unknown and unknown["error"]["code"] == -32601, unknown)
s.send('{"jsonrpc":"2.0","id":99,"result":{}}')
check("an answer to nothing is ignored", s.nothing())
check("the launcher leaves when the client does", s.close() == 0)
check("every line it wrote is JSON", all(json.loads(line) is not None for line in s.raw), s.raw)

# The message forms clients send: other key orders, string ids, nested look-alikes.
s = Session()
s.send('{"method":"initialize","params":{"protocolVersion":"2030-01-01","capabilities":{"x":{"id":7,"method":"no"}},"clientInfo":{"name":"a \\"quoted\\" client","version":"1"}},"jsonrpc":"2.0","id":"a-1"}')
init = s.result("a-1")
check("id and method are found wherever they are", init and init["id"] == "a-1" and "serverInfo" in init["result"], init)
check("an unknown protocol version falls back to the newest", init and init["result"]["protocolVersion"] == "2025-11-25", init)
tricky = 'id "with" \\ and , } ] {'
s.send(json.dumps({"params": {"name": "setup", "arguments": {"id": 1, "method": "tools/list", "deep": [{"id": 2}]}},
                   "id": tricky, "method": "tools/call", "jsonrpc": "2.0"}))
called = s.result(tricky)
check("a string id comes back unchanged", called and called["id"] == tricky and "isn't installed" in text_of(called), called)
s.send('{"jsonrpc":"2.0","id":12,"method":"tools\\/list"}\r')
listed = s.result(12)
check("escaped slashes and CRLF line ends", listed and listed["result"]["tools"][0]["name"] == "setup", listed)
big = s.rpc("tools/call", {"name": "evaluate", "arguments": {"expression": "x" * 300000 + '"}],"id":0'}}, id=13, timeout=60)
check("a 300 kB message", big and big["id"] == 13 and big["result"]["isError"] is True, str(big)[:200])
s.send("")
s.send("not json")
s.send("[1,2,3]")
check("blank lines and junk are ignored", s.rpc("ping", id=14) == {"jsonrpc": "2.0", "id": 14, "result": {}})
s.close()

# Why there is no Wink: the wrong system, an older macOS, an unsigned copy, a bad WINK_APP.
for label, env, phrase in (("on Linux", {"FAKE_SYSTEM": "linux"}, "Apple silicon"),
                           ("on an Intel Mac", {"FAKE_ARM64": "0"}, "Apple silicon"),
                           ("on macOS 13", {"FAKE_DARWIN": "22"}, "macOS 14"),
                           ("with WINK_APP pointing nowhere", {"WINK_APP": sandbox + "/nowhere/Wink.app"}, "WINK_APP")):
    s = Session(**env)
    init = s.rpc("initialize", INIT)
    called = s.rpc("tools/call", {"name": "setup"}, id=2)
    check(f"{label}: says why", init and phrase in init["result"]["instructions"] and phrase in text_of(called)
          and "isn't installed on this Mac yet" not in text_of(called), called)
    s.close()

unsigned = os.path.join(home, "Applications", "Wink.app")
install_fake(unsigned, signed=False)
s = Session()
init = s.rpc("initialize", INIT)
called = s.rpc("tools/call", {"name": "setup"}, id=2)
check("an unsigned Wink is not started", init and "isn't signed" in init["result"]["instructions"] and "PVCW4PP6LW" in text_of(called)
      and heard(unsigned) == [], called)
s.close()
shutil.rmtree(os.path.join(home, "Applications"))

# Wink is installed: the launcher becomes Wink's own server.
for label, app in (("in /Applications", os.path.join(sandbox, "Applications", "Wink.app")),
                   ("in ~/Applications", os.path.join(home, "Applications", "Wink.app"))):
    install_fake(app)
    s = Session()
    init = s.rpc("initialize", INIT)
    check(f"Wink {label}: its own server answers", init and init["result"] == {"from": "wink", "method": "initialize"}, init)
    s.close()
    log = heard(app)
    check(f"Wink {label}: started plainly, and hears every message unchanged",
          log[:1] == ["ARGS []"] and json.loads(log[1])["id"] == 1 and len(log) == 2, log)
    shutil.rmtree(os.path.dirname(app))

own = os.path.join(sandbox, "own build", "Wink.app")
install_fake(own, signed=False)
s = Session(WINK_APP=own, WINK_MCP_HEADLESS="1")
init = s.rpc("initialize", INIT)
s.close()
check("WINK_APP runs that copy, unsigned, and WINK_MCP_HEADLESS=1 makes it private",
      init and init["result"]["from"] == "wink" and heard(own)[:1] == ['ARGS ["--headless"]'], heard(own))
s = Session(args=["--headless"], WINK_APP=own)
s.rpc("ping")
s.close()
check("arguments are passed on", 'ARGS ["--headless"]' in heard(own)[2:], heard(own))

# Wink gets installed while a session is open: the session moves over.
app = os.path.join(sandbox, "Applications", "Wink.app")
s = Session()
s.send(json.dumps({"method": "initialize", "params": INIT, "jsonrpc": "2.0", "id": 0}))
s.result(0)
s.send('{"jsonrpc":"2.0","method":"notifications/initialized"}')
s.rpc("tools/list", id=1)
check("before: setup explains", "isn't installed" in text_of(s.rpc("tools/call", {"name": "setup"}, id=2)))
install_fake(app)
s.send(json.dumps({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "setup"}}))
ready = s.receive()
changed = s.receive()
check("after: setup says Wink is ready", ready and ready.get("id") == 3 and "installed and connected" in text_of(ready), ready)
check("after: Claude hears that the tools changed", changed == {"jsonrpc": "2.0", "method": "notifications/tools/list_changed"}, changed)
listed = s.rpc("tools/list", id=4)
check("after: Wink's own server lists the tools", listed and listed["result"] == {"from": "wink", "method": "tools/list"}, listed)
check("after: nothing else was said", s.nothing())
check("after: the session ends cleanly", s.close() == 0)
log = heard(app)
introduction = json.loads(log[1]) if len(log) > 1 else {}
check("Wink's server hears who the client is, without an id to answer",
      introduction == {"method": "initialize", "params": INIT, "jsonrpc": "2.0"}, log)
check("then that the client is ready, then the rest",
      [json.loads(line).get("method") for line in log[2:]] == ["notifications/initialized", "tools/list"], log)
os.remove(os.path.join(app, "Contents", "MacOS", "heard.log"))

# The same when Claude lists tools again, or calls a tool it remembers.
for label, request, expected in (("a tools/list", {"jsonrpc": "2.0", "id": 7, "method": "tools/list"}, 0),
                                 ("a call of another tool", {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "tab_open", "arguments": {"url": "about:blank"}}}, 1)):
    shutil.rmtree(os.path.dirname(app))
    s = Session()
    s.rpc("initialize", INIT, id="i")
    install_fake(app)
    s.send(json.dumps(request))
    first = s.receive()
    notified = 0
    if first == {"jsonrpc": "2.0", "method": "notifications/tools/list_changed"}:
        notified, first = 1, s.receive()
    check(f"{label} goes to Wink's own server once Wink is there",
          first and first.get("result") == {"from": "wink", "method": request["method"]} and notified == expected, first)
    s.close()
    log = heard(app)
    check(f"{label}: the introduction comes first",
          len(log) == 4 and "id" not in json.loads(log[1]) and json.loads(log[3]) == request, log)
shutil.rmtree(os.path.dirname(app))


# --- The launcher, with a real Wink ----------------------------------------------

if APP:
    class Quiet(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, directory=os.path.join(ROOT, "Tests", "fixtures"), **kwargs)

        def log_message(self, *args):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Quiet)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    page = f"http://127.0.0.1:{server.server_address[1]}/todo.html"
    app_version = subprocess.run(["/usr/bin/defaults", "read", os.path.join(APP, "Contents", "Info"), "CFBundleShortVersionString"],
                                 capture_output=True, text=True).stdout.strip()

    def browse(s, label):
        listed = s.rpc("tools/list", id="list", timeout=120)
        tools = listed["result"]["tools"] if listed and "result" in listed else []
        check(f"{label}: Wink's tools are listed", {"tab_open", "find", "batch", "export_test"} <= {t["name"] for t in tools}, s.log(listed))
        check(f"{label}: every tool has a title and says whether it only reads",
              tools and all(t.get("title") and t["annotations"].get("title") == t["title"]
                            and isinstance(t["annotations"].get("readOnlyHint"), bool)
                            and isinstance(t["annotations"].get("destructiveHint"), bool) for t in tools),
              [t["name"] for t in tools if not t.get("title")])
        opened = s.rpc("tools/call", {"name": "tab_open", "arguments": {"url": page}}, id="open", timeout=120)
        check(f"{label}: a page opens", opened and not opened["result"].get("isError"), s.log(opened))
        found = s.rpc("tools/call", {"name": "find", "arguments": {"text": "Add"}}, id="find", timeout=60)
        check(f"{label}: and can be searched", found and "ref=" in text_of(found), s.log(found))

    # The unchanged launcher, pointed at this Wink.
    s = Session(script=LAUNCHER, inherit=True, WINK_APP=APP, WINK_MCP_HEADLESS="1")
    init = s.rpc("initialize", INIT, timeout=120)
    check("a real Wink: its server answers the handshake",
          init and init["result"]["serverInfo"]["name"] == "wink" and init["result"]["serverInfo"]["version"] == app_version, s.log(init))
    browse(s, "a real Wink")
    check("a real Wink: the session ends cleanly", s.close() == 0)

    # A session that begins without Wink and gets it halfway. (Skipped on a
    # Mac with a Wink in ~/Applications, which the launcher would find at once.)
    # "Installing" Wink puts a Wink.app in the sandbox whose wink-mcp passes
    # everything on to the real one: Wink itself runs from where it was built,
    # not through a link.
    if os.path.exists(os.path.expanduser("~/Applications/Wink.app")):
        print("skip the halfway session: there is a Wink in ~/Applications")
    else:
        installed = os.path.join(sandbox, "Applications", "Wink.app")
        s = Session(inherit=True, WINK_MCP_HEADLESS="1")
        init = s.rpc("initialize", INIT)
        check("halfway: it begins without Wink", init and "isn't installed" in init["result"]["instructions"], init)
        executable(os.path.join(installed, "Contents", "MacOS", "wink-mcp"),
                   "#!/bin/sh\nexec " + shlex.quote(os.path.join(APP, "Contents", "MacOS", "wink-mcp")) + ' "$@"\n')
        open(installed + ".signed", "w").close()
        ready = s.rpc("tools/call", {"name": "setup"}, id="setup")
        check("halfway: setup finds Wink", ready and "installed and connected" in text_of(ready), ready)
        check("halfway: the tools changed", s.receive() == {"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})
        browse(s, "halfway")
        check("halfway: the session ends cleanly", s.close() == 0)

shutil.rmtree(sandbox, ignore_errors=True)
print("PASS" if not failures else f"{len(failures)} check(s) failed: " + "; ".join(failures))
sys.exit(1 if failures else 0)
