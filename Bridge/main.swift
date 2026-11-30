// wink-mcp — stdio bridge between an MCP client (Claude Code, Claude Desktop,
// any agent) and the Wink browser.
//
//   claude mcp add --scope user wink -- /Applications/Wink.app/Contents/MacOS/wink-mcp
//
// The MCP server itself lives inside Wink and listens on a Unix domain socket
// that only the current user can reach (0700 directory, peer-uid checked).
// This process relays newline-delimited JSON-RPC in both directions. It never
// opens a network port.
//
// `wink-mcp --headless` gives the agent a private browser instead of the
// user's: an invisible Wink with a fresh, throwaway profile in a temporary
// folder, started on the first tool call and removed when the session ends.
// Agents can run as many as they like side by side (CI, parallel sessions).
//
// It is also what makes Wink pleasant to leave installed in every agent:
// - Lazy: an agent session starting up doesn't open Wink. The handshake and
//   the tool list come from a small file Wink writes next to its socket
//   (run/mcp-server.json); Wink opens on the first tool call.
// - Resilient: if Wink quits or restarts (an update, a crash), the next call
//   reopens it and replays the handshake, so the agent keeps its browser
//   tools instead of losing them for the rest of its session.

import Darwin
import Foundation

// The bridge lives in Wink.app/Contents/MacOS, so Foundation resolves the
// enclosing app as the main bundle. Talking to (and launching) that exact copy
// keeps a side-by-side dev build separate from the installed one.
let bundleIdentifier = Bundle.main.bundleIdentifier ?? "app.wink.browser"
let appBundlePath: String? = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.bundleURL.path : nil

func log(_ message: String) {
    let text = "wink-mcp: \(message)\n"
    text.utf8CString.withUnsafeBufferPointer { _ = Darwin.write(STDERR_FILENO, $0.baseAddress, $0.count - 1) }
}

func installedSocketPath() -> String {
    let home = getenv("HOME").map { String(cString: $0) } ?? NSHomeDirectory()
    let folder = bundleIdentifier == "app.wink.browser" ? "Wink" : bundleIdentifier
    return home + "/Library/Application Support/\(folder)/run/mcp.sock"
}

/// Anything but the options below is a mistake worth stopping for: with a
/// misspelt --headless, an agent meant for a private browser would get the
/// user's own.
let usage = """
    wink-mcp: the MCP server of the Wink browser, over stdio.

      wink-mcp              drive the user's Wink (it opens on the first tool call)
      wink-mcp --headless   drive a private, invisible Wink with a throwaway profile
      wink-mcp --version    print Wink's version

    """
for argument in CommandLine.arguments.dropFirst() {
    switch argument {
    case "--headless":
        continue
    case "--version":
        print("wink-mcp \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")")
        exit(0)
    case "--help", "-h":
        print(usage, terminator: "")
        exit(0)
    default:
        log("unknown option \(argument)")
        FileHandle.standardError.write(Data(usage.utf8))
        exit(2)
    }
}

let headless = CommandLine.arguments.contains("--headless")

/// The private instance's folder (profile, socket), made 0700 by mkdtemp.
let headlessHome: String? = {
    guard headless else { return nil }
    var template = Array((NSTemporaryDirectory() as NSString).appendingPathComponent("wink-XXXXXX").utf8CString)
    let made = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress!) != nil }
    return made ? String(cString: template) : nil
}()

func socketPath() -> String {
    if let headlessHome { return headlessHome + "/mcp.sock" }
    if let override = getenv("WINK_MCP_SOCKET"), override.pointee != 0 { return String(cString: override) }
    return installedSocketPath()
}

let path = socketPath()
/// What Wink last said about itself (see MCPServer.writeHandshake). A headless
/// session borrows the installed Wink's, so it too starts without opening Wink.
let handshakeFile = URL(fileURLWithPath: headless ? installedSocketPath() : path)
    .deletingLastPathComponent().appendingPathComponent("mcp-server.json").path

