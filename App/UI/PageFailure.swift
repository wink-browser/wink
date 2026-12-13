import AppKit
import SwiftUI
import WinkEngine

/// A page that didn't load, in words a person can act on.
struct FailureText: Equatable {
    var symbol = "exclamationmark.circle"
    var title = "Can’t open this page"
    var detail = ""
    /// The network itself is the likely cause: worth another try once it is back.
    var isConnectivity = false
    /// Trying again sends the form the page came from again: the button says so, and Wink doesn't try by itself.
    var sendsForm = false
    var button: String { sendsForm ? "Send Again" : "Try Again" }

    static func describe(_ failure: LoadFailure) -> FailureText {
        var text = cause(failure)
        // (ERR_CACHE_MISS is only ever a page from a form: see `cause`.)
        if failure.fromForm || failure.code == -400 {
            if failure.code != -400 {
                text.detail = "This page came from a form. Trying again sends the form again, which can repeat what it "
                    + "did, such as an order or a post."
            }
            text.isConnectivity = false
            text.sendsForm = true
        }
        return text
    }

    private static func cause(_ failure: LoadFailure) -> FailureText {
        let host = Site.host(of: failure.url)
        let site = host.isEmpty ? "The site" : host
        switch failure.code {
        case -106:  // ERR_INTERNET_DISCONNECTED
            return FailureText(symbol: "wifi.slash", title: "You’re offline",
                               detail: "Wink will load this page as soon as you’re back online.", isConnectivity: true)
        case -21:  // ERR_NETWORK_CHANGED
            return FailureText(symbol: "wifi.exclamationmark", title: "Your network changed",
                               detail: "The connection was dropped while the page was loading.", isConnectivity: true)
        case -105, -137:  // ERR_NAME_NOT_RESOLVED, ERR_NAME_RESOLUTION_FAILED
            return FailureText(symbol: "questionmark.circle", title: "Can’t find \(host.isEmpty ? "this site" : host)",
                               detail: "Check the address for typos. If it’s right, the site may be gone, or your connection may be down.",
                               isConnectivity: true)
        case -102:  // ERR_CONNECTION_REFUSED
            return FailureText(symbol: "xmark.circle", title: "\(site) refused to connect",
                               detail: "The site may be down, or nothing is answering at this address.")
        case -118, -7:  // ERR_CONNECTION_TIMED_OUT, ERR_TIMED_OUT
            return FailureText(symbol: "clock", title: "\(site) took too long to respond",
                               detail: "The site may be busy or down, or your connection may be slow.", isConnectivity: true)
        case -100, -101, -324, -15:  // CONNECTION_CLOSED, CONNECTION_RESET, EMPTY_RESPONSE, SOCKET_NOT_CONNECTED
            return FailureText(symbol: "bolt.horizontal.circle", title: "The connection was interrupted",
                               detail: "\(site) closed the connection before the page arrived.")
        case -109, -108:  // ERR_ADDRESS_UNREACHABLE, ERR_ADDRESS_INVALID
            return FailureText(symbol: "wifi.exclamationmark", title: "Can’t reach \(host.isEmpty ? "this site" : host)",
                               detail: "No route leads to this address from your network.", isConnectivity: true)
        case -107, -113, -110, -112, -117, -129:  // SSL protocol, cipher mismatch, client certificate, bad MAC…
            return FailureText(symbol: "lock.slash", title: "Can’t connect securely to \(host.isEmpty ? "this site" : host)",
                               detail: "Wink and the site couldn’t agree on how to encrypt the connection, so nothing was sent.")
        case -310:  // ERR_TOO_MANY_REDIRECTS
            return FailureText(symbol: "arrow.triangle.2.circlepath", title: "\(site) keeps redirecting",
                               detail: "The page sends you round in a circle. Clearing this site’s cookies sometimes fixes it.")
        case -6:  // ERR_FILE_NOT_FOUND
            return FailureText(symbol: "doc.questionmark", title: "File not found",
                               detail: "It may have been moved, renamed or deleted.")
        case -10:  // ERR_ACCESS_DENIED
            return FailureText(symbol: "lock", title: "Wink isn’t allowed to open this",
                               detail: "macOS didn’t give Wink access to this file.")
        case -300, -301, -302:  // ERR_INVALID_URL, ERR_DISALLOWED_URL_SCHEME, ERR_UNKNOWN_URL_SCHEME
            return FailureText(symbol: "questionmark.circle", title: "That address doesn’t work",
                               detail: "Wink can’t open addresses of this kind.")
        case -312:  // ERR_UNSAFE_PORT
            return FailureText(symbol: "hand.raised", title: "This port is off limits",
                               detail: "Web pages aren’t served on this port; browsers refuse it to protect other services.")
        case -130, -115, -111:  // ERR_PROXY_CONNECTION_FAILED, ERR_PROXY_AUTH_UNSUPPORTED, ERR_TUNNEL_CONNECTION_FAILED
            return FailureText(symbol: "network.slash", title: "Can’t reach the proxy",
                               detail: "Your Mac is set to reach the web through a proxy that isn’t answering. Check Network in System Settings.")
        case -379:  // ERR_HTTP_RESPONSE_CODE_FAILURE: the site answered with an error and no page of its own
            switch failure.status {
            case 404, 410:
                return FailureText(symbol: "questionmark.circle", title: "Page not found",
                                   detail: "\(site) has nothing at this address. It may have been moved or deleted.")
            case 401, 403:
                return FailureText(symbol: "lock", title: "\(site) won’t show this page",
                                   detail: "You may need to sign in first, or the page isn’t open to you.")
            case 429:
                return FailureText(symbol: "clock", title: "\(site) asks you to slow down",
                                   detail: "It has had too many requests. Try again in a little while.")
            case 500...599:
                return FailureText(symbol: "exclamationmark.triangle", title: "\(site) isn’t working right now",
                                   detail: "The site ran into a problem of its own. Try again in a moment.")
            default:
                return FailureText(title: "\(site) couldn’t show this page",
                                   detail: "It answered with an error and nothing else.")
            }
        case -400:  // ERR_CACHE_MISS: Back or Forward to a page that came from a form, which its site said not to keep
            return FailureText(symbol: "paperplane", title: "This page came from a form",
                               detail: "Showing it again means sending the form again, which can repeat what it did, "
                                   + "such as an order or a post.")
        case -338:  // ERR_INVALID_AUTH_CREDENTIALS
            return FailureText(symbol: "key", title: "\(site) needs you to sign in",
                               detail: "The site asked for a name and password that weren’t given.")
        default:
            return FailureText(detail: "")
        }
    }
}

