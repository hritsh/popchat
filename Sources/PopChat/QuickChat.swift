import AppKit
import WebKit
import Carbon.HIToolbox

/// Spotlight-style Quick Chat: a native input bar over a ChatGPT *temporary chat* that stays loaded in
/// the background. ⇥ toggles between starting a fresh temporary chat and continuing the previous one.
final class QuickChatController: NSObject, ChatTabHost, NSWindowDelegate, NSTextFieldDelegate {
    enum Mode { case new, `continue` }

    private weak var main: HotWindowController?
    let panel: QuickPanel
    private let root = QuickRootView()
    private(set) var tab: ChatTab
    private(set) var mode: Mode = .new
    private(set) var hasConversation = false
    private var lastActivity = Date.distantPast
    private var busy = false { didSet { root.setBusy(busy) } }
    private var keyMonitor: Any?
    /// While the panel sits in "New chat" mode, the page is already switched to a fresh temporary chat
    /// (so ↩ sends immediately) and the previous conversation is parked here; ⇥ brings it back in-page.
    private var parkedPath: String?
    private var ops: [(@escaping () -> Void) -> Void] = []
    private var opRunning = false
    private var submitStart: CFTimeInterval = 0
    private var submitFresh = false

    static let tempChatURL = URL(string: "https://chatgpt.com/?temporary-chat=true")!
    /// Re-opening within this window defaults to "Continue"; after it, to a fresh chat.
    static let continueWindow: TimeInterval = 5 * 60

    var hostWindow: NSWindow? { panel }
    var isShown: Bool { panel.isVisible }

    init(main: HotWindowController) {
        self.main = main
        panel = QuickPanel(contentRect: NSRect(x: 0, y: 0, width: QuickRootView.width, height: QuickRootView.barHeight),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        tab = QuickChatController.makeTab()
        super.init()
        tab.host = self
        panel.contentView = root
        panel.delegate = self
        root.field.delegate = self
        root.chip.onClick = { [weak self] in self?.toggleMode() }
        installKeyMonitor()
        // Keep the temporary chat warm so the first question goes out immediately.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.prewarm() }
    }

    private static func makeTab() -> ChatTab {
        let t = ChatTab(record: TabRecord(id: UUID(), provider: .chatgpt, url: tempChatURL.absoluteString, title: "Quick Chat"))
        t.quickMode = true
        return t
    }

    private func prewarm() {
        let w = tab.ensureWebView()
        if w.superview !== root.body { root.setWebView(w) }
    }

    // MARK: Show / hide

    func toggle() {
        if panel.isVisible && panel.isKeyWindow { hide() } else { show() }
    }

    func show() {
        prewarm()
        let recent = Date().timeIntervalSince(lastActivity) < Self.continueWindow
        mode = (hasConversation && recent) ? .continue : .new
        applyMode(animated: false)
        let size = root.preferredSize
        panel.setFrame(frameFor(size: size, screen: currentScreen()), display: false)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(root.field)
        root.field.currentEditor()?.selectAll(nil)
    }

    func hide() {
        lastActivityIfConversation()
        panel.orderOut(nil)
    }

    private func lastActivityIfConversation() {
        if hasConversation { lastActivity = Date() }
    }

    func windowDidResignKey(_ notification: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.panel.isVisible, !self.panel.isKeyWindow, self.panel.attachedSheet == nil else { return }
            if let key = NSApp.keyWindow, key !== self.panel, !(key is HotWindow) { return } // a sign-in popup, etc.
            self.hide()
        }
    }

    private func currentScreen() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// Top edge sits ~18% down the screen (like Spotlight); the panel grows downward.
    private func frameFor(size: NSSize, screen: NSScreen) -> NSRect {
        let vf = screen.visibleFrame
        let top = vf.maxY - (vf.height * 0.18).rounded()
        let h = min(size.height, top - vf.minY - 20)
        return NSRect(x: (vf.midX - size.width / 2).rounded(), y: top - h, width: size.width, height: h)
    }