/// The private headless Wink, while it runs.
nonisolated(unsafe) var headlessPID: pid_t = 0

/// Stops the private instance and deletes its folder (profile and all).
func cleanUpHeadless() {
    guard headless else { return }
    if headlessPID > 0 {
        kill(headlessPID, SIGTERM)
        let deadline = Date.now + 3
        var status: Int32 = 0
        while waitpid(headlessPID, &status, WNOHANG) == 0 && Date.now < deadline { usleep(50_000) }
        if waitpid(headlessPID, &status, WNOHANG) == 0 { kill(headlessPID, SIGKILL); waitpid(headlessPID, &status, 0) }
        headlessPID = 0
    }
    if let headlessHome { try? FileManager.default.removeItem(atPath: headlessHome) }
}

func connectSocket(_ path: String) -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let maxLength = MemoryLayout.size(ofValue: address.sun_path)
    guard path.utf8.count < maxLength else { close(fd); log("socket path too long: \(path)"); return nil }
    _ = withUnsafeMutablePointer(to: &address.sun_path) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: maxLength) { strncpy($0, path, maxLength) }
    }
    let result = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    if result != 0 { close(fd); return nil }
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    return fd
}

func launchWink() {
    if headless {
        launchHeadless()
        return
    }
    var args = ["/usr/bin/open", "-g"]
    // A side-by-side dev build passes its test settings on (never the release).
    if bundleIdentifier != "app.wink.browser" {
        for (key, value) in ProcessInfo.processInfo.environment where key.hasPrefix("WINK_DEBUG") || key == "WINK_HOME" {
            args += ["--env", "\(key)=\(value)"]
        }
    }
    args += appBundlePath.map { [$0] } ?? ["-b", bundleIdentifier]
    var pid: pid_t = 0
    var cArgs = args.map { strdup($0) } + [nil]
    defer { cArgs.forEach { free($0) } }
    if posix_spawn(&pid, args[0], nil, nil, &cArgs, environ) == 0 {
        var status: Int32 = 0
        waitpid(pid, &status, 0)
    }
}

/// Starts the private instance as this process's child, with its own home.
func launchHeadless() {
    guard let appBundlePath, let headlessHome else { return }
    if headlessPID > 0 {  // a previous one died: reap it
        var status: Int32 = 0
        waitpid(headlessPID, &status, WNOHANG)
    }
    let executable = appBundlePath + "/Contents/MacOS/Wink"
    var env = ProcessInfo.processInfo.environment
    env["WINK_HOME"] = headlessHome + "/home"
    env["WINK_MCP_SOCKET"] = path
    env["WINK_HEADLESS"] = "1"
    env["WINK_AGENT_TOKEN"] = nil
    var cArgs: [UnsafeMutablePointer<CChar>?] = [strdup(executable), nil]
    var cEnv = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { cArgs.forEach { free($0) }; cEnv.forEach { free($0) } }
    // Our stdout is the agent's JSON-RPC channel: the browser must never write to it.
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
    defer { posix_spawn_file_actions_destroy(&actions) }
    var pid: pid_t = 0
    if posix_spawn(&pid, executable, &actions, nil, &cArgs, &cEnv) == 0 { headlessPID = pid }
}


/// The app this agent runs inside, when that app says so, so Wink can name the
/// session after the agent rather than its client ("Nova · storefront" instead
/// of a row of identical "Claude Code"s). flock exports these to every agent it
/// starts. They are labels only: an agent controls its own environment, so
/// nothing here grants anything.
func hostInfo() -> [String: String]? {
    func env(_ name: String) -> String? {
        guard let raw = getenv(name) else { return nil }
        let value = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : String(value.prefix(80))
    }
    guard let pane = env("FLOCK_PANE_ID") else { return nil }
    var host: [String: String] = ["app": "flock", "pane": pane]
    if let agent = env("FLOCK_AGENT_NAME") { host["agent"] = agent }
    if let repo = env("FLOCK_REPO_NAME") { host["repo"] = repo }
    if let workspace = env("FLOCK_WORKSPACE_ID") { host["workspace"] = workspace }
    return host
}