/// A certificate that was refused, explained.
@MainActor
enum CertificateText {
    static func reason(_ error: WinkCertificateError, now: Date = Date()) -> String {
        switch error.errorCode {
        case -202:
            return !error.subject.isEmpty && error.subject == error.issuer
                ? "Its certificate is signed by the site itself, not by an authority your Mac trusts."
                : "Its certificate comes from an issuer your Mac doesn’t trust."
        case -201:
            if let until = error.validUntil, until < now {
                return "Its certificate expired on \(date(until))."
            }
            if let from = error.validFrom, from > now {
                return "Its certificate isn’t valid until \(date(from))."
            }
            return "Its certificate isn’t valid today."
        case -200:
            return error.subject.isEmpty ? "Its certificate belongs to a different site."
                                         : "Its certificate belongs to a different site (\(error.subject))."
        case -206: return "Its certificate was revoked by whoever issued it."
        case -208, -211: return "Its certificate uses encryption too weak to trust."
        case -213: return "Its certificate is valid for longer than certificates may be."
        case -212: return "Its certificate breaks the limits its issuer works under."
        case -214: return "Its certificate is missing from the public logs it has to be in."
        case -203, -207: return "Its certificate is malformed."
        case -217: return "Something known to intercept connections sits between you and the site."
        default: return "Its certificate couldn’t be verified."
        }
    }