    private func resizeToFit(animated: Bool) {
        guard panel.isVisible else { return }
        let size = root.preferredSize
        let top = panel.frame.maxY
        var f = panel.frame
        f.size = size
        f.origin.y = top - size.height
        f.origin.x = panel.frame.midX - size.width / 2
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(f, display: true)
            }
        } else {
            panel.setFrame(f, display: true)
        }
    }

    // MARK: Mode

    func toggleMode() {
        guard hasConversation else { root.chip.shake(); NSSound.beep(); return }
        mode = (mode == .new) ? .continue : .new
        applyMode(animated: true)
    }

    private func applyMode(animated: Bool) {
        let title = tab.record.title == "Quick Chat" || tab.record.title == "New chat" ? nil : tab.record.title
        root.chip.configure(mode: mode, available: hasConversation, conversationTitle: title)
        root.expanded = (mode == .continue && hasConversation) || busy
        root.field.placeholderString = mode == .continue && hasConversation ? "Ask a follow-up…" : "Ask ChatGPT anything…"
        root.setStatus(nil)
        root.needsLayout = true
        resizeToFit(animated: animated)
        reconcilePage()
    }

    // MARK: Page state (all page operations run one at a time, in order)

    private func enqueue(_ op: @escaping (@escaping () -> Void) -> Void) {
        ops.append(op)
        runNextOp()
    }

    private func runNextOp() {
        guard !opRunning, !ops.isEmpty else { return }
        opRunning = true
        let op = ops.removeFirst()
        op { [weak self] in
            self?.opRunning = false
            self?.runNextOp()
        }
    }

    /// Makes the page match the mode: New → fresh temporary chat (previous one parked), Continue → previous one.
    private func reconcilePage() {
        enqueue { [weak self] done in
            guard let self, let w = self.tab.webView else { done(); return }
            if self.mode == .new, self.hasConversation, self.parkedPath == nil, let url = w.url, url.path.hasPrefix("/c/") {
                let current = url.path + (url.query.map { "?" + $0 } ?? "")
                TestHooks.log("quick chat: pre-switch start from \(current)")
                w.callAsyncJavaScript(Self.newChatJS, arguments: [:], in: nil, in: .page) { [weak self] result in
                    TestHooks.log("quick chat: pre-switch result \(String(describing: result))")
                    if ((try? result.get()) as? String) == "ok" { self?.parkedPath = current }
                    done()
                }
            } else if self.mode == .continue, let parked = self.parkedPath {
                TestHooks.log("quick chat: restore start \(parked)")
                w.callAsyncJavaScript(Self.restoreJS, arguments: ["path": parked], in: nil, in: .page) { [weak self] result in
                    TestHooks.log("quick chat: restore result \(String(describing: result))")
                    self?.parkedPath = nil
                    if ((try? result.get()) as? String) != "ok" {
                        TestHooks.log("quick chat: could not restore the previous conversation")
                        self?.hasConversation = false
                        self?.mode = .new
                        self?.applyMode(animated: true)
                    }
                    done()
                }
            } else {
                done()
            }
        }
    }

    private static let restoreJS = """
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    const want = path.split('?')[0];
    history.pushState({}, '', path);
    window.dispatchEvent(new PopStateEvent('popstate', { state: {} }));
    const t0 = performance.now();
    while (performance.now() - t0 < 2500) {
      if (location.pathname === want && /said:/.test((document.querySelector('main') || document.body).innerText || '')) return 'ok';
      await sleep(20);
    }
    return 'timeout';
    """

    // MARK: Asking

    private func submit() {
        let text = root.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !busy else { return }
        let fresh = mode == .new || !hasConversation
        submitStart = CACurrentMediaTime()
        submitFresh = fresh
        root.field.stringValue = ""
        busy = true
        root.expanded = true
        root.setStatus(nil)
        root.needsLayout = true
        resizeToFit(animated: true)
        let w = tab.ensureWebView()
        if w.superview !== root.body { root.setWebView(w) }

        enqueue { [weak self] done in
            guard let self, let w = self.tab.webView else { done(); return }
            TestHooks.log("quick chat: submit op start fresh=\(fresh) url=\(w.url?.path ?? "-")")
            if fresh { self.parkedPath = nil } // sending in New mode abandons the parked conversation
            guard fresh && !self.isFreshTemporaryChat(w.url) else { self.inject(text, done: done); return }
            // Not switched yet: do it in-page (ChatGPT's own router, no network reload). Only if that
            // doesn't take effect do we fall back to loading the page from scratch.
            w.callAsyncJavaScript(Self.newChatJS, arguments: [:], in: nil, in: .page) { [weak self, weak w] result in
                guard let self, let w else { done(); return }
                if ((try? result.get()) as? String) == "ok" {
                    self.inject(text, done: done)
                } else {
                    TestHooks.log("quick chat: in-page new chat failed, reloading")
                    w.load(URLRequest(url: Self.tempChatURL))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.inject(text, done: done) }
                }
            }
        }
    }

    private static let newChatJS = """
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    if (location.hostname !== 'chatgpt.com') return 'reload';
    if (location.pathname === '/') return 'ok';
    history.pushState({}, '', '/?temporary-chat=true');
    window.dispatchEvent(new PopStateEvent('popstate', { state: {} }));
    const t0 = performance.now();
    while (performance.now() - t0 < 2000) {
      const txt = (document.querySelector('main') || document.body).innerText || '';
      if (location.pathname === '/' && document.querySelector('.ProseMirror') && !/You said:|ChatGPT said:/.test(txt)) {
        await sleep(30);
        return 'ok';
      }
      await sleep(20);
    }
    return 'reload';
    """

    private func isFreshTemporaryChat(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.host == "chatgpt.com" && (url.path == "/" || url.path.isEmpty) && (url.query ?? "").contains("temporary-chat=true")
    }

    private static let injectJS = """
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    let ed = null;
    for (let i = 0; i < 200 && !(ed = document.querySelector('.ProseMirror, #prompt-textarea')); i++) await sleep(75);
    if (!ed) return /auth|login/.test(location.href) || document.querySelector('[data-testid="login-button"]') ? 'signin' : 'no-editor';
    ed.focus();
    document.execCommand('selectAll', false, null);
    document.execCommand('insertText', false, text);
    for (let i = 0; i < 60; i++) {
      const b = document.querySelector('button[data-testid="send-button"], #composer-submit-button, button[aria-label^="Send"]');
      if (b && !b.disabled) { b.click(); return 'ok'; }
      await sleep(50);
    }
    ed.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true }));
    return 'enter';
    """

    private func inject(_ text: String, done: @escaping () -> Void) {
        guard let w = tab.webView else { busy = false; done(); return }
        w.callAsyncJavaScript(Self.injectJS, arguments: ["text": text], in: nil, in: .page) { [weak self] result in
            defer { done() }
            guard let self else { return }
            self.busy = false
            let r = (try? result.get()) as? String ?? "error"
            TestHooks.log(String(format: "quick chat: %@ %@ sent in %.0f ms", self.submitFresh ? "new" : "continue", r,
                                 (CACurrentMediaTime() - self.submitStart) * 1000))
            switch r {
            case "ok", "enter":
                self.hasConversation = true
                self.lastActivity = Date()
                self.mode = .continue
                self.applyMode(animated: true)
            case "signin":
                self.root.field.stringValue = text
                self.root.setStatus("Sign in to ChatGPT first: press ⌥1 to open it in PopChat.")
            default:
                self.root.field.stringValue = text
                self.root.setStatus("ChatGPT didn't accept the message. Press ⌘↩ to open it in a tab.")
            }
            self.panel.makeFirstResponder(self.root.field)
        }
    }

    /// ⌘↩: move this conversation (same page, nothing reloads) into a regular PopChat tab.
    func openAsTab() {
        guard hasConversation, main != nil else { NSSound.beep(); return }
        if parkedPath != nil { mode = .continue; reconcilePage() } // bring the conversation back first
        enqueue { [weak self] done in
            self?.moveToTab()
            done()
        }
    }

    private func moveToTab() {
        guard hasConversation, let main else { return }
        let moved = tab
        tab = Self.makeTab()
        tab.host = self
        hasConversation = false
        mode = .new
        panel.orderOut(nil)
        main.adopt(moved)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.prewarm() }
    }

    // MARK: Keys

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)): toggleMode(); return true
        case #selector(NSResponder.insertNewline(_:)): submit(); return true
        case #selector(NSResponder.cancelOperation(_:)): hide(); return true
        default: return false
        }
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.window === self.panel else { return e }
            let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
            if e.keyCode == UInt16(kVK_Return) && f == [.command] { self.openAsTab(); return nil }
            if e.keyCode == UInt16(kVK_Escape) { self.hide(); return nil }
            if e.keyCode == UInt16(kVK_Tab) && (f.isEmpty || f == [.shift]) { self.toggleMode(); return nil }
            if f == [.command], e.charactersIgnoringModifiers == "w" { self.hide(); return nil }
            // Clicked into the answer and started typing: send the keystroke back to the input bar.
            if !(self.panel.firstResponder is NSTextView), f.subtracting(.shift).isEmpty,
               let chars = e.characters, let c = chars.unicodeScalars.first, c.value >= 32, c.value != 127 {
                self.panel.makeFirstResponder(self.root.field)
                self.root.field.currentEditor()?.insertText(chars)
                return nil
            }
            return e
        }
    }

    // MARK: ChatTabHost

    func dismissForExternalLink() {
        main?.dismissForExternalLink()
        hide()
    }

    func chatTabDidChange(_ tab: ChatTab) {
        if tab === self.tab { root.chip.configure(mode: mode, available: hasConversation,
                                                  conversationTitle: tab.record.title == "New chat" ? nil : tab.record.title) }
    }

    func chatTab(_ tab: ChatTab, openInNewTab url: URL) {
        main?.openTab(url: url)
        main?.show()
    }
}

