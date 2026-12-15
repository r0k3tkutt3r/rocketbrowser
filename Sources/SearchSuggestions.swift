import Cocoa

/// Borderless panel under the address bar. It never becomes key, so typing keeps
/// flowing into the URL field while the list updates underneath.
final class SuggestionsDropdown {

    var onAccept: ((AddressSuggestion) -> Void)?

    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 0),
                                styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: true)
    private let stack = NSStackView()
    private var rows: [SuggestionRow] = []
    private(set) var suggestions: [AddressSuggestion] = []
    private(set) var selectedIndex: Int?
    private weak var anchor: NSView?

    private static let rowHeight: CGFloat = 28
    private static let inset: CGFloat = 4

    var isVisible: Bool { panel.isVisible }

    init() {
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = true

        let background = NSVisualEffectView()
        background.material = .menu
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 10
        background.layer?.masksToBounds = true

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.edgeInsets = NSEdgeInsets(top: Self.inset, left: Self.inset,
                                        bottom: Self.inset, right: Self.inset)
        stack.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: background.topAnchor),
            stack.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor),
        ])
        panel.contentView = background
    }

    func show(_ suggestions: [AddressSuggestion], below field: NSView) {
        guard !suggestions.isEmpty, let window = field.window else {
            hide()
            return
        }
        self.suggestions = suggestions
        self.anchor = field
        if let selectedIndex, selectedIndex >= suggestions.count { self.selectedIndex = nil }

        // Reuse row views: this runs on every keystroke and on every batch of
        // completions, so rebuilding the view tree each time showed up as a stutter.
        while rows.count < suggestions.count {
            let row = SuggestionRow { [weak self] index in
                self?.accept(at: index)
            }
            row.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -2 * Self.inset).isActive = true
            row.heightAnchor.constraint(equalToConstant: Self.rowHeight).isActive = true
            rows.append(row)
        }
        while rows.count > suggestions.count {
            rows.removeLast().removeFromSuperview()
        }
        for (index, suggestion) in suggestions.enumerated() {
            rows[index].update(with: suggestion, index: index)
        }
        highlightSelection()

        let fieldFrame = field.convert(field.bounds, to: nil)
        let origin = window.convertPoint(toScreen: NSPoint(x: fieldFrame.minX, y: fieldFrame.minY))
        let height = CGFloat(suggestions.count) * Self.rowHeight + 2 * Self.inset
        panel.setFrame(NSRect(x: origin.x, y: origin.y - height - 4,
                              width: fieldFrame.width, height: height), display: true)
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    func hide() {
        selectedIndex = nil
        suggestions = []
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    /// Returns the newly selected suggestion so the caller can preview it in the field.
    @discardableResult
    func moveSelection(by delta: Int) -> AddressSuggestion? {
        guard !suggestions.isEmpty else { return nil }
        let next: Int
        switch selectedIndex {
        case nil: next = delta > 0 ? 0 : suggestions.count - 1
        case let current?: next = current + delta
        }
        selectedIndex = next < 0 || next >= suggestions.count ? nil : next
        highlightSelection()
        return selectedIndex.map { suggestions[$0] }
    }

    var selectedSuggestion: AddressSuggestion? {
        selectedIndex.map { suggestions[$0] }
    }

    private func highlightSelection() {
        for (index, row) in rows.enumerated() {
            row.isHighlighted = index == selectedIndex
        }
    }

    private func accept(at index: Int) {
        guard index < suggestions.count else { return }
        let suggestion = suggestions[index]
        hide()
        onAccept?(suggestion)
    }
}

/// A single suggestion row; highlights on hover and on keyboard selection.
final class SuggestionRow: NSView {

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let onClick: (Int) -> Void
    private var index = 0
    private var symbolName: String?
    private static let symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)

    var isHighlighted = false {
        didSet {
            layer?.backgroundColor = isHighlighted
                ? NSColor.selectedContentBackgroundColor.cgColor : NSColor.clear.cgColor
            let onAccent = NSColor.alternateSelectedControlTextColor
            titleLabel.textColor = isHighlighted ? onAccent : .labelColor
            subtitleLabel.textColor = isHighlighted ? onAccent.withAlphaComponent(0.8) : .secondaryLabelColor
            iconView.contentTintColor = isHighlighted ? onAccent : .secondaryLabelColor
        }
    }

    init(onClick: @escaping (Int) -> Void) {
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
        // The panel's radius (10) minus its inset (4).
        layer?.cornerRadius = 6

        iconView.contentTintColor = .secondaryLabelColor
        titleLabel.font = .systemFont(ofSize: 13)
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail

        for view in [iconView, titleLabel, subtitleLabel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        titleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 8),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            subtitleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        let tracking = NSTrackingArea(rect: .zero,
                                      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self)
        addTrackingArea(tracking)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Swaps in new content without rebuilding the view or its constraints.
    func update(with suggestion: AddressSuggestion, index: Int) {
        self.index = index
        if symbolName != suggestion.symbolName {
            symbolName = suggestion.symbolName
            iconView.image = NSImage(systemSymbolName: suggestion.symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(Self.symbolConfiguration)
        }
        if titleLabel.stringValue != suggestion.title { titleLabel.stringValue = suggestion.title }
        let subtitle = suggestion.subtitle ?? ""
        if subtitleLabel.stringValue != subtitle { subtitleLabel.stringValue = subtitle }
    }

    override func mouseEntered(with event: NSEvent) { isHighlighted = true }
    override func mouseExited(with event: NSEvent) { isHighlighted = false }
    override func mouseDown(with event: NSEvent) { onClick(index) }
}
