import AppKit
import WinkEngine

/// One row in the command bar.
struct CommandSuggestion {
    /// (`suggestion`: a search the search engine suggested for what was typed; `answer`: a sum or a
    /// conversion worked out on this Mac, Answers, its value what choosing it copies.)
    enum Kind { case url, search, suggestion, history, bookmark, readingList, tab, ask, answer }
    let kind: Kind
    let title: String
    let subtitle: String
    let value: String
    let hint: String
    var tab: Tab?
    /// The address is what was typed with "https://" put in front by Wink (URLInput.Resolved).
    var schemeAssumed = false
    /// The row's symbol, in place of its kind's (an answer's: a calculation's or a conversion's).
    var symbol: String?
}

/// Spotlight-style command bar: address, search, open tabs, bookmarks,
/// history, and "Ask Winky" in one place. AppKit for exact keyboard handling.
@MainActor
final class CommandBarController: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    static let shared = CommandBarController()

    enum Mode { case newTab, navigate }

    private var panel: CommandBarPanel?
    private let field = NSTextField()
    private let rowsStack = NSStackView()
    private let effect = NSVisualEffectView()
    private weak var target: BrowserWindowController?
    private var mode: Mode = .newTab
    private var suggestions: [CommandSuggestion] = []
    private var selectedIndex = 0
    private var rowViews: [SuggestionRowView] = []
    /// The search engine's suggestions (Settings › Privacy › Search suggestions while typing).
    private let asker = SuggestionAsker()

    private let fieldHeight: CGFloat = 54
    private let rowHeight: CGFloat = 40
    private let maxRows = 8

    var isVisible: Bool { panel?.isVisible == true }

    func show(for controller: BrowserWindowController, mode: Mode) {
        controller.addressEditor.end(focusPage: false)
        target = controller
        self.mode = mode
        let panel = self.panel ?? makePanel()
        self.panel = panel
        let firm = DisplayOptions.shared.increaseContrast
        effect.layer?.borderWidth = firm ? 1 : 0.5
        effect.layer?.borderColor = (firm ? NSColor.labelColor.withAlphaComponent(0.6) : NSColor.separatorColor).cgColor
        if mode == .navigate, let url = controller.state.activeTab?.url, !url.isEmpty {
            field.stringValue = url
        } else {
            field.stringValue = ""
        }
        field.placeholderString = mode == .newTab ? "Search, enter an address, or ask Wink…" : "Search or enter address"
        recompute()

        if let window = controller.window {
            if panel.parent !== window {
                panel.parent?.removeChildWindow(panel)
                window.addChildWindow(panel, ordered: .above)
            }
            position(panel, in: window)
        }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    /// Development hook (DebugDriver): set the query as if typed.
    func debugSetQuery(_ text: String) {
        field.stringValue = text
        recompute()
    }

    /// Development hook (DebugDriver): choose a row, as Return on it would.
    func debugChoose(_ index: Int) {
        execute(index)
    }

    /// Development (DebugDriver): what the command bar shows.
    var debugSummary: String {
        let rows = isVisible ? suggestions.prefix(maxRows).map { "\($0.kind):\($0.title)" } : []
        return "commandbar visible=\(isVisible) text=\(field.stringValue) selected=\(selectedIndex) rows=\(rows)"
    }

    func hide() {
        asker.cancel()
        guard let panel, panel.isVisible else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        // Only refocus the page if Wink is still the active app.
        if NSApp.isActive, let target, target.window?.isVisible == true {
            target.window?.makeKeyAndOrderFront(nil)
            target.state.activeTab?.contentView?.focusContent()
        }
    }

    private func makePanel() -> CommandBarPanel {
        let panel = CommandBarPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: fieldHeight),
                                    styleMask: [.borderless, .fullSizeContentView], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.isMovable = false

        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 16
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.5
        effect.layer?.borderColor = NSColor.separatorColor.cgColor
        panel.contentView = effect

        let icon = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)!)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        icon.contentTintColor = .tertiaryLabelColor
        icon.frame = NSRect(x: 18, y: 0, width: 22, height: fieldHeight)
        icon.autoresizingMask = [.minYMargin]
        icon.identifier = NSUserInterfaceItemIdentifier("icon")
        effect.addSubview(icon)

        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 19)
        field.delegate = self
        field.cell?.usesSingleLineMode = true
        field.cell?.lineBreakMode = .byTruncatingTail
        effect.addSubview(field)

        rowsStack.orientation = .vertical
        rowsStack.spacing = 0
        rowsStack.alignment = .leading
        effect.addSubview(rowsStack)
        return panel
    }

    private func position(_ panel: NSPanel, in window: NSWindow) {
        let width = min(660, window.frame.width - 80)
        let rows = min(suggestions.count, maxRows)
        let height = fieldHeight + (rows > 0 ? CGFloat(rows) * rowHeight + 14 : 0)
        let top = window.frame.maxY - window.frame.height * 0.16
        panel.setFrame(NSRect(x: window.frame.midX - width / 2, y: top - height, width: width, height: height), display: true)
        layoutContent(width: width, height: height)
    }

    private func layoutContent(width: CGFloat, height: CGFloat) {
        field.frame = NSRect(x: 48, y: height - fieldHeight + (fieldHeight - 26) / 2, width: width - 66, height: 26)
        if let icon = effect.subviews.first(where: { $0.identifier?.rawValue == "icon" }) {
            icon.frame = NSRect(x: 18, y: height - fieldHeight, width: 22, height: fieldHeight)
        }
        let rows = min(suggestions.count, maxRows)
        rowsStack.frame = NSRect(x: 8, y: 6, width: width - 16, height: CGFloat(rows) * rowHeight)
    }

    // MARK: - Suggestions

    private func recompute() {
        let text = field.stringValue
        let known = asker.suggestions(for: text, isPrivate: target?.state.isPrivate ?? false) { [weak self] found in
            self?.engineAnswered(found, for: text)
        }
        suggestions = Suggestions.adding(known, to: buildSuggestions(for: text), for: text, maxRows: maxRows)
        selectedIndex = 0
        rebuildRows()
        if let panel, let window = target?.window { position(panel, in: window) }
    }

    /// The engine's suggestions came for what was typed: shown with the rest,
    /// the chosen row still chosen.
    private func engineAnswered(_ found: [String], for text: String) {
        guard isVisible, field.stringValue == text else { return }
        let chosen = suggestions.indices.contains(selectedIndex) ? suggestions[selectedIndex].value : nil
        suggestions = Suggestions.adding(found, to: suggestions, for: text, maxRows: maxRows)
        selectedIndex = chosen.flatMap { value in suggestions.firstIndex { $0.value == value } } ?? 0
        rebuildRows()
        if let panel, let window = target?.window { position(panel, in: window) }
    }

    private func buildSuggestions(for raw: String) -> [CommandSuggestion] {
        Suggestions.build(for: raw, state: target?.state, maxRows: maxRows, autocomplete: .firstMatch).rows
    }

    private func rebuildRows() {
        rowViews.forEach { $0.removeFromSuperview() }
        rowViews = suggestions.prefix(maxRows).enumerated().map { index, suggestion in
            let row = SuggestionRowView(suggestion: suggestion)
            row.onClick = { [weak self] in self?.execute(index) }
            row.onHover = { [weak self] in self?.select(index) }
            row.isSelected = index == selectedIndex
            return row
        }
        for row in rowViews {
            rowsStack.addArrangedSubview(row)
            row.translatesAutoresizingMaskIntoConstraints = false
            row.heightAnchor.constraint(equalToConstant: rowHeight).isActive = true
            row.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
        }
    }

    private func select(_ index: Int) {
        guard !rowViews.isEmpty else { return }
        selectedIndex = (index + rowViews.count) % rowViews.count
        for (i, row) in rowViews.enumerated() { row.isSelected = i == selectedIndex }
    }

    private func execute(_ index: Int, forceAsk: Bool = false) {
        guard let target else { hide(); return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let newTab = mode == .newTab
        if forceAsk {
            hide()
            if !text.isEmpty { target.askWinky(text) }
            return
        }
        guard suggestions.indices.contains(index) else {
            hide()
            if !text.isEmpty { target.open(text, inNewTab: newTab) }
            return
        }
        let suggestion = suggestions[index]
        hide()
        Suggestions.perform(suggestion, on: target, inNewTab: newTab)
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        recompute()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)): select(selectedIndex - 1); return true
        case #selector(NSResponder.moveDown(_:)): select(selectedIndex + 1); return true
        case #selector(NSResponder.insertNewline(_:)):
            execute(selectedIndex, forceAsk: NSEvent.modifierFlags.contains(.command))
            return true
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            execute(selectedIndex, forceAsk: true)
            return true
        case #selector(NSResponder.cancelOperation(_:)): hide(); return true
        case #selector(NSResponder.insertTab(_:)):
            if suggestions.indices.contains(selectedIndex), [.history, .bookmark].contains(suggestions[selectedIndex].kind) {
                field.stringValue = suggestions[selectedIndex].value
                recompute()
            } else if suggestions.indices.contains(selectedIndex), suggestions[selectedIndex].kind == .suggestion {
                // A suggested search to go on typing from.
                field.stringValue = suggestions[selectedIndex].title
                field.currentEditor()?.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
                recompute()
            }
            return true
        default: return false
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        hide()
    }
}