final class QuickPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override init(contentRect: NSRect, styleMask: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isReleasedWhenClosed = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        appearance = NSAppearance(named: .darkAqua)
        title = "Quick Chat"
    }
}

// MARK: - Views

/// Layout (top → bottom): input bar · hairline · ChatGPT answer · hint footer. Collapsed = input bar only.
final class QuickRootView: NSView {
    static let width: CGFloat = 760
    static let barHeight: CGFloat = 64
    static let bodyHeight: CGFloat = 470
    static let footerHeight: CGFloat = 30
    static let radius: CGFloat = 18

    let field = QuickField()
    let chip = ModeChip()
    let body = NSView()
    private let blur = NSVisualEffectView()
    private let tint = NSView()
    private let logo = NSImageView()
    private let spinner = NSProgressIndicator()
    private let separator = NSView()
    private let footer = NSTextField(labelWithString: "")
    private let privacy = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private weak var webView: WKWebView?

    /// Collapsed, the answer view is parked just outside the panel rather than hidden, so WebKit keeps the
    /// page "visible" (unthrottled) while you type and a new chat can start instantly.
    var expanded = false { didSet { separator.isHidden = !expanded
        footer.isHidden = !expanded; privacy.isHidden = !expanded } }

    var preferredSize: NSSize {
        NSSize(width: Self.width, height: expanded ? Self.barHeight + 1 + Self.bodyHeight + Self.footerHeight : Self.barHeight)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.maskImage = Self.mask(radius: Self.radius)
        blur.autoresizingMask = [.width, .height]
        addSubview(blur)
        // Darken the blur a little so text behind the panel doesn't compete with the input.
        tint.wantsLayer = true
        tint.layer?.backgroundColor = NSColor(white: 0.06, alpha: 0.55).cgColor
        tint.layer?.cornerRadius = Self.radius
        addSubview(tint, positioned: .above, relativeTo: blur)

        let rim = NSView()
        rim.wantsLayer = true
        rim.layer?.cornerRadius = Self.radius
        rim.layer?.borderWidth = 1
        rim.layer?.borderColor = NSColor.white.withAlphaComponent(0.13).cgColor
        rim.autoresizingMask = [.width, .height]
        rim.frame = bounds
        addSubview(rim, positioned: .above, relativeTo: blur)
        rimView = rim

        logo.image = Bundle.main.image(forResource: "quickchat-logo")
            ?? NSImage(systemSymbolName: "sparkle", accessibilityDescription: "ChatGPT")
        logo.imageScaling = .scaleProportionallyUpOrDown
        logo.wantsLayer = true
        logo.layer?.cornerRadius = 7
        logo.layer?.masksToBounds = true

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        separator.wantsLayer = true
        separator.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.09).cgColor

