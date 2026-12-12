import Foundation
import Network

/// Knows when the Mac gets its network back, so that pages which failed for
/// want of one load by themselves. Chromium already tries a failed page again
/// now and then, but only the one on screen; this covers every tab, so the
/// ones in the background are there when you get to them. It only watches the
/// Mac's own network interfaces: nothing is sent anywhere to find out.
@MainActor
final class Connectivity {
    static let shared = Connectivity()

    private let monitor = NWPathMonitor()
    private(set) var isOnline = true
    private var pendingRetry: DispatchWorkItem?

    func start() {
        monitor.pathUpdateHandler = { path in
            let online = path.status == .satisfied
            DispatchQueue.main.async { MainActor.assumeIsolated { Connectivity.shared.update(online: online) } }
        }
        monitor.start(queue: DispatchQueue(label: "app.wink.connectivity", qos: .utility))
    }

    /// The network came or went.
    func update(online: Bool) {
        guard online != isOnline else { return }
        isOnline = online
        pendingRetry?.cancel()
        pendingRetry = nil
        guard online else { return }
        // A moment for the connection to settle (an address, a resolver)
        // before asking again.
        let work = DispatchWorkItem { [weak self] in self?.retryFailedPages() }
        pendingRetry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    /// Another try for every page that failed in a way a missing network explains.
    private func retryFailedPages() {
        pendingRetry = nil
        for tab in AppDelegate.shared?.allTabs ?? [] {
            // Not a page that is already being tried again.
            guard let failure = tab.loadFailure, tab.certificateError == nil, !tab.hasCrashed, !tab.isLoading,
                  tab.webView != nil, !tab.isAsleep, FailureText.describe(failure).isConnectivity else { continue }
            tab.reload()
        }
    }
}
