import AppKit

/// What a download shows outside Wink's windows, as in Safari and Chrome:
/// a progress bar on the file in Finder, and on the Dock's Downloads stack,
/// which shows that folder (the file is published as one being downloaded,
/// and Finder's ✕ on it stops the download); and on Wink's own Dock icon, how
/// many downloads are on their way.
@MainActor
final class DownloadProgress {
    static let shared = DownloadProgress()

    /// The progress published for each download still arriving, by its id.
    private var published: [UInt32: Progress] = [:]
    private var loop: ObservationLoop?

    func start() {
        guard loop == nil else { return }
        loop = ObservationLoop(track: {
            for item in DownloadManager.shared.items {
                _ = (item.isActive, item.received, item.total, item.speed)
            }
        }, onChange: { [weak self] in self?.reflect() })
    }

    private func reflect() {
        let arriving = DownloadManager.shared.items.filter(\.isActive)
        for item in arriving {
            if let progress = published[item.id] {
                measure(progress, item)
            } else {
                publish(item)
            }
        }
        for (id, progress) in published where !arriving.contains(where: { $0.id == id }) {
            progress.unpublish()
            published[id] = nil
        }
        NSApp.dockTile.badgeLabel = arriving.isEmpty ? nil : "\(arriving.count)"
    }

    /// How far along it is, how fast, and how long is left.
    private func measure(_ progress: Progress, _ item: DownloadItem) {
        // A size the site didn't give makes an indeterminate bar.
        progress.totalUnitCount = item.total > 0 ? item.total : -1
        progress.completedUnitCount = item.received
        progress.throughput = item.speed > 0 && !item.isPaused ? Int(item.speed) : nil
        progress.estimatedTimeRemaining = item.speed > 0 && !item.isPaused && item.total > item.received
            ? Double(item.total - item.received) / Double(item.speed) : nil
    }

    /// The file still arriving, set up whole and then published, so Finder can draw its bar.
    private func publish(_ item: DownloadItem) {
        let progress = Progress(parent: nil, userInfo: [
            .fileOperationKindKey: Progress.FileOperationKind.downloading,
            .fileURLKey: URL(fileURLWithPath: item.partPath),
        ])
        progress.kind = .file
        progress.isCancellable = true
        progress.isPausable = false
        // Finder's ✕ on the file (asked on a thread of its own).
        progress.cancellationHandler = { [weak item] in
            DispatchQueue.main.async {
                guard let item else { return }
                DownloadManager.shared.cancel(item)
            }
        }
        measure(progress, item)
        progress.publish()
        published[item.id] = progress
    }

    /// Development (DebugDriver): what Finder is told of a download, "received/total" or "-".
    func summary(for id: UInt32) -> String {
        guard let progress = published[id] else { return "-" }
        return "\(progress.completedUnitCount)/\(progress.totalUnitCount)"
    }

    /// Development (DebugDriver): the number on Wink's Dock icon, or "-".
    var badge: String { NSApp.dockTile.badgeLabel ?? "-" }
}
