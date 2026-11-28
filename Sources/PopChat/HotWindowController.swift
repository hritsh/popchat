import AppKit
import WebKit
import Carbon.HIToolbox

/// A non-activating panel (like Spotlight/Raycast): it takes keyboard focus without activating PopChat,
/// so the app you were in stays "active" and gets focus back the moment the panel hides.
final class HotWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Owns the drop-down window, the tabs, and every shortcut.
final class HotWindowController: NSObject, ChatTabHost, NSWindowDelegate {
    let window: HotWindow
    private let root = NSView()
    private let strip = TabStripView(frame: .zero)
    private let container = NSView()
    private let emptyView = EmptyStateView()
    private(set) var tabs: [ChatTab] = []
    private(set) var selected = 0
    private var lastUsed: [UUID: Date] = [:]
    private var previousApp: NSRunningApplication?
    private var pinned = false
    private var wasDragged = false
    private var keyMonitor: Any?
    private var toggleHotKey: UInt32?
    private var quickHotKey: UInt32?
    private(set) var quick: QuickChatController!
    private var providerHotKeys: [UInt32] = []
    private var memorySaver: MemorySaver?
    private(set) var hotkeyRegistered = false
    var onStateChange: (() -> Void)?

    var isShown: Bool { window.isVisible }
    var hostWindow: NSWindow? { window }
    var currentTab: ChatTab? { tabs.indices.contains(selected) ? tabs[selected] : nil }

    override init() {
        window = HotWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                           styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        super.init()
        buildWindow()
        ContentBlocker.load()
        restoreTabs()
        memorySaver = MemorySaver(controller: self)
        quick = QuickChatController(main: self)
        registerHotKeys()
        installKeyMonitor()
        TestHooks.install(self)
        NotificationCenter.default.addObserver(self, selector: #selector(appResignedActive),
                                               name: NSApplication.didResignActiveNotification, object: nil)
    }

    // MARK: Window

    private func buildWindow() {
        window.isReleasedWhenClosed = false
        window.isFloatingPanel = true
        window.isMovable = true
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.minSize = NSSize(width: 480, height: 320)
        window.delegate = self
        window.appearance = NSAppearance(named: .darkAqua)
        window.title = "PopChat"
        window.setAccessibilityTitle("PopChat")

        root.wantsLayer = true
        root.layer?.cornerRadius = 10
        root.layer?.masksToBounds = true
        root.layer?.backgroundColor = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1).cgColor
        root.layer?.borderWidth = 0.5
        root.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        window.contentView = root

        strip.autoresizingMask = [.width, .minYMargin]
        container.autoresizingMask = [.width, .height]
        emptyView.autoresizingMask = [.width, .height]
        root.addSubview(container)
        root.addSubview(emptyView)
        root.addSubview(strip)
        for edge in [ResizeHandle.Edge.bottom, .left, .right, .bottomLeft, .bottomRight] {
            let h = ResizeHandle(edge: edge, controller: self)
            root.addSubview(h)
        }
        layoutRoot()

