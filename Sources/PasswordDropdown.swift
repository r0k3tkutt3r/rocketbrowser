import Cocoa

enum PasswordDropdownItem {
    case account(PasswordEntry, showsHost: Bool)
    case passkey(PasskeyEntry)
    case strongPassword
    case manage
    case caption(String)

    var isSelectable: Bool {
        if case .caption = self { return false }
        return true
    }
}

final class PasswordDropdownRow: NSView {

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let onClick: (Int) -> Void
    private var index = 0
    private var selectable = true

    var isHighlighted = false {
        didSet {
            let lit = isHighlighted && selectable
            layer?.backgroundColor = lit ? NSColor.selectedContentBackgroundColor.cgColor : NSColor.clear.cgColor
            let onAccent = NSColor.alternateSelectedControlTextColor
            titleLabel.textColor = lit ? onAccent : (selectable ? .labelColor : .secondaryLabelColor)
            subtitleLabel.textColor = lit ? onAccent.withAlphaComponent(0.8) : .secondaryLabelColor
            iconView.contentTintColor = lit ? onAccent : .secondaryLabelColor
        }
    }

    init(onClick: @escaping (Int) -> Void) {
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
        // Panel radius 10 minus the 4pt inset the rows sit in.
        layer?.cornerRadius = 6
        iconView.contentTintColor = .secondaryLabelColor
        iconView.imageScaling = .scaleProportionallyDown
        iconView.symbolConfiguration = .init(pointSize: 13, weight: .regular)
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
            iconView.heightAnchor.constraint(equalToConstant: 16),
            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 8),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            subtitleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(with item: PasswordDropdownItem, index: Int) {
        self.index = index
        selectable = item.isSelectable
        let symbol: String
        let title: String
        var subtitle = ""
        switch item {
        case .account(let entry, let showsHost):
            symbol = "person.crop.circle"
            title = entry.username.isEmpty ? "(no username)" : entry.username
            subtitle = showsHost ? SiteMatcher.displayHost(entry.host) : ""
        case .passkey(let passkey):
            symbol = "person.badge.key"
            title = PasskeyController.label(passkey)
            subtitle = "Passkey"
        case .strongPassword:
            symbol = "wand.and.stars"
            title = "Use Strong Password"
            subtitle = "Rocket will offer to save it"
        case .manage:
            symbol = "key.fill"
            title = "Manage Passwords…"
        case .caption(let text):
            symbol = "exclamationmark.triangle"
            title = text
        }
        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        titleLabel.stringValue = title
        subtitleLabel.stringValue = subtitle
        isHighlighted = false
    }

    override func mouseEntered(with event: NSEvent) { if selectable { isHighlighted = true } }
    override func mouseExited(with event: NSEvent) { isHighlighted = false }
    override func mouseDown(with event: NSEvent) { if selectable { onClick(index) } }
}

/// The account list under a login field. A child panel of the browser window, so the
/// page never sees it and clicking a row never takes focus away from the field.
final class PasswordDropdown {

    var onAccept: ((PasswordDropdownItem) -> Void)?
    var onSelectionChanged: (() -> Void)?

    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 0),
                                styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: true)
    private static let rowHeight: CGFloat = 32
    private let stack = NSStackView()
    private var rows: [PasswordDropdownRow] = []
    private(set) var items: [PasswordDropdownItem] = []
    private(set) var selectedIndex: Int?
    /// The last anchor used, so a re-show without a fresh measurement keeps its place.
    private(set) var lastAnchor: NSRect = .zero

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
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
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

    /// Where the panel goes for a given anchor, kept inside `visible` (a screen's
    /// visible frame). Pure so the placement rules are testable without a screen:
    /// below the field normally, flipped above it when the field sits near the bottom,
    /// and never past a left or right edge. A panel that hangs off the display is
    /// unusable, so clamping is not cosmetic.
    static func frame(width: CGFloat, height: CGFloat,
                      below anchor: NSRect, within visible: NSRect) -> NSRect {
        let margin: CGFloat = 4
        let x = min(max(anchor.minX, visible.minX + margin), max(visible.maxX - width - margin, visible.minX + margin))
        let below = anchor.minY - height - 4
        let above = anchor.maxY + 4
        var y = below
        if below < visible.minY + margin {
            // No room underneath: put it over the field instead.
            y = (above + height <= visible.maxY - margin) ? above : visible.minY + margin
        }
        // Final clamp, because neither candidate is safe on its own: an anchor that is
        // itself off the screen (a field scrolled past the edge, a stale rectangle)
        // makes "below" and "above" both land outside it.
        let lowest = visible.minY + margin
        let highest = max(visible.maxY - height - margin, lowest)
        y = min(max(y, lowest), highest)
        return NSRect(x: x, y: y, width: width, height: height)
    }

    /// `anchor` is a screen rectangle (the field, or the toolbar key button).
    func show(_ items: [PasswordDropdownItem], below anchor: NSRect, in window: NSWindow) {
        guard !items.isEmpty else { hide(); return }
        self.items = items
        selectedIndex = nil
        while rows.count < items.count {
            let row = PasswordDropdownRow { [weak self] index in self?.accept(at: index) }
            row.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -8).isActive = true
            row.heightAnchor.constraint(equalToConstant: Self.rowHeight).isActive = true
            rows.append(row)
        }
        while rows.count > items.count { rows.removeLast().removeFromSuperview() }
        for (index, item) in items.enumerated() { rows[index].update(with: item, index: index) }

        let width = min(max(anchor.width, 280), 440)
        let height = CGFloat(items.count) * Self.rowHeight + 8
        lastAnchor = anchor
        panel.setFrame(Self.frame(width: width, height: height, below: anchor,
                                  within: Self.visibleFrame(for: anchor, window: window)),
                       display: true)
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    /// Follows the field as the page scrolls, under the same clamping as `show`.
    func move(to anchor: NSRect) {
        guard isVisible else { return }
        lastAnchor = anchor
        let visible = Self.visibleFrame(for: anchor, window: panel.parent)
        panel.setFrame(Self.frame(width: panel.frame.width, height: panel.frame.height,
                                  below: anchor, within: visible),
                       display: true)
    }

    /// The visible area of whichever screen the anchor actually sits on — not simply
    /// the main screen, which would be wrong the moment the window is on a second
    /// display.
    private static func visibleFrame(for anchor: NSRect, window: NSWindow?) -> NSRect {
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) }
            ?? window?.screen
            ?? NSScreen.main
        return screen?.visibleFrame ?? anchor
    }

    func hide() {
        selectedIndex = nil
        items = []
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    func moveSelection(by delta: Int) {
        let selectable = items.indices.filter { items[$0].isSelectable }
        guard !selectable.isEmpty else { return }
        let next: Int?
        if let current = selectedIndex, let position = selectable.firstIndex(of: current) {
            let candidate = position + delta
            next = candidate < 0 || candidate >= selectable.count ? nil : selectable[candidate]
        } else {
            next = delta > 0 ? selectable.first : selectable.last
        }
        selectedIndex = next
        for (index, row) in rows.enumerated() { row.isHighlighted = index == next }
        onSelectionChanged?()
    }

    func acceptSelection() {
        guard let selectedIndex else { return }
        accept(at: selectedIndex)
    }

    private func accept(at index: Int) {
        guard index < items.count, items[index].isSelectable else { return }
        onAccept?(items[index])
    }
}