    /// Wrong dates are often the Mac's clock, not the site.
    static func mentionsClock(_ error: WinkCertificateError) -> Bool { error.errorCode == -201 }

    /// Why there is no way through, when there isn't.
    static func noWayThrough(_ error: WinkCertificateError) -> String? {
        if error.allowsException { return nil }
        if error.strictTransport {
            return "\(error.host) told browsers never to accept a connection like this one, so there is no way around the warning. That is the site protecting you."
        }
        return "A problem of this kind can’t be set aside."
    }

    static func name(of code: Int) -> String {
        let names: [Int: String] = [
            -200: "ERR_CERT_COMMON_NAME_INVALID", -201: "ERR_CERT_DATE_INVALID", -202: "ERR_CERT_AUTHORITY_INVALID",
            -203: "ERR_CERT_CONTAINS_ERRORS", -204: "ERR_CERT_NO_REVOCATION_MECHANISM",
            -205: "ERR_CERT_UNABLE_TO_CHECK_REVOCATION", -206: "ERR_CERT_REVOKED", -207: "ERR_CERT_INVALID",
            -208: "ERR_CERT_WEAK_SIGNATURE_ALGORITHM", -210: "ERR_CERT_NON_UNIQUE_NAME", -211: "ERR_CERT_WEAK_KEY",
            -212: "ERR_CERT_NAME_CONSTRAINT_VIOLATION", -213: "ERR_CERT_VALIDITY_TOO_LONG",
            -214: "ERR_CERTIFICATE_TRANSPARENCY_REQUIRED", -217: "ERR_CERT_KNOWN_INTERCEPTION_BLOCKED",
        ]
        return names[code] ?? "ERR_CERT (\(code))"
    }

    static func date(_ date: Date) -> String {
        date.formatted(date: .long, time: .omitted)
    }

    /// "AB CD EF …" in groups, easier to compare by eye.
    static func fingerprint(_ hex: String) -> String {
        var groups: [String] = []
        var rest = Substring(hex.uppercased())
        while !rest.isEmpty {
            groups.append(String(rest.prefix(4)))
            rest = rest.dropFirst(4)
        }
        return groups.joined(separator: " ")
    }
}

/// Shown over the card when the page in front crashed or never arrived.
struct PageFailureView: View {
    let state: BrowserWindowState
    let controller: BrowserWindowController

    var body: some View {
        let tab = state.activeTab
        Group {
            if let tab, tab.hasCrashed {
                crashed
            } else if let tab, let error = tab.certificateError, tab.loadFailure != nil {
                certificate(error, tab: tab)
            } else if let tab, let failure = tab.loadFailure {
                failed(failure, tab: tab)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        .onChange(of: state.activeTabID) { _, _ in state.failureDetailsVisible = false }
        .onChange(of: tab?.loadFailure) { _, _ in state.failureDetailsVisible = false }
    }

    private var crashed: some View {
        let text = CrashText.describe(endedInTaskManager: state.activeTab?.endedInTaskManager == true)
        return VStack(spacing: 14) {
            mark(text.symbol)
            Text(text.title).font(.system(size: 17, weight: .semibold))
            Text(text.detail)
                .font(.system(size: 13)).foregroundStyle(.secondary)
            Button("Reload") { controller.reload() }
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
        }
        .padding(32)
    }

    private func failed(_ failure: LoadFailure, tab: Tab) -> some View {
        let text = FailureText.describe(failure)
        return VStack(spacing: 14) {
            mark(text.symbol)
            Text(text.title).font(.system(size: 17, weight: .semibold)).multilineTextAlignment(.center)
            if !text.detail.isEmpty {
                Text(text.detail).font(.system(size: 13)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 440)
            }
            Text(URLInput.display(failure.url)).font(.system(size: 12)).foregroundStyle(.tertiary)
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 440)
            HStack(spacing: 10) {
                // (Return sends nothing again by itself: the button has to be pressed for that.)
                Button(text.button) { text.sendsForm ? controller.sendFormAgain(tab) : controller.reload() }
                    .controlSize(.large)
                    .keyboardShortcut(text.sendsForm ? nil : .defaultAction)
                // A page of the Reading List can be read as it was kept, while the network is away.
                if text.isConnectivity, ReadingList.shared.copy(of: failure.url) != nil {
                    Button("Open Saved Copy") { controller.openReadingListCopy(tab) }
                        .controlSize(.large)
                }
            }
            Text(failure.status > 0 ? failure.description  // "HTTP 404" needs no number of the engine's beside it
                 : failure.description.isEmpty ? "Error \(failure.code)" : "\(failure.description) (\(failure.code))")
                .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.quaternary)
                .textSelection(.enabled)
        }
        .padding(32)
    }

