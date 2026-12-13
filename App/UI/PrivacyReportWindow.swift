import AppKit
import Observation
import SwiftUI

/// Wink › Privacy Report (also the shield's Privacy Report button): the trackers and ad servers Wink kept from the
/// websites you visited in the last 30 days (PrivacyReport), by website or by tracker, as Safari's report shows them.
@MainActor
enum PrivacyReportWindow {
    private static var window: NSWindow?
    static let model = PrivacyReportModel()

    static func show() {
        if window == nil {
            let created = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 560),
                                   styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                   backing: .buffered, defer: false)
            created.title = "Privacy Report"
            created.isReleasedWhenClosed = false
            created.isRestorable = false  // (see BrowserWindowController)
            created.minSize = NSSize(width: 400, height: 360)
            created.contentView = NSHostingView(rootView: PrivacyReportView(model: model))
            if DebugDriver.isHeadless {  // a hidden test instance never shows windows
                created.alphaValue = 0
                created.ignoresMouseEvents = true
            }
            created.center()
            created.setFrameAutosaveName("PrivacyReport")
            window = created
        }
        PrivacyReport.shared.prune()
        window?.makeKeyAndOrderFront(nil)
        AppDelegate.activate()
    }

    static var isOpen: Bool { window?.isVisible == true }

    static func close() { window?.close() }

    /// It's this window (⌘W closes it, rather than a tab behind it).
    static func owns(_ other: NSWindow) -> Bool { other === window }

    /// The window, for the debug driver's stand-ins (⌘W while it's in front, VoiceOver's walk).
    static var debugWindow: NSWindow? { window }
}

/// What the report's window is showing (kept while Wink runs).
@MainActor
@Observable
final class PrivacyReportModel {
    enum Showing: String { case websites, trackers }
    var showing: Showing = .websites
    /// The rows opened to show what's in them ("w <site>", "t <tracker>").
    var opened: Set<String> = []
}

struct PrivacyReportView: View {
    @Bindable var model: PrivacyReportModel
    private let report = PrivacyReport.shared
    private let settings = WinkSettings.shared

    var body: some View {
        let summary = report.summary()
        VStack(alignment: .leading, spacing: 0) {
            header(summary)
                .padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 20)
            Divider()
            if summary.visited == 0 {
                empty
            } else {
                lists(summary)
            }
            Divider()
            footer
        }
        .frame(minWidth: 400, minHeight: 360)
    }

    // MARK: The numbers

    private func header(_ summary: PrivacyReport.Summary) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 30))
                    .foregroundStyle(Color(nsColor: Theme.coralNS))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(summary.trackers.count, format: .number)
                        .font(.system(size: 34, weight: .semibold, design: .rounded)).monospacedDigit()
                    Text((summary.trackers.count == 1 ? "tracker or ad server blocked " : "trackers and ad servers blocked ")
                         + (PrivacyReport.keptDays == 1 ? "in the last day" : "in the last \(PrivacyReport.keptDays) days"))
                        .font(.system(size: 12.5)).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            if summary.visited > 0 {
                HStack(alignment: .top, spacing: 28) {
                    stat("\(summary.percent)%", summary.visited == 1 ? "of the website you visited tried to load them"
                                                                       : "of the \(summary.visited) websites you visited tried to load them")
                    if let top = summary.trackers.first {
                        stat(top.tracker, top.sites.count == 1 ? "the most widespread, on 1 website"
                                                               : "the most widespread, on \(top.sites.count) websites")
                    }
                }
            }
        }
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 17, weight: .semibold, design: .rounded)).lineLimit(1).truncationMode(.middle)
            Text(label).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 200, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // MARK: The lists

    private func lists(_ summary: PrivacyReport.Summary) -> some View {
        VStack(spacing: 0) {
            Picker("Show", selection: $model.showing) {
                Text("Websites").tag(PrivacyReportModel.Showing.websites)
                Text("Trackers").tag(PrivacyReportModel.Showing.trackers)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 220)
            .padding(.top, 12).padding(.bottom, 6)
            // (A stack, not a List: every row is there for VoiceOver, opened or not, however far down.)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    switch model.showing {
                    case .websites:
                        if summary.websites.isEmpty { note("No website you visited tried to load trackers.") }
                        ForEach(summary.websites, id: \.site) { row in
                            entry("w " + row.site, row.site, icon: true, count(row.trackers.count, "tracker", "trackers"), row.trackers)
                        }
                    case .trackers:
                        if summary.trackers.isEmpty { note("No trackers were blocked.") }
                        ForEach(summary.trackers, id: \.tracker) { row in
                            entry("t " + row.tracker, row.tracker, icon: false, "on " + count(row.sites.count, "website", "websites"), row.sites)
                        }
                    }
                }
                .padding(.vertical, 6)
            }
        }
    }

    /// A website or a tracker, opened to show the trackers on it or the websites it was on.
    private func entry(_ key: String, _ name: String, icon: Bool, _ detail: String, _ inside: [String]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            DisclosureGroup(isExpanded: opened(key)) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(inside, id: \.self) { name in
                        Text(name).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // (Under the name: past the triangle, and the icon if there is one.)
                .padding(.leading, icon ? 36 : 12).padding(.top, 4).padding(.bottom, 2)
            } label: {
                HStack(spacing: 8) {
                    if icon { SiteIcon(site: name) }
                    Text(name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text(detail).foregroundStyle(.secondary).monospacedDigit()
                }
                .accessibilityElement(children: .combine)
            }
            .padding(.horizontal, 24).padding(.vertical, 7)
            Divider().padding(.leading, 24)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 24).padding(.vertical, 10)
    }

    private func opened(_ key: String) -> Binding<Bool> {
        Binding(get: { model.opened.contains(key) },
                set: { if $0 { model.opened.insert(key) } else { model.opened.remove(key) } })
    }

    private func count(_ number: Int, _ one: String, _ many: String) -> String {
        number == 1 ? "1 \(one)" : "\(number) \(many)"
    }

    private var empty: some View {
        VStack(spacing: 6) {
            Spacer()
            Text("Nothing yet").font(.system(size: 15, weight: .semibold))
            Text("As you browse, Wink lists here the trackers and ad servers it blocked on the websites you visit.")
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).frame(maxWidth: 300)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if settings.blockTrackers {
                Text("Kept on this Mac for \(PrivacyReport.keptDays == 1 ? "a day" : "\(PrivacyReport.keptDays) days"). Private windows aren't in it.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            } else {
                Text("Blocking trackers and ads is off.").font(.system(size: 11)).foregroundStyle(.secondary)
                Button("Turn On") {
                    settings.blockTrackers = true
                    ContentBlockerService.shared.apply()
                }
                .controlSize(.small)
            }
            Spacer()
        }
        .padding(.horizontal, 16).padding(.vertical, 9)
    }
}

/// A website's icon, as its tabs show it (the site's own, or its www's), else a globe.
private struct SiteIcon: View {
    let site: String

    var body: some View {
        Group {
            if let image = FaviconCache.shared.image(for: site) ?? FaviconCache.shared.image(for: "www." + site) {
                Image(nsImage: image).resizable().interpolation(.high)
            } else {
                Image(systemName: "globe").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}