        body.wantsLayer = true
        body.layer?.backgroundColor = NSColor(srgbRed: 0.13, green: 0.13, blue: 0.13, alpha: 1).cgColor

        footer.attributedStringValue = Self.hints([("↩", "ask"), ("⇥", "new / continue"), ("⌘↩", "open as tab"), ("esc", "close")])
        privacy.attributedStringValue = Self.privacyNote()
        privacy.alignment = .right

        status.font = .systemFont(ofSize: 13, weight: .medium)
        status.textColor = .secondaryLabelColor
        status.alignment = .center
        status.isHidden = true

        for v in [logo, spinner, field, chip, separator, body, footer, privacy, status] as [NSView] { addSubview(v) }
        expanded = false
    }

    private var rimView: NSView?

    required init?(coder: NSCoder) { fatalError() }

    func setWebView(_ w: WKWebView) {
        // The previous page may already live in a main-window tab (⌘↩); only detach it if it's still ours.
        if let old = webView, old !== w, old.superview === body { old.removeFromSuperview() }
        w.frame = body.bounds
        w.autoresizingMask = [.width, .height]
        w.isHidden = false
        body.addSubview(w)
        webView = w
    }

    func setBusy(_ busy: Bool) {
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        logo.isHidden = busy
    }

    func setStatus(_ text: String?) {
        status.stringValue = text ?? ""
        status.isHidden = text == nil
        if text != nil && !expanded { expanded = true }
    }

    override func layout() {
        super.layout()
        let b = bounds
        blur.frame = b
        tint.frame = b
        rimView?.frame = b
        let barY = b.height - Self.barHeight
        logo.frame = NSRect(x: 20, y: barY + (Self.barHeight - 28) / 2, width: 28, height: 28)
        spinner.frame = NSRect(x: 26, y: barY + (Self.barHeight - 16) / 2, width: 16, height: 16)
        let chipSize = chip.fittingSize
        chip.frame = NSRect(x: b.width - chipSize.width - 16, y: barY + (Self.barHeight - chipSize.height) / 2,
                            width: chipSize.width, height: chipSize.height)
        let fieldH: CGFloat = 30
        field.frame = NSRect(x: 60, y: barY + (Self.barHeight - fieldH) / 2 - 1, width: chip.frame.minX - 60 - 14, height: fieldH)
        separator.frame = NSRect(x: 0, y: barY - 1, width: b.width, height: 1)
        body.frame = expanded
            ? NSRect(x: 0, y: Self.footerHeight, width: b.width, height: max(0, barY - 1 - Self.footerHeight))
            : NSRect(x: 0, y: -Self.bodyHeight - 40, width: b.width, height: Self.bodyHeight)
        footer.frame = NSRect(x: 18, y: 7, width: b.width * 0.62, height: 16)
        privacy.frame = NSRect(x: b.width * 0.55, y: 7, width: b.width * 0.45 - 18, height: 16)
        status.frame = NSRect(x: 20, y: body.frame.midY - 10, width: b.width - 40, height: 20)
    }

    static func mask(radius: CGFloat) -> NSImage {
        let d = radius * 2 + 1
        let img = NSImage(size: NSSize(width: d, height: d), flipped: false) { r in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        img.resizingMode = .stretch
        return img
    }

    static func hints(_ items: [(String, String)]) -> NSAttributedString {
        let s = NSMutableAttributedString()
        let key: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold),
                                                   .foregroundColor: NSColor.white.withAlphaComponent(0.62)]
        let label: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11),
                                                     .foregroundColor: NSColor.white.withAlphaComponent(0.4)]
        for (i, (k, l)) in items.enumerated() {
            if i > 0 { s.append(NSAttributedString(string: "     ", attributes: label)) }
            s.append(NSAttributedString(string: k, attributes: key))
            s.append(NSAttributedString(string: " " + l, attributes: label))
        }
        return s
    }

    static func privacyNote() -> NSAttributedString {
        let s = NSMutableAttributedString()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11),
                                                     .foregroundColor: NSColor.white.withAlphaComponent(0.4)]
        if let img = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: nil) {
            let a = NSTextAttachment()
            a.image = img.withSymbolConfiguration(.init(pointSize: 10, weight: .medium)
                .applying(.init(paletteColors: [NSColor.white.withAlphaComponent(0.4)])))
            s.append(NSAttributedString(attachment: a))
            s.append(NSAttributedString(string: " ", attributes: attrs))
        }
        s.append(NSAttributedString(string: "Temporary chat · not saved to history or memory", attributes: attrs))
        return s
    }
}

