import AppKit
import SecurityInterface
import SwiftUI

/// What a click on the lock at the start of the address shows, as in Safari and
/// Chrome: how the page in front came (over an encrypted connection, past a
/// certificate problem, or in the clear) and the certificate the site showed,
/// with the Mac's own certificate viewer for the whole of it. (The shield, at
/// the bar's other end, has the site's privacy and permissions.)
struct SiteInfo: Equatable {
    enum Kind: String {
        case secure  // HTTPS, with a certificate from an authority Wink trusts
        case passed  // HTTPS, with a certificate problem the person chose to pass
        case stopped  // HTTPS, with a certificate problem: Wink stopped before the page
        case plain  // HTTP, out on the web
        case local  // HTTP, from this Mac (or a name set aside for testing)
        case file  // a file on this Mac
        case failed  // the page didn't open
    }

    struct Certificate: Equatable {
        /// Whom it was issued to, and by: a name, and the organisation where it names one.
        let subject: String
        let issuer: String
        let validUntil: Date?
        let expired: Bool
        /// DER, the site's own first, then each that signed the one before.
        let chain: [Data]
    }

    let kind: Kind
    /// Where the page is: its host (and port), or the file's path.
    let place: String
    let host: String
    let certificate: Certificate?
    /// What's wrong with the certificate, in words that follow "its certificate" (passed and stopped).
    let problem: String

    var title: String {
        switch kind {
        case .secure: "Connection is secure"
        case .passed, .stopped, .plain: "Not secure"
        case .local: "Local site"
        case .file: "File on this Mac"
        case .failed: "Not connected"
        }
    }

    var explanation: String {
        switch kind {
        case .secure:
            "The connection is encrypted, and the site proved who it is with a certificate from an authority Wink trusts."
        case .passed:
            "You chose to visit this site although its certificate \(problem). The connection is encrypted, but nothing "
                + "proves who is at the other end. Wink accepts this certificate until you quit."
        case .stopped:
            "Wink stopped before opening this site: its certificate \(problem)."
        case .plain:
            "The connection isn't encrypted: others on the network can see what you send and receive here, and change "
                + "it on the way. Don't enter passwords or card details."
        case .local:
            "The page comes from a server on this Mac (or a name set aside for testing), over a connection that isn't encrypted."
        case .file:
            "The page was opened from a file on this Mac."
        case .failed:
            "The page didn't open, so there's no connection to tell about."
        }
    }

    var symbol: String {
        switch kind {
        case .secure: "lock.fill"
        case .passed, .stopped: "lock.slash.fill"
        case .plain: "exclamationmark.triangle.fill"
        case .local: "laptopcomputer"
        case .file: "doc"
        case .failed: "bolt.horizontal"
        }
    }

    var tint: Color {
        switch kind {
        case .passed, .stopped: .red
        case .plain: .orange
        default: .secondary
        }
    }

    /// The information for the page in `tab`; nil for a page with nothing to tell (a search, Wink's own pages).
    @MainActor static func of(_ tab: Tab) -> SiteInfo? {
        guard let parts = URLComponents(string: tab.url), let scheme = parts.scheme?.lowercased() else { return nil }
        if scheme == "file" {
            return SiteInfo(kind: .file, place: parts.path, host: "", certificate: nil, problem: "")
        }
        guard scheme == "http" || scheme == "https", let host = parts.host?.lowercased(), !host.isEmpty,
              AddressDisplay.searchQuery(parts) == nil else { return nil }
        let place = host + (parts.port.map { ":\($0)" } ?? "")
        let connection = scheme == "https" ? tab.webView?.connectionInfo : nil
        var certificate = connection.map { info in
            Certificate(subject: named(info.subject, info.subjectOrganization), issuer: named(info.issuer, info.issuerOrganization),
                        validUntil: info.validUntil, expired: info.validUntil.map { $0 < .now } ?? false, chain: info.chain)
        }
        var status = connection?.certificateStatus ?? 0
        var validFrom = connection?.validFrom
        if tab.loadFailure != nil {
            guard let refused = tab.certificateError else {
                return SiteInfo(kind: .failed, place: place, host: host, certificate: nil, problem: "")
            }
            if certificate == nil {  // (should the engine not tell of the connection it refused: the warning's own account)
                certificate = Certificate(subject: refused.subject, issuer: refused.issuer, validUntil: refused.validUntil,
                                          expired: refused.validUntil.map { $0 < .now } ?? false, chain: [])
                status = flags(forError: refused.errorCode)
                validFrom = refused.validFrom
            }
            return SiteInfo(kind: .stopped, place: place, host: host, certificate: certificate,
                            problem: problem(status, from: validFrom, until: certificate?.validUntil))
        }
        if scheme == "https" {
            let passed = tab.hasCertificateProblem || connection?.certificateErrors == true
            return SiteInfo(kind: passed ? .passed : .secure, place: place, host: host, certificate: certificate,
                            problem: passed ? problem(status, from: validFrom, until: certificate?.validUntil) : "")
        }
        return SiteInfo(kind: Site.isLocalDevelopment(host) ? .local : .plain, place: place, host: host, certificate: nil,
                        problem: "")
    }

