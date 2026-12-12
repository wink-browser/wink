import AppKit
import WinkEngine

/// The Mac's Share picker (AirDrop, Messages, Mail, Notes…) for a page, a
/// link or a picture: from File › Share… and from the page's right-click
/// menus, as in Safari.
@MainActor
enum Sharing {
    /// Shows the picker for `items`, pointing at `rect` in `view`; `subject`
    /// is what Mail puts in its subject line. (A hidden test copy shows none:
    /// its driver writes down what would have been shared, and from where.)
    static var present: (_ items: [Any], _ subject: String?, _ view: NSView, _ rect: NSRect) -> Void = { items, subject, view, rect in
        let picker = NSSharingServicePicker(items: items)
        let chooser = Chooser(subject: subject)
        picker.delegate = chooser
        Chooser.current = chooser  // (the picker holds its delegate weakly)
        // Below what it points at, as a menu would be.
        picker.show(relativeTo: rect, of: view, preferredEdge: view.isFlipped ? .maxY : .minY)
    }

    /// A web page's address: the kind the picker can pass on.
    static func webAddress(_ text: String) -> URL? {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    /// Puts the page's title in Mail's subject line.
    @MainActor
    private final class Chooser: NSObject, @MainActor NSSharingServicePickerDelegate {
        static var current: Chooser?
        let subject: String?

        init(subject: String?) {
            self.subject = subject
        }

        func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
            if let subject, !subject.isEmpty { service?.subject = subject }
            Self.current = nil
        }
    }
}
