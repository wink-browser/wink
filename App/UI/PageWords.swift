import AppKit
import SwiftUI
import Translation
import WinkEngine

/// The Mac's own services for words selected on a page, from the selection's
/// right-click menu, as in Safari: Look Up (the Mac's dictionary panel, over
/// the words) and Translate (the Mac's translation popover, pointing at them).
@MainActor
enum PageWords {
    /// Whether this Mac can show its translation popover (macOS 14.4 and later).
    static var canTranslate: Bool {
        if #available(macOS 14.4, *) { return true }
        return false
    }

    /// Shows the Look Up panel over the selected words. (A hidden test copy
    /// shows no panel: its driver writes down what would have been shown.)
    static var lookUp: (WinkWebView, WinkContextMenuInfo) -> Void = { view, info in
        view.lookUpSelection(info.selectionText, at: info.location)
    }

    /// Whether the translation popover shows. (A hidden test copy shows none:
    /// the window's state says what it would have shown.)
    static var showsTranslation = true
}

/// Where the Mac's translation popover points: at the words right-clicked on
/// the page (the window's `translation`). It covers the page, draws nothing
/// and takes no clicks; closing the popover forgets the words. It also asks
/// the Mac for languages Translate Page needs (the window's `languageDownload`).
struct TranslationAnchorView: View {
    let state: BrowserWindowState

    var body: some View {
        let request = state.translation
        let point = request?.point ?? .zero
        let shown = Binding(get: { PageWords.showsTranslation && state.translation != nil },
                            set: { if !$0 { state.translation = nil } })
        if #available(macOS 14.4, *) {
            let popover = Color.clear.translationPresentation(
                isPresented: shown, text: request?.text ?? "",
                attachmentAnchor: .rect(.rect(CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4))))
            if #available(macOS 26.4, *) {
                popover.translationTask(state.languageDownload.map {
                    TranslationSession.Configuration(source: Locale.Language(identifier: $0.source),
                                                     target: Locale.Language(identifier: $0.target))
                }) { session in
                    // The Mac's own question: download the languages, or not.
                    let downloaded = (try? await session.prepareTranslation()) != nil
                    PageTranslator.finishDownload(in: state, downloaded: downloaded)
                }
            } else {
                popover
            }
        } else {
            Color.clear
        }
    }
}