func parentProcessPath() -> String {
    var buffer = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
    let length = proc_pidpath(getppid(), &buffer, UInt32(buffer.count))
    return length > 0 ? String(cString: buffer) : ""
}

func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return true }
        var offset = 0
        while offset < raw.count {
            let n = Darwin.write(fd, base + offset, raw.count - offset)
            if n < 0 { if errno == EINTR || errno == EAGAIN { usleep(1000); continue }; return false }
            offset += n
        }
        return true
    }
}

func encode(_ object: Any) -> Data {
    var data = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
    data.append(0x0A)
    return data
}

/// A JSON-RPC id as a dictionary key (ids are numbers or strings).
func idKey(_ id: Any) -> String {
    if let string = id as? String { return "s:" + string }
    return "n:\(id)"
}

/// Lines split from a byte stream.
struct LineReader {
    private var buffer = Data()
    let fd: Int32

    init(fd: Int32) { self.fd = fd }

    /// The next complete line, or nil at end of stream.
    mutating func next() -> Data? {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<newline)
                buffer.removeSubrange(buffer.startIndex...newline)
                return line
            }
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 {
                if buffer.isEmpty { return nil }
                let rest = buffer
                buffer.removeAll()
                return rest
            }
            buffer.append(chunk, count: n)
        }
    }
}

final class Bridge: @unchecked Sendable {
    private let lock = NSLock()
    private let outputLock = NSLock()
    /// The socket to Wink; -1 while not connected.
    private var upstream: Int32 = -1
    private var generation = 0
    /// The client's initialize request, replayed whenever we (re)connect.
    private var initializeRequest: [String: Any]?
    private var replayCount = 0
    /// Requests forwarded to Wink and not answered yet: id key → (id, method).
    private var pending: [String: (id: Any, method: String)] = [:]
    /// Ids of handshakes the bridge replays itself; Wink's answers stay here.
    private var swallowed: Set<String> = []

    // MARK: Client → Wink

    func run() {
        var stdin = LineReader(fd: STDIN_FILENO)
        while let line = stdin.next() {
            guard !line.isEmpty else { continue }
            handle(line)
        }
        // The client is done: let Wink finish answering, then leave (a private
        // headless Wink goes with us).
        lock.lock()
        let fd = upstream
        lock.unlock()
        if fd >= 0 {
            shutdown(fd, SHUT_WR)
            let deadline = Date.now + 2
            while Date.now < deadline {
                lock.lock(); let open = upstream >= 0 && !pending.isEmpty; lock.unlock()
                if !open { break }
                usleep(20_000)
            }
        }
        cleanUpHeadless()
        exit(0)
    }

    private func handle(_ line: Data) {
        let object = try? JSONSerialization.jsonObject(with: line)
        let message = object as? [String: Any]
        let method = message?["method"] as? String
        let id = message?["id"]

        if method == "initialize", let message {
            lock.lock(); initializeRequest = message; lock.unlock()
            // Wink already open: talk to it directly. Otherwise answer from
            // what it wrote last time, and open it only when a tool is used.
            if connect(launch: false, replay: false) {
                forward(line, id: id, method: method)
            } else if let handshake = Self.handshake() {
                reply(id, Self.initializeResult(handshake, requested: (message["params"] as? [String: Any])?["protocolVersion"] as? String))
            } else if connect(launch: true, replay: false) {
                forward(line, id: id, method: method)
            } else {
                replyError(id, "Couldn't open Wink. Is it installed?")
            }
            return
        }

        lock.lock(); let connected = upstream >= 0; lock.unlock()
        if connected {
            forward(line, id: id, method: method)
            return
        }

        switch method {
        case "notifications/initialized"?, "notifications/cancelled"?:
            return  // replayed with the handshake when Wink opens
        case "ping"?:
            reply(id, [:])
        case "tools/list"?:
            if let handshake = Self.handshake(), let tools = handshake["tools"] {
                reply(id, ["tools": tools])
            } else {
                connectThenForward(line, id: id, method: method)
            }
        case "resources/list"?: reply(id, ["resources": []])
        case "resources/templates/list"?: reply(id, ["resourceTemplates": []])
        case "prompts/list"?: reply(id, ["prompts": []])
        case "logging/setLevel"?: reply(id, [:])
        case "tools/call"?, nil:
            // Real work (or a batch): this is when Wink opens.
            if message?["result"] != nil || message?["error"] != nil { return }  // a reply meant for Wink's last session
            connectThenForward(line, id: id, method: method)
        case let method?:
            // Anything else Wink doesn't implement either (e.g. Claude Code's
            // `server/discover` probe, which falls back to initialize).
            if !method.hasPrefix("notifications/") {
                replyError(id, "Method not found: \(method)", code: -32601)
            }
        }
    }