final class QuickField: NSTextField {
    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        font = .systemFont(ofSize: 22, weight: .regular)
        textColor = .labelColor
        cell?.usesSingleLineMode = true
        cell?.wraps = false
        cell?.isScrollable = true
        placeholderString = "Ask ChatGPT anything…"
        setAccessibilityLabel("Quick Chat question")
    }

    required init?(coder: NSCoder) { fatalError() }

    override var placeholderString: String? {
        didSet {
            placeholderAttributedString = NSAttributedString(string: placeholderString ?? "", attributes: [
                .font: NSFont.systemFont(ofSize: 22, weight: .regular),
                .foregroundColor: NSColor.white.withAlphaComponent(0.32),
            ])
        }
    }
}

/// The New / Continue pill on the right of the input bar. Click it or press ⇥.
final class ModeChip: NSView {
    var onClick: (() -> Void)?
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let keycap = NSTextField(labelWithString: "⇥")
    private var tint = NSColor.white

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 13
        layer?.borderWidth = 1
        label.font = .systemFont(ofSize: 12.5, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        keycap.font = .systemFont(ofSize: 10.5, weight: .semibold)
        keycap.alignment = .center
        keycap.wantsLayer = true
        keycap.layer?.cornerRadius = 4
        keycap.layer?.borderWidth = 1
        icon.imageScaling = .scaleProportionallyDown
        for v in [icon, label, keycap] as [NSView] { addSubview(v) }
        setAccessibilityRole(.button)
        toolTip = "⇥ switches between a new temporary chat and continuing the previous one"
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(mode: QuickChatController.Mode, available: Bool, conversationTitle: String?) {
        let continuing = mode == .continue && available
        tint = continuing ? NSColor(srgbRed: 0.27, green: 0.84, blue: 0.62, alpha: 1) : NSColor.white
        let sym = continuing ? "arrow.turn.down.right" : "square.and.pencil"
        icon.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        icon.contentTintColor = tint.withAlphaComponent(0.9)
        if continuing, let t = conversationTitle, !t.isEmpty {
            label.stringValue = "Continue · " + (t.count > 22 ? String(t.prefix(21)) + "…" : t)
        } else {
            label.stringValue = continuing ? "Continue" : "New chat"
        }
        label.textColor = tint.withAlphaComponent(0.92)
        layer?.backgroundColor = tint.withAlphaComponent(continuing ? 0.14 : 0.08).cgColor
        layer?.borderColor = tint.withAlphaComponent(continuing ? 0.32 : 0.14).cgColor
        keycap.textColor = tint.withAlphaComponent(available ? 0.75 : 0.3)
        keycap.layer?.borderColor = tint.withAlphaComponent(available ? 0.35 : 0.15).cgColor
        alphaValue = available || !continuing ? 1 : 0.6
        setAccessibilityLabel(label.stringValue)
        invalidateIntrinsicContentSize()
        superview?.needsLayout = true
        needsLayout = true
    }

    override var fittingSize: NSSize {
        let w = 10 + 14 + 6 + min(label.intrinsicContentSize.width + 4, 194) + 8 + 20 + 6
        return NSSize(width: ceil(w), height: 26)
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        icon.frame = NSRect(x: 10, y: (h - 14) / 2, width: 14, height: 14)
        let lw = min(label.intrinsicContentSize.width + 4, 194)
        label.frame = NSRect(x: 30, y: (h - 16) / 2, width: lw, height: 16)
        keycap.frame = NSRect(x: bounds.width - 26, y: (h - 16) / 2, width: 20, height: 16)
    }

    override func mouseDown(with event: NSEvent) { onClick?() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    func shake() {
        let a = CAKeyframeAnimation(keyPath: "transform.translation.x")
        a.values = [0, -5, 5, -3, 3, 0]
        a.duration = 0.28
        layer?.add(a, forKey: "shake")
    }
}
