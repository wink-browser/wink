import AppKit
import Observation
import SwiftUI
import WinkEngine

/// Window › Task Manager, as in Chrome: what each of Wink's processes takes of memory and of the processor, measured
/// as Activity Monitor measures them, once a second while the window is open (and only then). A page's process is
/// named by the tabs whose pages are in it, with their icon (double-click to go there); another site's frames have
/// processes of their own. (Chromium's own task manager measures once and never again in this engine, and never the
/// processor: WinkRuntime.processes.) A page's process can be ended from here (a page that runs away with the
/// processor, say): its tabs then say it was ended, and Reload loads them again. Wink's own processes (the app,
/// graphics, the network) are listed but can't be ended.
@MainActor
enum TaskManager {
    private static var window: NSWindow?
    static let model = TaskManagerModel()

    static func show() {
        if window == nil {
            let created = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 420),
                                   styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                   backing: .buffered, defer: false)
            created.title = "Task Manager"
            created.isReleasedWhenClosed = false
            created.isRestorable = false  // (see BrowserWindowController)
            created.minSize = NSSize(width: 440, height: 220)
            created.contentView = NSHostingView(rootView: TaskManagerView(model: model))
            if DebugDriver.isHeadless {  // a hidden test instance never shows windows
                created.alphaValue = 0
                created.ignoresMouseEvents = true
            }
            created.center()
            created.setFrameAutosaveName("TaskManager")
            // Measured only while it can be seen: not once it's closed, nor while it's in the Dock.
            let center = NotificationCenter.default
            center.addObserver(forName: NSWindow.willCloseNotification, object: created, queue: .main) { _ in
                MainActor.assumeIsolated { model.stop() }
            }
            center.addObserver(forName: NSWindow.didMiniaturizeNotification, object: created, queue: .main) { _ in
                MainActor.assumeIsolated { model.stop() }
            }
            center.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: created, queue: .main) { _ in
                MainActor.assumeIsolated { model.start() }
            }
            window = created
        }
        model.start()
        window?.makeKeyAndOrderFront(nil)
        AppDelegate.activate()
    }

    static var isOpen: Bool { window?.isVisible == true }

    static func close() { window?.close() }

    /// It's this window (⌘W closes it, rather than a tab behind it).
    static func owns(_ other: NSWindow) -> Bool { other === window }

    /// The window, for the debug driver's stand-in for ⌘W while it's in front.
    static var debugWindow: NSWindow? { window }
}

@MainActor
@Observable
final class TaskManagerModel {
    struct Row: Identifiable {
        /// Its process's number, as Activity Monitor shows it.
        let id: Int32
        let name: String
        /// "browser" (Wink's own), "renderer" (pages and frames), "gpu", "utility" or "other" (WinkProcess.kind).
        let kind: String
        /// Its memory footprint in bytes (Activity Monitor's Memory column).
        let memory: Int64
        /// Its share of one processor since the last measure, in percent; -1 until it has been measured twice.
        let cpu: Double
        /// The tabs whose pages (or frames) are in it, in the order the windows list them.
        let tabs: [Tab]
        /// It holds those tabs' pages (and shows the first one's icon), not just frames of them.
        var holdsPages = false

        /// A page process can be ended; Wink's own processes can't.
        var canEnd: Bool { kind == "renderer" }

        var memoryText: String {
            memory < 0 ? "–" : ByteCountFormatter.string(fromByteCount: memory, countStyle: .memory)
        }

        var cpuText: String { cpu < 0 ? "–" : String(format: "%.1f", cpu) }
    }