        strip.onWindowDrag = { [weak self] in self?.wasDragged = true }
        strip.onSelect = { [weak self] in self?.select($0) }
        strip.onClose = { [weak self] in self?.closeTab(at: $0) }
        strip.onMove = { [weak self] in self?.moveTab(from: $0, to: $1) }
        strip.onPlus = { [weak self] in self?.showNewMenu(from: $0) }
        strip.onPin = { [weak self] in self?.togglePin() }
        emptyView.onNew = { [weak self] in self?.newChat($0) }
        emptyView.onOpenURL = { [weak self] in self?.promptOpenURL() }
    }

    private func layoutRoot() {
        let b = root.bounds
        strip.frame = NSRect(x: 0, y: b.height - TabStripView.height, width: b.width, height: TabStripView.height)
        container.frame = NSRect(x: 0, y: 0, width: b.width, height: b.height - TabStripView.height)
        emptyView.frame = container.frame
    }

    func windowDidResize(_ notification: Notification) { layoutRoot() }

    private func targetFrame() -> NSRect {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
        let vf = screen.visibleFrame
        let st = Store.shared.state
        let w = min(vf.width, CGFloat(st.width ?? Double(min(1100, vf.width * 0.72))))
        let h = min(vf.height, CGFloat(st.height ?? Double(vf.height * 0.75)))
        return NSRect(x: (vf.midX - w / 2).rounded(), y: vf.maxY - h, width: w, height: h)
    }

    /// Resize around the current horizontal center while keeping the top edge fixed.
    func resize(width: CGFloat?, height: CGFloat?) {
        guard let vf = window.screen?.visibleFrame else { return }
        var f = window.frame
        if let width {
            let w = max(window.minSize.width, min(vf.width, width))
            f.origin.x = min(max(vf.minX, (f.midX - w / 2).rounded()), vf.maxX - w)
            f.size.width = w
        }
        if let height { let h = max(window.minSize.height, min(vf.height, height)); f.origin.y = f.maxY - h; f.size.height = h }
        window.setFrame(f, display: true)
    }

    func resizeEnded() {
        Store.shared.state.width = Double(window.frame.width)
        Store.shared.state.height = Double(window.frame.height)
        Store.shared.save()
    }

    // MARK: Show / hide

    func toggle() {
        if window.isVisible && window.isKeyWindow { hide() } else { show() }
    }

    func show() {
        if quick?.isShown == true { quick.hide() }
        let t0 = CACurrentMediaTime()
        defer { TestHooks.lastShowMs = (CACurrentMediaTime() - t0) * 1000 }
        let front = NSWorkspace.shared.frontmostApplication
        if let front, front.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApp = front }
        if !window.isVisible && (!wasDragged || window.screen == nil) {
            window.setFrame(targetFrame(), display: false)
        }
        if currentTab == nil && !tabs.isEmpty { select(0) }
        if let tab = currentTab, !tab.isLoaded { attach(tab) }
        window.alphaValue = 1
        window.makeKeyAndOrderFront(nil)
        focusWeb()
        onStateChange?()
    }

    func dismissForExternalLink() {
        guard window.isVisible else { return }
        currentTab?.lastViewed = Date()
        window.orderOut(nil)
        onStateChange?()
    }

    func hide() {
        TestHooks.log("hide")
        currentTab?.lastViewed = Date()
        window.orderOut(nil)
        onStateChange?()
        // Usually nothing to do: the panel never activated PopChat. If it did (a sign-in popup or
        // settings window was clicked), hand activation back to the app you came from.
        guard NSApp.isActive else { return }
        if let prev = previousApp, !prev.isTerminated {
            NSApp.yieldActivation(to: prev)
            prev.activate()
        } else {
            NSApp.hide(nil)
        }
    }

    @objc private func appResignedActive() { autoHideIfNeeded() }

    func windowDidResignKey(_ notification: Notification) {
        if TestHooks.dumpPath != nil {
            let wins = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
                .prefix(6).map { "\($0[kCGWindowOwnerName as String] ?? "?")/\($0[kCGWindowLayer as String] ?? "?")/\($0[kCGWindowName as String] ?? "")" }
            TestHooks.log("resignKey front=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "") keyWindow=\(String(describing: NSApp.keyWindow)) top=\(wins)")
        }
        // Wait a beat: if focus moved to one of our own windows (sign-in popup, alert), stay open.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.autoHideIfNeeded() }
    }

    private func autoHideIfNeeded() {
        guard Store.shared.state.settings.hideOnFocusLoss, !pinned, window.isVisible, !window.isKeyWindow,
              window.attachedSheet == nil else { return }
        if let key = NSApp.keyWindow, key !== window { return } // our popup/settings/panel is key
        TestHooks.log("autohide (keyWindow=\(String(describing: NSApp.keyWindow)), active=\(NSApp.isActive))")
        window.orderOut(nil)
        onStateChange?()
    }

    func togglePin() {
        pinned.toggle()
        strip.pinned = pinned
    }

    private func focusWeb() {
        if let w = currentTab?.webView { window.makeFirstResponder(w) }
    }

    // MARK: Tabs

    private func restoreTabs() {
        var st = Store.shared.state
        if !st.firstLaunchDone && st.tabs.isEmpty {
            st.tabs = Provider.chatProviders.map {
                TabRecord(id: UUID(), provider: $0, url: $0.newChatURL.absoluteString, title: "New chat")
            }
            st.selected = 0
            st.firstLaunchDone = true
            Store.shared.state = st
            Store.shared.save()
        }
        tabs = st.tabs.map { let t = ChatTab(record: $0); t.host = self; return t }
        selected = tabs.isEmpty ? 0 : max(0, min(st.selected, tabs.count - 1))
        refreshStrip()
        // Pre-load only the selected conversation so the first summon is instant; others load on first visit.
        if let tab = currentTab { attach(tab) }
        updateEmptyState()
    }

    private func attach(_ tab: ChatTab) {
        let w = tab.ensureWebView()
        if w.superview !== container {
            w.frame = container.bounds
            container.addSubview(w)
        }
        for t in tabs where t !== tab { t.webView?.isHidden = true }
        w.isHidden = false
    }

    func select(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        currentTab?.lastViewed = Date()
        selected = index
        let tab = tabs[index]
        tab.lastViewed = Date()
        lastUsed[tab.record.id] = Date()
        attach(tab)
        strip.selected = index
        refreshStrip()
        if window.isVisible { focusWeb() }
        persist()
    }

    func cycle(_ delta: Int) {
        guard !tabs.isEmpty else { return }
        select((selected + delta + tabs.count) % tabs.count)
    }

    @discardableResult
    func openTab(url: URL, provider: Provider? = nil, title: String = "New chat", select doSelect: Bool = true) -> ChatTab {
        let p = provider ?? Provider.detect(url) ?? .web
        let tab = ChatTab(record: TabRecord(id: UUID(), provider: p, url: url.absoluteString,
                                            title: p.isNewChatPath(url) ? title : (title == "New chat" ? p.displayName : title)))
        tab.host = self
        tabs.append(tab)
        updateEmptyState()
        if doSelect { select(tabs.count - 1) } else { refreshStrip(); persist() }
        return tab
    }

    func newChat(_ provider: Provider) {
        openTab(url: provider.newChatURL, provider: provider)
        if !window.isVisible { show() }
    }

    /// ⌥1…⌥4 from anywhere: open PopChat on that provider's most recent conversation (opening one if
    /// none exist). Pressing it again while that provider is showing hides the window.
    func providerHotkey(_ p: Provider) {
        if window.isVisible && window.isKeyWindow && currentTab?.provider == p { hide(); return }
        let wasShown = window.isVisible && window.isKeyWindow
        if !wasShown { show() }
        jumpToProvider(p, cycleIfCurrent: false)
    }

    /// Jump to that provider's conversations; with `cycleIfCurrent`, repeat presses cycle through them.
    func jumpToProvider(_ p: Provider, cycleIfCurrent: Bool = true) {
        let matches = tabs.indices.filter { tabs[$0].provider == p }
        if matches.isEmpty { newChat(p); return }
        if let cur = currentTab, cur.provider == p {
            guard cycleIfCurrent else { return }
            let next = matches.first { $0 > selected } ?? matches[0]
            select(next)
        } else {
            let best = matches.max { (lastUsed[tabs[$0].record.id] ?? .distantPast) < (lastUsed[tabs[$1].record.id] ?? .distantPast) }
            select(best ?? matches[0])
        }
    }

    func closeTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        let tab = tabs.remove(at: index)
        tab.close()
        lastUsed[tab.record.id] = nil
        if tabs.isEmpty {
            selected = 0
            refreshStrip()
            persist()
            updateEmptyState()
            return
        }
        if index < selected || selected >= tabs.count { selected = max(0, selected - 1) }
        select(min(selected, tabs.count - 1))
        updateEmptyState()
    }

    /// Quick Chat ⌘↩: the live temporary-chat page becomes a normal tab (no reload, reply keeps streaming).
    func adopt(_ tab: ChatTab) {
        tab.exitQuickMode()
        tab.host = self
        if tab.record.title == "Quick Chat" { tab.record.title = "Temporary chat" }
        tabs.append(tab)
        updateEmptyState()
        select(tabs.count - 1)
        show()
    }

    /// Memory saver: drop the page (its process exits); the tab keeps its URL and reloads when selected.
    func unload(_ tab: ChatTab) {
        guard tab !== currentTab else { return }
        tab.close()
        refreshStrip()
    }

    func moveTab(from: Int, to: Int) {
        guard tabs.indices.contains(from), tabs.indices.contains(to), from != to else { return }
        let cur = currentTab
        let t = tabs.remove(at: from)
        tabs.insert(t, at: to)
        selected = cur.flatMap { c in tabs.firstIndex { $0 === c } } ?? 0
        refreshStrip()
        persist()
    }

    private func refreshStrip() {
        strip.items = tabs.map { .init(title: $0.record.title, color: $0.provider.color, loaded: $0.isLoaded) }
        strip.selected = selected
    }

    private func updateEmptyState() {
        emptyView.isHidden = !tabs.isEmpty
    }

    private func persist() {
        Store.shared.state.tabs = tabs.map(\.record)
        Store.shared.state.selected = selected
        Store.shared.save()
    }

    func saveNow() {
        persist()
        Store.shared.save(immediately: true)
    }

    // ChatTabHost
    func chatTabDidChange(_ tab: ChatTab) {
        refreshStrip()
        persist()
    }

    func chatTab(_ tab: ChatTab, openInNewTab url: URL) {
        openTab(url: url)
    }

    // MARK: Menus & dialogs

    func newChatMenu() -> NSMenu {
        let m = NSMenu()
        for (i, p) in Provider.chatProviders.enumerated() {
            let item = NSMenuItem(title: "New \(p.displayName) chat", action: #selector(menuNewChat(_:)), keyEquivalent: "\(i + 1)")
            item.keyEquivalentModifierMask = [.option, .shift]
            item.target = self
            item.tag = i
            let dot = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { r in
                p.color.setFill(); NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill(); return true
            }
            item.image = dot
            m.addItem(item)
        }
        m.addItem(.separator())
        let open = NSMenuItem(title: "Open Conversation URL…", action: #selector(menuOpenURL), keyEquivalent: "l")
        open.target = self
        m.addItem(open)
        return m
    }

    private func showNewMenu(from view: NSView) {
        newChatMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.minY - 2), in: view)
    }

    @objc private func menuNewChat(_ sender: NSMenuItem) { newChat(Provider.chatProviders[sender.tag]) }
    @objc private func menuOpenURL() { promptOpenURL() }

    func promptOpenURL() {
        if !window.isVisible { show() }
        let a = NSAlert()
        a.messageText = "Open a conversation"
        a.informativeText = "Paste a ChatGPT, Claude, Gemini or Grok conversation link."
        a.addButton(withTitle: "Open")
        a.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = "https://chatgpt.com/c/…"
        if let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let u = URL(string: clip), Provider.detect(u) != nil {
            field.stringValue = clip
        }
        a.accessoryView = field
        a.window.initialFirstResponder = field
        a.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .alertFirstButtonReturn, let self else { return }
            var s = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty else { return }
            if !s.contains("://") { s = "https://" + s }
            guard let url = URL(string: s), url.host != nil else { NSSound.beep(); return }
            self.openTab(url: url)
        }
    }

    // MARK: Shortcuts

    func registerHotKeys() {
        HotKeyCenter.shared.unregister(toggleHotKey)
        HotKeyCenter.shared.unregister(quickHotKey)
        toggleHotKey = nil
        providerHotKeys.forEach { HotKeyCenter.shared.unregister($0) }
        providerHotKeys = []
        let settings = Store.shared.state.settings
        quickHotKey = HotKeyCenter.shared.register(settings.hotkey) { [weak self] in self?.quick.toggle() }
        hotkeyRegistered = quickHotKey != nil
        if let wk = settings.windowHotkey {
            toggleHotKey = HotKeyCenter.shared.register(wk) { [weak self] in self?.toggle() }
        }
        if settings.providerHotkeys {
            let codes = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4]
            for (i, code) in codes.enumerated() {
                let p = Provider.chatProviders[i]
                if let id = HotKeyCenter.shared.register(HotKeySpec(keyCode: UInt32(code), carbonModifiers: UInt32(optionKey)), handler: { [weak self] in
                    self?.providerHotkey(p)
                }) { providerHotKeys.append(id) }
            }
        }
        onStateChange?()
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.window === self.window, self.window.attachedSheet == nil else { return e }
            return self.handleKey(e) ? nil : e
        }
    }

    private func handleKey(_ e: NSEvent) -> Bool {
        let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        let code = Int(e.keyCode)
        let digits = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]

        if code == kVK_Tab && f == [.control] { cycle(1); return true }
        if code == kVK_Tab && f == [.control, .shift] { cycle(-1); return true }

        if let d = digits.firstIndex(of: code) {
            if f == [.option], d < 4 { providerHotkey(Provider.chatProviders[d]); return true }
            if f == [.option, .shift], d < 4 { newChat(Provider.chatProviders[d]); return true }
            if f == [.command] { select(d == 8 ? tabs.count - 1 : d); return true }
        }
        guard f == [.command] || f == [.command, .shift] else { return false }
        let ch = e.charactersIgnoringModifiers?.lowercased() ?? ""
        switch (ch, f.contains(.shift)) {
        case ("t", false): newChat(currentTab?.provider == .web ? .chatgpt : (currentTab?.provider ?? .chatgpt)); return true
        case ("w", false): closeTab(at: selected); return true
        case ("l", false): promptOpenURL(); return true
        case ("r", false): currentTab?.webView?.reload(); return true
        case ("[", false): currentTab?.webView?.goBack(); return true
        case ("]", false): currentTab?.webView?.goForward(); return true
        case ("]", true): cycle(1); return true
        case ("[", true): cycle(-1); return true
        case ("=", _), ("+", _): zoom(0.1); return true
        case ("-", false): zoom(-0.1); return true
        case ("0", false): currentTab?.webView?.pageZoom = 1; return true
        default: return false
        }
    }

    private func zoom(_ d: CGFloat) {
        guard let w = currentTab?.webView else { return }
        w.pageZoom = max(0.5, min(2.0, w.pageZoom + d))
    }
}

