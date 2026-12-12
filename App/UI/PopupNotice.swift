import SwiftUI

/// In the address bar, only while the page on screen has had a window held
/// back: a window it tried to open by itself, with no click behind it.
struct PopupButton: View {
    let tab: Tab
    let controller: BrowserWindowController
    @State private var showing = false

    var body: some View {
        let summary = PopupBlocking.summary(tab.blockedPopups.count)
        Button { showing.toggle() } label: {
            Image(systemName: "rectangle.on.rectangle.slash")
                .font(.system(size: 11))
                .foregroundStyle(Color.accentColor)
                .frame(width: 20, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            PopupsPopover(tab: tab, controller: controller) { showing = false }
        }
        .help(summary)
        .accessibilityLabel(summary)
    }
}

/// What was held back, each still a click away, and the way to let this site
/// open its windows from now on.
struct PopupsPopover: View {
    let tab: Tab
    let controller: BrowserWindowController
    var close: () -> Void = {}

    var body: some View {
        let site = Site.registrableDomain(tab.popupSite)
        let count = tab.blockedPopups.count
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(PopupBlocking.summary(count)).font(.system(size: 14, weight: .semibold))
                Text("\(site.isEmpty ? "This page" : site) tried to open \(count == 1 ? "a window" : "windows") by itself.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 7) {
                ForEach(tab.blockedPopups, id: \.self) { address in
                    HStack(spacing: 8) {
                        Text(address.isEmpty ? "A blank window" : URLInput.display(address))
                            .font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                            .help(address)
                        Spacer(minLength: 8)
                        if PopupBlocking.canOpen(address) {
                            Button("Open") {
                                close()
                                controller.openBlockedPopup(address, from: tab)
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
            if !site.isEmpty {
                Divider()
                if tab.isPrivate, PopupBlocking.alwaysAllows(tab.popupSite) {
                    // (A switch here couldn't be turned off: a private window changes nothing that is written down.)
                    Text("\(site) may always open pop-ups. That is changed in Settings, under Privacy.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Toggle(isOn: Binding(get: { PopupBlocking.allows(tab.popupSite, isPrivate: tab.isPrivate) },
                                         set: { PopupBlocking.setAllowed($0, for: tab.popupSite, isPrivate: tab.isPrivate) })) {
                        Text(tab.isPrivate ? "Allow pop-ups from \(site) until you quit" : "Always allow pop-ups from \(site)")
                            .font(.system(size: 12))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .toggleStyle(.switch).controlSize(.small)
                }
            }
        }
        .padding(16)
        .frame(width: 320)
    }
}