    private static func named(_ name: String, _ organization: String) -> String {
        organization.isEmpty || organization == name ? name : "\(name) · \(organization)"
    }

    /// Chromium's certificate status flags for the net error a refused certificate came with.
    private static func flags(forError code: Int) -> UInt32 {
        switch code {
        case -200: 1 << 0  // ERR_CERT_COMMON_NAME_INVALID
        case -201: 1 << 1  // ERR_CERT_DATE_INVALID
        case -202: 1 << 2  // ERR_CERT_AUTHORITY_INVALID
        case -206: 1 << 6  // ERR_CERT_REVOKED
        case -208: 1 << 8  // ERR_CERT_WEAK_SIGNATURE_ALGORITHM
        case -211: 1 << 11  // ERR_CERT_WEAK_KEY
        case -212: 1 << 14  // ERR_CERT_NAME_CONSTRAINT_VIOLATION
        case -213: 1 << 15  // ERR_CERT_VALIDITY_TOO_LONG
        default: 0
        }
    }

    /// What a certificate's status flags (cef_cert_status_t) say is wrong with it, to follow "its certificate".
    static func problem(_ status: UInt32, from: Date?, until: Date?) -> String {
        var parts: [String] = []
        if status & (1 << 0) != 0 { parts.append("was made for another site") }
        if status & (1 << 1) != 0 {
            if let from, from > .now {
                parts.append("isn't valid until \(from.formatted(date: .long, time: .omitted))")
            } else if let until, until < .now {
                parts.append("expired on \(until.formatted(date: .long, time: .omitted))")
            } else {
                parts.append("is out of date")
            }
        }
        if status & (1 << 2) != 0 { parts.append("isn't signed by an authority Wink trusts") }
        if status & (1 << 6) != 0 { parts.append("was withdrawn by the authority that signed it") }
        if status & ((1 << 8) | (1 << 11)) != 0 { parts.append("is protected too weakly") }
        if status & (1 << 14) != 0 { parts.append("was signed by an authority not allowed to vouch for this site") }
        if status & (1 << 15) != 0 { parts.append("is valid for longer than certificates may be") }
        guard let last = parts.popLast() else { return "has a problem" }
        return parts.isEmpty ? last : parts.joined(separator: ", ") + " and " + last
    }
}

/// The panel itself.
struct SiteInfoPopover: View {
    let info: SiteInfo
    let showCertificate: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: info.symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(info.tint)
                    .frame(width: 22, height: 22)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(info.title).font(.system(size: 14, weight: .semibold))
                    Text(info.place).font(.system(size: 12)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Text(info.explanation)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let certificate = info.certificate {
                Divider()
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                    row("Issued to", certificate.subject)
                    row("Issued by", certificate.issuer)
                    if let until = certificate.validUntil {
                        row(certificate.expired ? "Expired" : "Valid until", until.formatted(date: .long, time: .omitted))
                    }
                }
                if !certificate.chain.isEmpty {
                    Button("Show Certificate", action: showCertificate)
                        .controlSize(.small)
                        .help("The certificate, and each that vouches for it, in the Mac's certificate viewer")
                }
            }
        }
        .padding(16)
        .frame(width: 300, alignment: .leading)
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 12, weight: .medium)).lineLimit(2).textSelection(.enabled)
        }
    }
}

/// One window's site information: shown from the lock, it goes when the
/// page in front changes. (A hidden test copy shows nothing, but keeps what it
/// would have shown, for its tests.)
@MainActor
final class SiteInfoPresenter: NSObject, NSPopoverDelegate {
    private weak var controller: BrowserWindowController?
    private var popover: NSPopover?
    /// The tab and address the information is about, while it's up.
    private var shownFor: (tab: UUID, url: String)?
    private var watch: ObservationLoop?
    /// When a click outside last closed it: a click on the lock that closed it mustn't open it again at once.
    private var closedAt = Date.distantPast
    /// Development: what Show Certificate last showed ("1 Wink Test Server"), since a test copy shows nothing.
    private(set) var certificateShown: String?