// MARK: - Edge resize handles (the window is borderless, so we provide our own)

final class ResizeHandle: NSView {
    enum Edge { case bottom, left, right, bottomLeft, bottomRight }
    let edge: Edge
    weak var controller: HotWindowController?
    private var startMouse: NSPoint = .zero
    private var startSize: NSSize = .zero
    private let t: CGFloat = 5

    init(edge: Edge, controller: HotWindowController) {
        self.edge = edge
        self.controller = controller
        super.init(frame: .zero)
        switch edge {
        case .bottom: autoresizingMask = [.width, .maxYMargin]
        case .left: autoresizingMask = [.height, .maxXMargin]
        case .right: autoresizingMask = [.height, .minXMargin]
        case .bottomLeft: autoresizingMask = [.maxXMargin, .maxYMargin]
        case .bottomRight: autoresizingMask = [.minXMargin, .maxYMargin]
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToSuperview() {
        guard let b = superview?.bounds else { return }
        let c: CGFloat = 14
        switch edge {
        case .bottom: frame = NSRect(x: c, y: 0, width: b.width - 2 * c, height: t)
        case .left: frame = NSRect(x: 0, y: c, width: t, height: b.height - c - TabStripView.height)
        case .right: frame = NSRect(x: b.width - t, y: c, width: t, height: b.height - c - TabStripView.height)
        case .bottomLeft: frame = NSRect(x: 0, y: 0, width: c, height: c)
        case .bottomRight: frame = NSRect(x: b.width - c, y: 0, width: c, height: c)
        }
    }

    override func resetCursorRects() {
        let cursor: NSCursor
        switch edge {
        case .bottom: cursor = .resizeUpDown
        case .left, .right: cursor = .resizeLeftRight
        case .bottomLeft, .bottomRight: cursor = .crosshair
        }
        addCursorRect(bounds, cursor: cursor)
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        startMouse = NSEvent.mouseLocation
        startSize = window?.frame.size ?? .zero
    }

    override func mouseDragged(with event: NSEvent) {
        let p = NSEvent.mouseLocation
        let dx = p.x - startMouse.x, dy = p.y - startMouse.y
        switch edge {
        case .bottom: controller?.resize(width: nil, height: startSize.height - dy)
        case .left: controller?.resize(width: startSize.width - 2 * dx, height: nil)
        case .right: controller?.resize(width: startSize.width + 2 * dx, height: nil)
        case .bottomLeft: controller?.resize(width: startSize.width - 2 * dx, height: startSize.height - dy)
        case .bottomRight: controller?.resize(width: startSize.width + 2 * dx, height: startSize.height - dy)
        }
    }

    override func mouseUp(with event: NSEvent) { controller?.resizeEnded() }
}

// MARK: - Shown when every tab is closed

final class EmptyStateView: NSView {
    var onNew: ((Provider) -> Void)?
    var onOpenURL: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        let title = NSTextField(labelWithString: "No conversations open")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = .secondaryLabelColor
        var buttons: [NSView] = []
        for (i, p) in Provider.chatProviders.enumerated() {
            let b = NSButton(title: "\(p.displayName)  ⌥\(i + 1)", target: self, action: #selector(newClicked(_:)))
            b.tag = i
            b.bezelStyle = .rounded
            buttons.append(b)
        }
        let open = NSButton(title: "Open URL…  ⌘L", target: self, action: #selector(openClicked))
        open.bezelStyle = .rounded
        let row = NSStackView(views: buttons)
        row.spacing = 8
        let stack = NSStackView(views: [title, row, open])
        stack.orientation = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: centerXAnchor),
                                     stack.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func newClicked(_ sender: NSButton) { onNew?(Provider.chatProviders[sender.tag]) }
    @objc private func openClicked() { onOpenURL?() }
}