    private(set) var rows: [Row] = []
    /// The order the list is in: largest memory first until a column's heading is clicked.
    var sortOrder = [KeyPathComparator(\Row.memory, order: .reverse)]
    @ObservationIgnored private var timer: Timer?
    /// A measure on its way (it waits for the pages to say which processes they're in).
    @ObservationIgnored private var measuring = false
    /// Counts the times it was closed: a measure that was on its way then is dropped.
    @ObservationIgnored private var generation = 0
    /// Each process's processor time at the last measure, and when that was.
    @ObservationIgnored private var lastTimes: [Int32: (cpu: Double, at: TimeInterval)] = [:]
    /// When a page's process was last ended here: the tabs it held say they were ended, not that they crashed.
    @ObservationIgnored private var lastEnded: Date?
    /// The page process that holds no tab's page or frame, and whether Chromium called it its spare one.
    @ObservationIgnored private var spareProcess: (pid: Int32, spare: Bool)?

    var sortedRows: [Row] { rows.sorted(using: sortOrder) }

    var isMeasuring: Bool { timer != nil }

    /// All of Wink's memory, every process's together.
    var totalMemory: Int64 { rows.reduce(0) { $0 + max($1.memory, 0) } }

    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)  // (also while a menu or a drag is tracking)
        self.timer = timer
        refresh()
        // (Once more half a second on, for the processor's share: it takes two measures.)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            if self?.timer != nil { self?.refresh() }
        }
    }

    /// Closed (or in the Dock): nothing measured, and no tab held on to.
    func stop() {
        timer?.invalidate()
        timer = nil
        generation += 1
        measuring = false
        lastTimes = [:]
        rows = []
    }

    /// Measures again: every process of Wink's, named by what's in it. Each tab's page and frames are asked which
    /// process they're in (a page stuck in a script is known by the one it named when it started).
    func refresh() {
        guard !measuring else { return }
        measuring = true
        var views: [(tab: Tab, view: WinkWebView, reader: Bool)] = []
        for tab in AppDelegate.shared?.allTabs ?? [] {
            if let view = tab.webView, !tab.isAsleep { views.append((tab, view, false)) }
            if let reader = tab.reader { views.append((tab, reader.view, true)) }
        }
        let heard = Heard(waiting: views.count, generation: generation)
        guard !views.isEmpty else { return finish(heard) }
        for (index, item) in views.enumerated() {
            item.view.askProcesses { [weak self] page, frames in
                MainActor.assumeIsolated {
                    heard.answers.append((index, item.tab, item.reader, Int32(page), frames))
                    heard.waiting -= 1
                    if heard.waiting == 0 { self?.finish(heard) }
                }
            }
        }
        // (An answer that never comes, from a view gone meanwhile say, holds up no measure for long.)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.finish(heard) }
    }

    private func finish(_ heard: Heard) {
        guard !heard.finished else { return }
        heard.finished = true
        measured(heard)
    }

    /// What the pages said, gathered.
    private final class Heard {
        var waiting: Int
        var finished = false
        let generation: Int
        var answers: [(order: Int, tab: Tab, reader: Bool, page: Int32, frames: [NSNumber: String])] = []
        init(waiting: Int, generation: Int) {
            self.waiting = waiting
            self.generation = generation
        }
    }

    private func measured(_ heard: Heard) {
        guard heard.generation == generation, timer != nil else { return }  // (closed meanwhile)
        measuring = false
        let now = ProcessInfo.processInfo.systemUptime
        var pages: [Int32: [Tab]] = [:], readers: [Int32: [Tab]] = [:], frames: [Int32: (sites: [String], tabs: [Tab])] = [:]
        for answer in heard.answers.sorted(by: { $0.order < $1.order }) {
            if answer.page > 0 {
                if answer.reader { readers[answer.page, default: []].append(answer.tab) }
                else { pages[answer.page, default: []].append(answer.tab) }
            }
            for (number, address) in answer.frames where number.int32Value != answer.page {
                var held = frames[number.int32Value] ?? ([], [])
                let site = Self.site(of: address)
                if !site.isEmpty, !held.sites.contains(site) { held.sites.append(site) }
                if !held.tabs.contains(where: { $0 === answer.tab }) { held.tabs.append(answer.tab) }
                frames[number.int32Value] = held
            }
        }
        let processes = WinkRuntime.processes
        // A page process that holds none of the tabs' pages or frames: Chromium's spare one (kept ready for the
        // next page) when it says it has one and this is the only such process; a page's of Wink's otherwise.
        let unnamed = processes.filter { process in
            let pid = Int32(process.pid)
            return process.kind == "renderer" && pages[pid] == nil && readers[pid] == nil && frames[pid] == nil
        }
        // (Chromium's list is asked again only when that process is another: each asking sets up its task manager.)
        var spare = false
        if unnamed.count == 1 {
            let pid = Int32(unnamed[0].pid)
            if let known = spareProcess, known.pid == pid {
                spare = known.spare
            } else {
                spare = WinkRuntime.tasks.filter { $0.title == "Spare Renderer" }.count == 1
                spareProcess = (pid, spare)
            }
        }
        var times: [Int32: (cpu: Double, at: TimeInterval)] = [:]
        let before = Dictionary(rows.map { ($0.id, $0.cpu) }, uniquingKeysWith: { first, _ in first })
        rows = processes.map { process in
            let pid = Int32(process.pid)
            var cpu = -1.0
            if let last = lastTimes[pid], now - last.at < 0.4 {
                // (Measured again too soon to tell, after End Process say: as it was.)
                cpu = before[pid] ?? -1
                times[pid] = last
            } else {
                if let last = lastTimes[pid] { cpu = max(0, (process.cpuTime - last.cpu) / (now - last.at) * 100) }
                times[pid] = (process.cpuTime, now)
            }
            var tabs: [Tab] = []
            let name: String
            if let held = pages[pid] {
                tabs = held + (readers[pid] ?? [])
                name = held.map(\.displayTitle).joined(separator: ", ")
            } else if let held = readers[pid] {
                tabs = held
                name = held.map { "\($0.displayTitle) (Reader)" }.joined(separator: ", ")
            } else if let held = frames[pid] {
                tabs = held.tabs
                name = held.sites.isEmpty ? "Frames" : "Frames from " + held.sites.joined(separator: ", ")
            } else {
                name = Self.name(of: process, spare: spare)
            }
            return Row(id: pid, name: name, kind: process.kind, memory: process.memory, cpu: cpu, tabs: tabs,
                       holdsPages: pages[pid] != nil || readers[pid] != nil)
        }
        lastTimes = times
    }

    /// What a process with no page of Wink's in it is called, in plain words.
    private static func name(of process: WinkProcess, spare: Bool) -> String {
        switch process.kind {
        case "browser": return "Wink"
        case "gpu": return "Graphics"
        case "renderer": return spare ? "Spare page process" : "Page process"
        case "utility":
            let known = ["network.mojom.NetworkService": "Network", "storage.mojom.StorageService": "Storage",
                         "audio.mojom.AudioService": "Audio", "video_capture.mojom.VideoCaptureService": "Camera",
                         "data_decoder.mojom.DataDecoderService": "Data Decoder"]
            if let name = known[process.service] { return name }
            // ("printing.mojom.PrintCompositor": "Print Compositor".)
            let last = process.service.split(separator: ".").last.map(String.init) ?? ""
            let words = last.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
            let plain = words.hasSuffix(" Service") ? String(words.dropLast(" Service".count)) : words
            return plain.isEmpty ? "Helper" : plain
        default: return process.service.isEmpty ? "Helper" : process.service
        }
    }

    /// An address's site, as a frame's name shows it ("youtube.com"; a site with no name: its address's start).
    private static func site(of address: String) -> String {
        guard let url = URL(string: address), let host = url.host(percentEncoded: false), !host.isEmpty else {
            return address.split(separator: "/").first.map(String.init) ?? ""
        }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    func row(_ id: Int32) -> Row? { rows.first { $0.id == id } }

    func canEnd(_ ids: Set<Int32>) -> Bool { rows.contains { ids.contains($0.id) && $0.canEnd } }

    /// Ends these page processes, as Chrome's End Process does (one that holds several tabs ends them all).
    func end(_ ids: Set<Int32>) {
        for row in rows where ids.contains(row.id) && row.canEnd {
            lastEnded = Date()
            _ = WinkRuntime.endPageProcess(row.id)
        }
        refresh()
    }

    /// Goes to the (first) tab whose page or frame is in it.
    func show(_ id: Int32) {
        guard let tab = row(id)?.tabs.first, let app = AppDelegate.shared else { return }
        app.reveal(tab)
        AppDelegate.activate()
    }

    /// A page's process was ended here a moment ago (so a tab whose page just ended was ended, not crashed).
    var endedJustNow: Bool { (lastEnded?.timeIntervalSinceNow ?? -.infinity) > -5 }

    /// Debug driver: the rows as listed, one JSON object each.
    var debugRows: String {
        let objects: [[String: Any]] = sortedRows.map {
            ["name": $0.name, "kind": $0.kind, "pid": $0.id, "memory": $0.memory, "cpu": $0.cpu, "end": $0.canEnd,
             "tabs": $0.tabs.map(\.displayTitle), "shown": $0.memoryText, "cpuShown": $0.cpuText]
        }
        let data = (try? JSONSerialization.data(withJSONObject: objects)) ?? Data()
        return String(data: data, encoding: .utf8) ?? "[]"
    }
}