    private func certificate(_ error: WinkCertificateError, tab: Tab) -> some View {
        VStack(spacing: 14) {
            mark("lock.slash", tint: Color(nsColor: .systemRed))
            Text("This connection isn’t private").font(.system(size: 17, weight: .semibold))
            VStack(spacing: 6) {
                Text("Wink can’t be sure this is really \(Text(error.host).fontWeight(.semibold)). \(CertificateText.reason(error))")
                Text("Someone on your network may be trying to read what you send, or the site may be set up wrong.")
                if CertificateText.mentionsClock(error) {
                    Text("If your Mac’s date is wrong, set it right and try again.")
                }
            }
            .font(.system(size: 13)).foregroundStyle(.secondary)
            .multilineTextAlignment(.center).frame(maxWidth: 460)

            HStack(spacing: 10) {
                Button(tab.canGoBack ? "Go Back" : "Close Tab") { controller.leaveFailedPage(tab) }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                Button(state.failureDetailsVisible ? "Hide Details" : "Details") { state.failureDetailsVisible.toggle() }
                    .controlSize(.large)
            }
            if state.failureDetailsVisible { details(error, tab: tab) }
        }
        .padding(32)
        .animation(.smooth(duration: 0.2), value: state.failureDetailsVisible)
    }

    private func details(_ error: WinkCertificateError, tab: Tab) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                row("Issued to", error.subject.isEmpty ? "—" : error.subject)
                row("Issued by", error.issuer.isEmpty ? "—" : error.issuer)
                if let from = error.validFrom, let until = error.validUntil {
                    row("Valid", "\(CertificateText.date(from)) – \(CertificateText.date(until))")
                }
                if !error.fingerprint.isEmpty {
                    row("SHA-256", CertificateText.fingerprint(error.fingerprint), monospaced: true)
                }
                row("Error", "\(CertificateText.name(of: error.errorCode)) (\(error.errorCode))", monospaced: true)
            }
            Divider()
            if let wall = CertificateText.noWayThrough(error) {
                Text(wall).font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("If you know why this happens (your own server, a device at home), you can go on. Wink accepts this certificate for \(error.host) until you quit, and keeps marking the site as not secure.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Visit \(error.host) Anyway") { controller.visitDespiteCertificateError(tab) }
                    .buttonStyle(.link)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(nsColor: .systemRed))
            }
        }
        .padding(14)
        .frame(maxWidth: 460, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.fill(0.045)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline))
    }

    private func row(_ label: String, _ value: String, monospaced: Bool = false) -> some View {
        GridRow {
            Text(label).font(.system(size: 11.5)).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value)
                .font(.system(size: monospaced ? 10.5 : 11.5, design: monospaced ? .monospaced : .default))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func mark(_ symbol: String, tint: Color? = nil) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 34, weight: .light))
            .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
            .accessibilityHidden(true)
    }
}

/// What a tab whose page's process ended says: it crashed, or it was ended in the Task Manager.
enum CrashText {
    static func describe(endedInTaskManager: Bool) -> (symbol: String, title: String, detail: String) {
        endedInTaskManager
            ? ("xmark.octagon", "This page was ended",
               "Its process was ended in the Task Manager. Reload to load it again.")
            : ("exclamationmark.triangle", "This page stopped working",
               "Something in the page made it crash. Your other tabs are fine.")
    }
}