    private func connectThenForward(_ line: Data, id: Any?, method: String?, retry: Bool = true) {
        if connect(launch: true, replay: true) {
            forward(line, id: id, method: method, retry: retry)
        } else if let id {
            fail(id, method: method ?? "", "Couldn't open Wink. If it is open, check Settings › Agents › Let agents connect.")
        }
    }

    private func forward(_ line: Data, id: Any?, method: String?, retry: Bool = true) {
        lock.lock()
        let fd = upstream
        let key = id.map(idKey)
        if fd >= 0, let id, let key, let method { pending[key] = (id, method) }
        lock.unlock()
        var payload = line
        payload.append(0x0A)
        if fd >= 0 && writeAll(fd, payload) { return }
        // Wink went away between the check and the write: reconnect, once.
        if let key { lock.lock(); pending.removeValue(forKey: key); lock.unlock() }
        disconnected(fd)
        if retry, id != nil || method != nil {
            connectThenForward(line, id: id, method: method, retry: false)
        } else if let id {
            fail(id, method: method ?? "", "Lost the connection to Wink. Call the tool again.")
        }
    }

    // MARK: Connection

    /// Connects to Wink (opening it if `launch`), introduces the bridge and,
    /// when `replay`, repeats the client's handshake on the new connection.
    private func connect(launch: Bool, replay: Bool) -> Bool {
        lock.lock()
        if upstream >= 0 { lock.unlock(); return true }
        lock.unlock()

        var fd = connectSocket(path)
        if fd == nil && launch {
            launchWink()
            let deadline = Date.now + 25
            while fd == nil && Date.now < deadline {
                usleep(150_000)
                fd = connectSocket(path)
            }
        }
        guard let fd else { return false }

        // Identify ourselves first. The token is set when Wink itself launched
        // the agent (pre-approved); other agents are approved by the user in Wink.
        let token = getenv("WINK_AGENT_TOKEN").map { String(cString: $0) } ?? ""
        var hello: [String: Any] = ["wink_bridge": 1, "pid": Int(getpid()), "parent": parentProcessPath(), "token": token]
        if let host = hostInfo() { hello["host"] = host }
        var outgoing = encode(hello)

        lock.lock()
        if replay, var initialize = initializeRequest {
            replayCount += 1
            let id = "wink-bridge-\(replayCount)"
            initialize["id"] = id
            swallowed.insert(idKey(id))
            outgoing += encode(initialize)
            outgoing += encode(["jsonrpc": "2.0", "method": "notifications/initialized"])
        }
        upstream = fd
        generation += 1
        let current = generation
        lock.unlock()

        // The reader owns the descriptor and closes it when Wink hangs up.
        let reader = Thread { [self] in pumpFromWink(fd, generation: current) }
        reader.start()
        guard writeAll(fd, outgoing) else { disconnected(fd); return false }
        return true
    }

    // MARK: Wink → client

