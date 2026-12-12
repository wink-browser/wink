import AppKit

/// "Ask where to save each download" (Settings › General), as Safari and Chrome can: each download waits while
/// the user picks its place in a save panel, on the window it came from, one download at a time. A hidden test
/// copy shows no panel: its test answers in the user's place (DebugDriver `download-answer`).
@MainActor
final class DownloadAsking {
    static let shared = DownloadAsking()

    struct Question {
        let id = UUID()
        let name: String
        let folder: URL
        weak var window: NSWindow?
        let answer: (URL?) -> Void
    }

    /// The downloads waiting for a place, oldest first: the first is the one being asked about.
    private(set) var waiting: [Question] = []
    private var asking = false
    private var closing: NSObjectProtocol?

    func ask(name: String, in folder: URL, window: NSWindow?, answer: @escaping (URL?) -> Void) {
        waiting.append(Question(name: name, folder: folder, window: window, answer: answer))
        askNext()
    }

    private func askNext() {
        guard !asking, let question = waiting.first, !DebugDriver.isHeadless else { return }
        asking = true
        let panel = NSSavePanel()
        panel.nameFieldStringValue = question.name
        panel.directoryURL = question.folder
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        let id = question.id
        let done: (NSApplication.ModalResponse) -> Void = { response in
            DownloadAsking.shared.finish(id, response == .OK ? panel.url : nil)
        }
        // On the window the download came from, unless something else is asking there: then on its own.
        if let window = question.window, window.isVisible, window.attachedSheet == nil {
            // (A window closed under its sheet may never say how the sheet ended: then the answer is no.)
            closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window,
                                                             queue: .main) { _ in
                MainActor.assumeIsolated { DownloadAsking.shared.finish(id, nil) }
            }
            panel.beginSheetModal(for: window, completionHandler: done)
        } else {
            panel.begin(completionHandler: done)
        }
    }

    /// The download being asked about gets its place (nil: none, and it's let go), and the next one is asked.
    func answer(_ place: URL?) {
        guard let first = waiting.first else { return }
        finish(first.id, place)
    }

    /// The question `id` is answered, unless it was already.
    private func finish(_ id: UUID, _ place: URL?) {
        guard let first = waiting.first, first.id == id else { return }
        waiting.removeFirst()
        asking = false
        if let closing {
            NotificationCenter.default.removeObserver(closing)
            self.closing = nil
        }
        first.answer(place)
        askNext()
    }
}