final class CommandBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // ⌘↩ asks the agent; let the field editor see it as a newline.
        if event.modifierFlags.contains(.command), event.keyCode == 36 {
            if let editor = firstResponder as? NSTextView {
                editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class SuggestionRowView: NSView {
    var onClick: (() -> Void)?
    /// The pointer moved onto the row (it selects, as in a menu).
    var onHover: (() -> Void)?
    var isSelected = false { didSet { needsDisplay = true; updateColors() } }

    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let hint = NSTextField(labelWithString: "")
    private let isAsk: Bool

    init(suggestion: CommandSuggestion) {
        isAsk = suggestion.kind == .ask
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous

        let symbol: String
        switch suggestion.kind {
        case .url: symbol = "globe"
        case .search, .suggestion: symbol = "magnifyingglass"
        case .history: symbol = "clock"
        case .bookmark: symbol = "bookmark"
        case .readingList: symbol = "eyeglasses"
        case .tab: symbol = "square.on.square"
        case .ask: symbol = "sparkle"
        case .answer: symbol = suggestion.symbol ?? "equal"
        }
        if suggestion.kind == .ask, let eye = Brand.eyeImage {
            icon.image = eye
        } else if suggestion.kind == .tab, let favicon = suggestion.tab?.favicon {
            icon.image = favicon
        } else if [.history, .bookmark, .readingList, .url].contains(suggestion.kind),
                  let favicon = FaviconCache.shared.image(for: Site.host(of: suggestion.value)) {
            icon.image = favicon
        } else {
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        }
        icon.imageScaling = .scaleProportionallyUpOrDown
        title.stringValue = suggestion.kind == .ask ? "Ask Winky: \(suggestion.title)" : suggestion.title
        title.font = .systemFont(ofSize: 13.5, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        subtitle.stringValue = suggestion.kind == .ask ? "" : suggestion.subtitle
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.lineBreakMode = .byTruncatingMiddle
        hint.stringValue = suggestion.hint
        hint.font = .systemFont(ofSize: 11, weight: .medium)
        hint.alignment = .right
        for view in [icon, title, subtitle, hint] { addSubview(view) }
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let h = bounds.height
        icon.frame = NSRect(x: 12, y: (h - 18) / 2, width: 18, height: 18)
        let hintWidth: CGFloat = 110
        hint.frame = NSRect(x: bounds.width - hintWidth - 12, y: (h - 16) / 2, width: hintWidth, height: 16)
        let textX: CGFloat = 40
        let available = hint.frame.minX - textX - 8
        let titleWidth = min(title.intrinsicContentSize.width + 4, available * (subtitle.stringValue.isEmpty ? 1 : 0.6))
        title.frame = NSRect(x: textX, y: (h - 18) / 2, width: titleWidth, height: 18)
        subtitle.frame = NSRect(x: title.frame.maxX + 8, y: (h - 16) / 2, width: max(0, available - titleWidth - 8), height: 16)
    }

    // The chosen row is a quiet tint with an accent icon, like a selected tab,
    // rather than a slab of colour.
    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let firm = DisplayOptions.shared.increaseContrast
            layer?.backgroundColor = isSelected ? NSColor.labelColor.withAlphaComponent(firm ? 0.2 : 0.1).cgColor : NSColor.clear.cgColor
            layer?.borderWidth = isSelected && firm ? 1 : 0
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.6).cgColor
        }
        title.textColor = .labelColor
        subtitle.textColor = .secondaryLabelColor
        hint.textColor = isSelected ? .secondaryLabelColor : .tertiaryLabelColor
        icon.contentTintColor = isAsk ? Theme.agentNSColor : (isSelected ? .controlAccentColor : .secondaryLabelColor)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    // The address bar's suggestions sit in a window that never becomes key.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        onHover?()
    }
}
