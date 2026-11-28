import AppKit

/// Compact tab strip: provider dot + title per conversation, close on hover, drag to reorder, "+" menu on the right.
final class TabStripView: NSView {
    struct Item { let title: String; let color: NSColor; let loaded: Bool }

    var items: [Item] = [] { didSet { rebuild() } }
    var selected: Int = 0 { didSet { updateSelection() } }
    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    var onMove: ((Int, Int) -> Void)?
    var onPlus: ((NSView) -> Void)?
    var onPin: (() -> Void)?
    var pinned = false { didSet { pinButton.contentTintColor = pinned ? .controlAccentColor : .secondaryLabelColor
        pinButton.image = NSImage(systemSymbolName: pinned ? "pin.fill" : "pin", accessibilityDescription: "Pin") } }

    var onWindowDrag: (() -> Void)?
    private let dragHandle = WindowDragHandle()
    private var tabViews: [TabItemView] = []
    private let plusButton = NSButton()
    private let pinButton = NSButton()
    static let height: CGFloat = 30

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for (b, sym, tip) in [(plusButton, "plus", "New chat / open URL (⌘T, ⌘L)"),
                              (pinButton, "pin", "Keep open when focus moves to another app")] {
            b.bezelStyle = .regularSquare
            b.isBordered = false
            b.image = NSImage(systemSymbolName: sym, accessibilityDescription: tip)
            b.imageScaling = .scaleProportionallyDown
            b.contentTintColor = .secondaryLabelColor
            b.toolTip = tip
            b.target = self
            addSubview(b)
        }
        addSubview(dragHandle)
        dragHandle.onDrag = { [weak self] in self?.onWindowDrag?() }
        plusButton.action = #selector(plusClicked)
        pinButton.action = #selector(pinClicked)
        plusButton.setAccessibilityLabel("New tab")
        pinButton.setAccessibilityLabel("Pin window")
    }

    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        onWindowDrag?()
        window?.performDrag(with: event)
    }

    @objc private func plusClicked() { onPlus?(plusButton) }
    @objc private func pinClicked() { onPin?() }

    private func rebuild() {
        tabViews.forEach { $0.removeFromSuperview() }
        tabViews = items.enumerated().map { i, item in
            let v = TabItemView(item: item)
            v.index = i
            v.strip = self
            addSubview(v)
            return v
        }
        updateSelection()
        addSubview(dragHandle, positioned: .above, relativeTo: nil)
        needsLayout = true
    }

    private func updateSelection() {
        for (i, v) in tabViews.enumerated() { v.isSelected = (i == selected) }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let buttonW: CGFloat = 26
        pinButton.frame = NSRect(x: bounds.maxX - buttonW - 6, y: 2, width: buttonW, height: h - 4)
        let available = bounds.width - 8 - (buttonW * 3 + 14)
        let count = CGFloat(max(tabViews.count, 1))
        let w = min(200, max(56, (available - (count - 1) * 4) / count))
        var x: CGFloat = 8
        for v in tabViews {
            v.frame = NSRect(x: x, y: 4, width: w, height: h - 7)
            x += w + 4
        }
        plusButton.frame = NSRect(x: min(x, bounds.maxX - buttonW * 3 - 12), y: 2, width: buttonW, height: h - 4)
        dragHandle.frame = NSRect(x: bounds.maxX - buttonW * 2 - 9, y: 0, width: buttonW, height: h)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.25).setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }

    // Drag-to-reorder support, called by TabItemView.
    fileprivate var draggingIndex: Int?

    fileprivate func dragTab(toX x: CGFloat) {
        guard let from = draggingIndex, tabViews.count > 1 else { return }
        let w = tabViews[0].frame.width + 4
        let to = max(0, min(tabViews.count - 1, Int((x - 8) / w)))
        if to != from { draggingIndex = to; onMove?(from, to) }
    }
}

final class WindowDragHandle: NSView {
    var onDrag: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        toolTip = "Drag to move window"
        let grip = NSImageView(image: NSImage(systemSymbolName: "line.3.horizontal",
                                             accessibilityDescription: "Move window") ?? NSImage())
        grip.contentTintColor = .secondaryLabelColor
        grip.frame = NSRect(x: 6, y: 8, width: 14, height: 14)
        addSubview(grip)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func mouseDown(with event: NSEvent) {
        onDrag?()
        window?.performDrag(with: event)
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
}

final class TabItemView: NSView {
    var index = 0
    weak var strip: TabStripView?
    var isSelected = false { didSet { refresh() } }
    private var hovering = false { didSet { refresh() } }
    private let label = NSTextField(labelWithString: "")
    private let dot = NSView()
    private let closeButton = NSButton()
    private var dragStart: NSPoint?
    private var dragged = false

    init(item: TabStripView.Item) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        label.stringValue = item.title
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        label.alphaValue = item.loaded ? 1 : 0.75
        dot.wantsLayer = true
        dot.layer?.backgroundColor = item.color.cgColor
        dot.layer?.cornerRadius = 3.5
        closeButton.isBordered = false
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close tab")
        closeButton.imageScaling = .scaleProportionallyDown
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        closeButton.setAccessibilityLabel("Close \(item.title)")
        [dot, label, closeButton].forEach(addSubview)
        toolTip = item.title
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(item.title)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func layout() {
        super.layout()
        let h = bounds.height
        dot.frame = NSRect(x: 8, y: (h - 7) / 2, width: 7, height: 7)
        closeButton.frame = NSRect(x: bounds.width - 20, y: (h - 14) / 2, width: 14, height: 14)
        let labelH: CGFloat = 16
        label.frame = NSRect(x: 20, y: (h - labelH) / 2, width: bounds.width - 20 - 22, height: labelH)
    }

    private func refresh() {
        let bg: NSColor = isSelected ? NSColor.white.withAlphaComponent(0.14)
            : hovering ? NSColor.white.withAlphaComponent(0.07) : .clear
        layer?.backgroundColor = bg.cgColor
        label.textColor = isSelected ? .labelColor : .secondaryLabelColor
        closeButton.isHidden = !(isSelected || hovering)
        setAccessibilityValue(isSelected)
    }

    @objc private func closeClicked() { strip?.onClose?(index) }

    override func mouseDown(with event: NSEvent) {
        dragStart = convert(event.locationInWindow, from: nil)
        dragged = false
        strip?.draggingIndex = index
        strip?.onSelect?(index)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart, let strip else { return }
        let p = convert(event.locationInWindow, from: nil)
        if !dragged && abs(p.x - start.x) < 6 { return }
        dragged = true
        strip.dragTab(toX: strip.convert(event.locationInWindow, from: nil).x)
    }

    override func mouseUp(with event: NSEvent) { dragStart = nil; strip?.draggingIndex = nil }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 { strip?.onClose?(index) } // middle-click closes
    }
}