struct TaskManagerView: View {
    @Bindable var model: TaskManagerModel
    @State private var selection = Set<Int32>()

    var body: some View {
        VStack(spacing: 0) {
            Table(model.sortedRows, selection: $selection, sortOrder: $model.sortOrder) {
                TableColumn("Task", value: \.name) { row in
                    HStack(spacing: 7) {
                        TaskIcon(row: row)
                        Text(row.name).lineLimit(1).truncationMode(.middle)
                    }
                    .help(row.name)
                }
                TableColumn("Memory", value: \.memory) { row in
                    Text(row.memoryText).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 70, ideal: 90, max: 130)
                TableColumn("% CPU", value: \.cpu) { row in
                    Text(row.cpuText).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 50, ideal: 64, max: 100)
                TableColumn("PID", value: \.id) { row in
                    Text(String(row.id)).monospacedDigit().foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 44, ideal: 56, max: 80)
            }
            .contextMenu(forSelectionType: Int32.self) { ids in
                if ids.count == 1, let id = ids.first, model.row(id)?.tabs.isEmpty == false {
                    Button("Show Tab") { model.show(id) }
                }
                Button("End Process") { model.end(ids) }.disabled(!model.canEnd(ids))
            } primaryAction: { ids in
                if let id = ids.first { model.show(id) }
            }
            Divider()
            HStack {
                Text(summary)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .help("Double-click a page to go to its tab.")
                Spacer()
                Button("End Process") { model.end(selection) }
                    .disabled(!model.canEnd(selection))
                    .help("Ends the selected pages' processes. Their tabs stay, and load again with Reload.")
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
        }
        .frame(minWidth: 440, minHeight: 220)
    }

    /// "1.2 GB in 9 processes."
    private var summary: String {
        guard !model.rows.isEmpty else { return "" }
        let total = ByteCountFormatter.string(fromByteCount: model.totalMemory, countStyle: .memory)
        return "\(total) in \(model.rows.count) processes"
    }
}

private struct TaskIcon: View {
    let row: TaskManagerModel.Row

    var body: some View {
        Group {
            if let tab = row.tabs.first, row.holdsPages {
                FaviconView(tab: tab)
            } else if row.kind == "browser" {
                Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high)
            } else {
                Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }

    private var symbol: String {
        switch row.kind {
        case "gpu": return "rectangle.on.rectangle"
        case "utility": return "gearshape"
        case "renderer": return "rectangle.dashed"
        default: return "doc"
        }
    }
}