    init(controller: BrowserWindowController) {
        self.controller = controller
    }

    var isShown: Bool { shownFor != nil }

    /// Shows the information for the page in front, pointing at `target`; a second click closes it.
    func toggle(from target: NSView) {
        if isShown {
            close()
            return
        }
        guard Date.now.timeIntervalSince(closedAt) > 0.3, let controller, let tab = controller.state.activeTab,
              let info = SiteInfo.of(tab) else { return }
        shownFor = (tab.id, tab.url)
        certificateShown = nil
        watch = ObservationLoop(track: { [weak self] in
            _ = self?.controller?.state.activeTabID
            _ = self?.controller?.state.activeTab?.url
            _ = self?.controller?.state.activeTab?.loadFailure
        }, onChange: { [weak self] in
            guard let self, let shown = self.shownFor, let tab = self.controller?.state.activeTab,
                  tab.id == shown.tab, tab.url == shown.url, tab.loadFailure == nil || SiteInfo.of(tab)?.kind == .stopped
            else { self?.close(); return }
        })
        guard !DebugDriver.isHeadless else { return }
        let content = NSHostingController(rootView: SiteInfoPopover(info: info) { [weak self] in self?.showCertificate() })
        content.sizingOptions = [.preferredContentSize]
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.contentViewController = content
        popover.delegate = self
        popover.show(relativeTo: target.bounds, of: target, preferredEdge: .minY)
        self.popover = popover
    }

    func close() {
        let shown = popover
        popover = nil
        ended()
        shown?.close()
    }

    func popoverDidClose(_ notification: Notification) {
        guard (notification.object as? NSPopover) === popover else { return }
        popover = nil
        closedAt = .now
        ended()
    }

    private func ended() {
        shownFor = nil
        watch?.cancel()
        watch = nil
    }

    /// Show Certificate: the information gives way to the Mac's certificate viewer, over the window.
    func showCertificate() {
        guard let controller, let tab = controller.state.activeTab, let info = SiteInfo.of(tab),
              let chain = info.certificate?.chain, !chain.isEmpty else { return }
        close()
        certificateShown = CertificateViewer.show(chain, host: info.host, over: controller.window)
    }
}

/// The Mac's certificate viewer (SecurityInterface), as Safari and Chrome show it.
@MainActor
enum CertificateViewer {
    /// Shows `chain` (DER, the site's own first) on `window`, checked as a certificate for `host`. Returns what it
    /// showed ("2 *.example.org": how many, and whose the first is); a hidden test copy shows nothing.
    @discardableResult
    static func show(_ chain: [Data], host: String, over window: NSWindow?) -> String {
        let certificates = chain.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        let first = certificates.first.flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? "-"
        let summary = "\(certificates.count) \(first)"
        guard !certificates.isEmpty, !DebugDriver.isHeadless, let window, let panel = SFCertificatePanel.shared() else {
            return summary
        }
        panel.setPolicies(SecPolicyCreateSSL(true, host as CFString))
        panel.beginSheet(for: window, modalDelegate: nil, didEnd: nil, contextInfo: nil, certificates: certificates,
                         showGroup: true)
        return summary
    }
}

/// The lock (and "Not secure") at the start of the address at rest: a click shows the site's information, a press
/// that moves takes the page's link along, as the rest of the bar does.
final class SiteInfoTarget: NSView {
    weak var bar: AddressBarView?
    var open: () -> Void = {}
    /// What VoiceOver says after its name: the site's standing ("Not secure").
    var describe: () -> String? = { nil }
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.cornerCurve = .continuous
        toolTip = "Show site information"
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Site Information")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if bar?.pressAtRest(event, showingSiteInfo: true) == true { return }
        open()
    }

    override func mouseDragged(with event: NSEvent) { bar?.pressMoved(event) }
    override func mouseUp(with event: NSEvent) { bar?.pressEnded() }

    override func accessibilityPerformPress() -> Bool {
        open()
        return true
    }

    override func accessibilityValue() -> Any? { describe() }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override var isHidden: Bool { didSet { if isHidden { hovering = false } } }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let firm = DisplayOptions.shared.increaseContrast
        layer?.backgroundColor = hovering ? NSColor.labelColor.withAlphaComponent(firm ? 0.16 : 0.08).cgColor : .clear
    }
}