    private func pumpFromWink(_ fd: Int32, generation: Int) {
        var lines = LineReader(fd: fd)
        while let line = lines.next() {
            guard !line.isEmpty else { continue }
            let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
            if let id = message?["id"], message?["method"] == nil {
                let key = idKey(id)
                lock.lock()
                let isOwn = swallowed.remove(key) != nil
                pending.removeValue(forKey: key)
                lock.unlock()
                if isOwn { continue }
            }
            var payload = line
            payload.append(0x0A)
            output(payload)
        }
        lock.lock()
        let stillCurrent = self.generation == generation
        lock.unlock()
        if stillCurrent { disconnected(fd) }
        close(fd)
    }

    /// Wink closed the connection (quit, restarted, updated): answer what was
    /// in flight so the agent isn't left waiting, and reconnect on demand.
    private func disconnected(_ fd: Int32) {
        lock.lock()
        guard fd >= 0, upstream == fd else { lock.unlock(); return }
        upstream = -1
        let orphans = Array(pending.values)
        pending.removeAll()
        swallowed.removeAll()
        lock.unlock()
        shutdown(fd, SHUT_RDWR)  // wakes the reader, which closes it
        for request in orphans {
            fail(request.id, method: request.method, "Wink closed before this finished (it may have restarted). Call the tool again; Wink reopens by itself.")
        }
    }

    // MARK: Replies

    private func output(_ data: Data) {
        outputLock.lock()
        defer { outputLock.unlock() }
        if !writeAll(STDOUT_FILENO, data) { cleanUpHeadless(); exit(0) }
    }

    private func reply(_ id: Any?, _ result: [String: Any]) {
        guard let id else { return }
        output(encode(["jsonrpc": "2.0", "id": id, "result": result]))
    }

    private func replyError(_ id: Any?, _ message: String, code: Int = -32000) {
        guard let id else { return }
        output(encode(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]))
    }

    /// A tool call fails as a tool result the model can read; anything else as a JSON-RPC error.
    private func fail(_ id: Any, method: String, _ message: String) {
        if method == "tools/call" {
            reply(id, ["content": [["type": "text", "text": message]], "isError": true])
        } else {
            replyError(id, message)
        }
    }

    // MARK: Handshake file

    /// The tools as Wink described them last time, if that was this very
    /// build of this very version. After an update, or when the file was
    /// written by another copy of Wink (a headless session borrows the
    /// installed Wink's file, and a development build shares its version
    /// number with a release), the list could be another build's.
    static func handshake() -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: handshakeFile),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let info = object["serverInfo"] as? [String: Any], object["tools"] != nil,
              info["version"] as? String == Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
              let build = buildStamp, object["build"] as? String == build
        else { return nil }
        return object
    }

    /// Which build of Wink this bridge belongs to: the size and date of the
    /// app's executable beside it, as Wink itself notes them in the handshake
    /// file (MCPSessionController.buildStamp).
    static let buildStamp: String? = {
        var info = stat()
        guard let appBundlePath, stat(appBundlePath + "/Contents/MacOS/Wink", &info) == 0 else { return nil }
        return "\(info.st_size)-\(info.st_mtimespec.tv_sec)"
    }()

    static func initializeResult(_ handshake: [String: Any], requested: String?) -> [String: Any] {
        let supported = handshake["protocolVersions"] as? [String] ?? ["2025-06-18"]
        let version = requested.flatMap { supported.contains($0) ? $0 : nil } ?? supported[0]
        var result: [String: Any] = [
            "protocolVersion": version,
            "capabilities": handshake["capabilities"] ?? ["tools": ["listChanged": false]],
            "serverInfo": handshake["serverInfo"]!,
        ]
        if let instructions = handshake["instructions"] { result["instructions"] = instructions }
        return result
    }
}

signal(SIGPIPE, SIG_IGN)
// Claude Code ending the session: take the private headless Wink down with us.
var signalSources: [DispatchSourceSignal] = []
if headless {
    for sig in [SIGTERM, SIGINT, SIGHUP] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
        source.setEventHandler { cleanUpHeadless(); exit(0) }
        source.resume()
        signalSources.append(source)
    }
}
Bridge().run()
