import AppKit
import WebKit
import Carbon.HIToolbox

/// Spotlight-style Quick Chat with an optional preloaded ChatGPT page.
final class QuickChatController: NSObject, ChatTabHost, NSWindowDelegate, NSTextFieldDelegate {
    enum Mode { case new, `continue` }

    private weak var main: HotWindowController?
    let panel: QuickPanel
    private let root = QuickRootView()
    private(set) var tab = QuickChatController.makeTab()
    private(set) var mode: Mode = .new
    private(set) var hasConversation = false
    private var lastActivity = Date.distantPast
    private var busy = false { didSet { root.setBusy(busy) } }
    private var keyMonitor: Any?
    private var usesNativeReplies: Bool { Store.shared.state.settings.nativeQuickReplies }
    private var replyWaitStarted = Date.distantPast
    private var replyLastChanged = Date.distantPast
    private var lastPreviewText = ""
    /// Sticky per reply: once a reply shows rich content it stays in ChatGPT's renderer.
    private var replyIsRich = false
    /// True from submit until the reply is on screen (native text or ChatGPT's renderer).
    private var awaitingReply = false
    private var replyTimer: Timer?
    private var replyReadInFlight = false
    private var replyGeneration = 0
    private var preloadedURL: URL?
    private var wasDragged = false
    private var temporary = true
    private var conversationIsTemporary = true
    var displayedChatIsTemporary: Bool { mode == .continue ? conversationIsTemporary : temporary }

    /// Re-opening within this window defaults to "Continue"; after it, to a fresh chat.
    static let continueWindow: TimeInterval = 5 * 60

    var hostWindow: NSWindow? { panel }
    var isShown: Bool { panel.isVisible }

    init(main: HotWindowController) {
        self.main = main
        panel = QuickPanel(contentRect: NSRect(x: 0, y: 0, width: QuickRootView.width, height: QuickRootView.barHeight),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        tab.host = self
        panel.contentView = root
        panel.delegate = self
        root.field.delegate = self
        root.chip.onClick = { [weak self] in self?.toggleMode() }
        root.onToggleTemporary = { [weak self] in self?.toggleTemporary() }
        root.dragHandle.onDrag = { [weak self] in self?.wasDragged = true }
        installKeyMonitor()
        updatePreloadSetting()
    }

    private static func makeTab() -> ChatTab {
        let tab = ChatTab(record: TabRecord(id: UUID(), provider: .chatgpt,
                                           url: Provider.chatgpt.newChatURL.absoluteString, title: "Quick Chat"))
        tab.quickMode = true
        return tab
    }

    func updatePreloadSetting() {
        if Store.shared.state.settings.preloadQuickChat {
            guard tab.webView == nil else { return }
            let destination = Self.newChatURL(temporary: temporary)
            preloadedURL = destination
            tab.record.url = destination.absoluteString
            tab.onQuickPageCommit = { [weak self] loaded in
                if !loaded { self?.preloadedURL = nil }
            }
            root.setWebView(tab.ensureWebView())
        } else if preloadedURL != nil {
            preloadedURL = nil
            tab.onQuickPageCommit = nil
            tab.close()
        }
    }

    private static func newChatURL(temporary: Bool) -> URL {
        let home = Provider.chatgpt.newChatURL
        return temporary ? URL(string: "?temporary-chat=true", relativeTo: home)!.absoluteURL : home
    }

    // MARK: Show / hide

    func toggle() {
        if panel.isVisible && panel.isKeyWindow { hide() } else { show() }
    }

    func show() {
        let recent = Date().timeIntervalSince(lastActivity) < Self.continueWindow
        if !busy {
            let switchedType = mode == .new && temporary != conversationIsTemporary
            mode = (hasConversation && recent && !switchedType) ? .continue : .new
        }
        applyMode(animated: false)
        let screen = wasDragged ? panel.screen ?? currentScreen() : currentScreen()
        panel.setFrame(frameFor(size: root.preferredSize, screen: screen), display: false)
        panel.makeKeyAndOrderFront(nil)
        startReplyPreview()
        panel.makeFirstResponder(root.field)
        root.field.currentEditor()?.selectAll(nil)
    }

    func hide() {
        lastActivityIfConversation()
        stopReplyPolling()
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
        let width = min(size.width, vf.width)
        let height = min(size.height, vf.height)
        let top = wasDragged ? panel.frame.maxY : vf.maxY - (vf.height * 0.18).rounded()
        let left = wasDragged ? panel.frame.minX : (vf.midX - width / 2).rounded()
        return NSRect(x: min(max(vf.minX, left), vf.maxX - width),
                      y: min(max(vf.minY, top - height), vf.maxY - height),
                      width: width, height: height)
    }

    private func resizeToFit(animated: Bool) {
        guard panel.isVisible else { return }
        let f = frameFor(size: root.preferredSize, screen: panel.screen ?? currentScreen())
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
        guard !busy else { return }
        guard hasConversation else { root.chip.shake(); NSSound.beep(); return }
        mode = (mode == .new) ? .continue : .new
        applyMode(animated: true)
        if mode == .continue { startReplyPreview() } else { stopReplyPolling() }
    }

    private func toggleTemporary() {
        guard !busy else { return }
        stopReplyPolling()
        temporary = !displayedChatIsTemporary
        mode = .new
        applyMode(animated: true)
    }

    private func applyMode(animated: Bool) {
        let title = tab.record.title == "Quick Chat" || tab.record.title == "New chat" ? nil : tab.record.title
        root.chip.configure(mode: mode, available: hasConversation, temporary: displayedChatIsTemporary, conversationTitle: title)
        root.setTemporary(displayedChatIsTemporary)
        root.expanded = (mode == .continue && hasConversation) || busy
        root.field.placeholderString = mode == .continue && hasConversation ? "Ask a follow-up…" : "Ask ChatGPT anything…"
        root.setStatus(nil)
        root.needsLayout = true
        resizeToFit(animated: animated)
    }

    private func submit() {
        let text = root.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !busy else { return }
        let fresh = mode == .new || !hasConversation
        let isTemporary = displayedChatIsTemporary
        root.field.stringValue = ""
        busy = true
        applyMode(animated: true)

        beginAwaitingReply()
        guard fresh else {
            inject(text, fresh: false, temporary: isTemporary)
            return
        }

        let destination = Self.newChatURL(temporary: isTemporary)
        let preloaded = preloadedURL
        preloadedURL = nil
        hasConversation = false
        if preloaded == destination, tab.onQuickPageCommit != nil {
            tab.onQuickPageCommit = { [weak self] loaded in
                guard let self else { return }
                if loaded {
                    self.inject(text, fresh: true, temporary: isTemporary)
                } else {
                    self.loadNewChat(destination, text: text, temporary: isTemporary)
                }
            }
            return
        }
        guard let w = tab.webView, w.url?.host == destination.host else {
            loadNewChat(destination, text: text, temporary: isTemporary)
            return
        }
        let route = destination.path + (destination.query.map { "?" + $0 } ?? "")
        let start = CACurrentMediaTime()
        w.callAsyncJavaScript(Self.switchChatJS, arguments: ["route": route], in: nil, in: .page) { [weak self] result in
            guard let self else { return }
            if (try? result.get()) as? Bool == true {
                TestHooks.log(String(format: "quick chat: reused document in %.0f ms", (CACurrentMediaTime() - start) * 1000))
                self.inject(text, fresh: true, temporary: isTemporary)
            } else {
                TestHooks.log("quick chat: router unavailable, loading new chat")
                self.loadNewChat(destination, text: text, temporary: isTemporary)
            }
        }
    }

    private func loadNewChat(_ destination: URL, text: String, temporary: Bool) {
        tab.onQuickPageCommit = { [weak self] loaded in
            guard let self else { return }
            if loaded {
                self.inject(text, fresh: true, temporary: temporary)
            } else {
                self.finish("error", text: text, temporary: temporary)
            }
        }
        if let w = tab.webView {
            w.load(URLRequest(url: destination))
        } else {
            tab.record.url = destination.absoluteString
            root.setWebView(tab.ensureWebView())
        }
    }

    private static let messageSelector = "main [data-conversation-role], main [data-message-author-role]"
    private static let switchChatJS = """
    const messages = '\(messageSelector)';
    const editor = '.ProseMirror, #prompt-textarea';
    const previous = document.querySelector(messages);
    if (location.pathname + location.search === route) {
      return !previous; // inject waits for the editor while a preloaded page hydrates
    }
    history.pushState({}, '', route);
    window.dispatchEvent(new PopStateEvent('popstate', { state: {} }));
    const deadline = performance.now() + 1800;
    while (performance.now() < deadline) {
      if (document.querySelector(editor) && !document.querySelector(messages) &&
          !previous?.isConnected) return true;
      await new Promise(resolve => setTimeout(resolve, 25));
    }
    return false;
    """

    private static let injectJS = """
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    if (location.hostname !== 'chatgpt.com') return 'signin';
    const matchesNewChat = () => location.pathname === '/' &&
        (new URLSearchParams(location.search).get('temporary-chat') === 'true') === temporary;
    const hasMessages = () => !!document.querySelector('\(messageSelector)');
    if (fresh && (!matchesNewChat() || hasMessages())) return 'wrong-chat';
    let ed = null;
    for (let i = 0; i < 200 && !(ed = document.querySelector('.ProseMirror, #prompt-textarea')); i++) await sleep(75);
    if (!ed) return /auth|login/.test(location.href) || document.querySelector('[data-testid="login-button"]') ? 'signin' : 'no-editor';
    ed.focus();
    document.execCommand('selectAll', false, null);
    document.execCommand('insertText', false, text);
    // A page that loaded in the background may not take execCommand input; ProseMirror accepts a paste.
    if (!ed.innerText.trim()) {
      const data = new DataTransfer();
      data.setData('text/plain', text);
      ed.dispatchEvent(new ClipboardEvent('paste', { clipboardData: data, bubbles: true, cancelable: true }));
    }
    for (let i = 0; i < 60; i++) {
      const b = document.querySelector('button[data-testid="send-button"], button[aria-label^="Send"]');
      if (b && !b.disabled) {
        if (fresh && (!matchesNewChat() || hasMessages())) return 'wrong-chat';
        b.click();
        return 'ok';
      }
      await sleep(50);
    }
    return ed.innerText.trim() ? 'no-send' : 'no-input';
    """

    private func inject(_ text: String, fresh: Bool, temporary: Bool, retried: Bool = false) {
        guard let w = tab.webView else { finish("error", text: text, temporary: temporary); return }
        // Give the page keyboard focus so the editor accepts input; finish() hands focus back to the field.
        if panel.isKeyWindow { panel.makeFirstResponder(w) }
        w.callAsyncJavaScript(Self.injectJS, arguments: ["text": text, "fresh": fresh, "temporary": temporary],
                              in: nil, in: .page) { [weak self] result in
            guard let self else { return }
            let outcome: String
            switch result {
            case .success(let value): outcome = value as? String ?? "error"
            case .failure(let error): outcome = "error"; TestHooks.log("quick chat: inject threw \(error)")
            }
            TestHooks.log("quick chat: inject result \(outcome) (fresh: \(fresh), retried: \(retried), url: \(w.url?.absoluteString ?? "-"))")
            // A stale or half-hydrated page can refuse the prompt; one clean load usually fixes it.
            if outcome != "ok", outcome != "signin", !retried {
                let destination = fresh ? Self.newChatURL(temporary: temporary) : w.url
                if let destination {
                    self.tab.onQuickPageCommit = { [weak self] loaded in
                        guard let self else { return }
                        if loaded { self.inject(text, fresh: fresh, temporary: temporary, retried: true) }
                        else { self.finish("error", text: text, temporary: temporary) }
                    }
                    w.load(URLRequest(url: destination))
                    return
                }
            }
            self.finish(outcome, text: text, temporary: temporary)
        }
    }

    private func finish(_ result: String, text: String, temporary: Bool) {
        busy = false
        if result == "ok" {
            hasConversation = true
            conversationIsTemporary = temporary
            lastActivity = Date()
            mode = .continue
            applyMode(animated: true)
            startReplyPreview()
        } else {
            awaitingReply = false
            stopReplyPolling()
            root.showWeb()
            root.field.stringValue = text
            root.setStatus(result == "signin"
                ? "Sign in to ChatGPT first. Press ⌥1 to open it in PopChat."
                : "ChatGPT didn't accept the message. Press Return to retry.")
        }
        if panel.isKeyWindow { panel.makeFirstResponder(root.field) }
    }

    func updateReplyPreviewSetting() {
        if usesNativeReplies {
            replyIsRich = false
            startReplyPreview()
        } else {
            stopReplyPolling()
            if !awaitingReply { root.showWeb() }
        }
    }

    private func beginAwaitingReply() {
        stopReplyPolling()
        awaitingReply = true
        replyIsRich = false
        lastPreviewText = ""
        replyWaitStarted = Date()
        root.showLoading()
    }

    /// Polls the page only while the panel is visible and a reply is pending or (in native mode) streaming.
    private func startReplyPreview() {
        guard panel.isVisible, hasConversation, mode == .continue, replyTimer == nil else { return }
        guard awaitingReply || (usesNativeReplies && !replyIsRich) else { return }
        replyLastChanged = Date()
        refreshReplyPreview()
        replyTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.refreshReplyPreview()
        }
    }

    private func stopReplyPolling() {
        replyTimer?.invalidate()
        replyTimer = nil
        replyGeneration += 1
        replyReadInFlight = false
    }

    private static let replyJS = """
    (() => {
      const roots = [...document.querySelectorAll('main [data-markdown-text-style="assistant-message"], main [data-message-author-role="assistant"] .markdown')];
      const lastMessage = [...document.querySelectorAll('\(messageSelector)')].at(-1);
      const role = lastMessage?.dataset.conversationRole ?? lastMessage?.dataset.messageAuthorRole;
      const streaming = !!document.querySelector('button[data-testid="stop-button"], button[aria-label="Stop generating"], button[aria-label="Stop streaming"]');
      if (role !== 'assistant' || !roots.length) return { started: false, text: '', streaming, rich: false };
      const content = roots.at(-1);
      // The assistant region: climb until the next ancestor would also contain the user's prompt.
      let region = content;
      const user = '[data-user-message-bubble], [data-message-author-role="user"], [data-conversation-role="user"]';
      while (region.parentElement && region.parentElement.tagName !== 'MAIN' && !region.parentElement.querySelector(user)) region = region.parentElement;
      const control = 'button, [role="button"], [role="menuitem"]';
      const media = 'img, svg, canvas, video, audio, picture, iframe, object, embed, math, .katex, table, pre, figure, details, [role="img"], [role="grid"], [role="tablist"], [data-mcp-app-portal-target], [data-artifact-id]';
      const hasMedia = [...region.querySelectorAll(media)].some(n => !n.closest(control));
      const plainTags = new Set(['DIV', 'P', 'SPAN', 'BR', 'STRONG', 'B', 'EM', 'I', 'U', 'S', 'DEL', 'A', 'UL', 'OL', 'LI',
                                 'H1', 'H2', 'H3', 'H4', 'H5', 'H6', 'BLOCKQUOTE', 'HR', 'CODE', 'SUP', 'SUB', 'MARK']);
      const hasRichProse = [...content.querySelectorAll('*')].some(n => !plainTags.has(n.tagName));
      const proseBlocks = [...region.querySelectorAll('.markdown, [class*="MarkdownRoot-"]')].filter(n => !n.parentElement.closest('.markdown, [class*="MarkdownRoot-"]'));
      const rich = hasMedia || hasRichProse || proseBlocks.length > 1;
      return { started: true, text: rich ? '' : content.innerText.trim(), streaming, rich };
    })()
    """

    private func refreshReplyPreview() {
        guard !replyReadInFlight, let w = tab.webView else { return }
        replyReadInFlight = true
        let generation = replyGeneration
        w.evaluateJavaScript(Self.replyJS) { [weak self] result, _ in
            guard let self, self.replyGeneration == generation else { return }
            self.replyReadInFlight = false
            guard let reply = result as? [String: Any] else { return }
            let started = reply["started"] as? Bool == true
            let text = reply["text"] as? String ?? ""
            let streaming = reply["streaming"] as? Bool == true
            if reply["rich"] as? Bool == true { self.replyIsRich = true }
            if text != self.lastPreviewText {
                self.lastPreviewText = text
                self.replyLastChanged = Date()
            }
            let quietFor = Date().timeIntervalSince(self.replyLastChanged)

            if !started {
                // Still waiting for the first token. Give up hiding the page if it never comes.
                if Date().timeIntervalSince(self.replyWaitStarted) > 30 { self.revealWeb() }
                return
            }
            if !self.usesNativeReplies || self.replyIsRich {
                self.revealWeb()
                return
            }
            if !text.isEmpty {
                self.awaitingReply = false
                if self.root.showNative(text) { TestHooks.log("quick chat: rendered native reply") }
            }
            if !streaming && quietFor >= 1.5 && !text.isEmpty {
                TestHooks.log("quick chat: native reply settled")
                self.stopReplyPolling()
            } else if quietFor > 90 {
                self.stopReplyPolling()
            }
        }
    }

    private func revealWeb() {
        awaitingReply = false
        stopReplyPolling()
        guard root.showWeb() else { return }
        TestHooks.log("quick chat: revealed ChatGPT renderer (rich: \(replyIsRich))")
        // The page was covered while the reply started, so ChatGPT may not have followed it down.
        tab.webView?.evaluateJavaScript("""
        (() => {
          const host = document.querySelector('[data-mcp-app-scroll-host]') ??
            [...document.querySelectorAll('main *')].find(e => e.scrollHeight > e.clientHeight + 40 && /auto|scroll/.test(getComputedStyle(e).overflowY));
          host?.scrollTo({ top: host.scrollHeight });
        })()
        """)
    }

    /// Move the live conversation into a regular tab without a reload.
    func openAsTab() {
        guard !busy, hasConversation, let main else { NSSound.beep(); return }
        stopReplyPolling()
        awaitingReply = false
        root.showWeb()
        let moved = tab
        if moved.record.title == "Quick Chat" {
            moved.record.title = conversationIsTemporary ? "Temporary chat" : "ChatGPT"
        }
        tab = Self.makeTab()
        tab.host = self
        hasConversation = false
        mode = .new
        panel.orderOut(nil)
        main.adopt(moved)
        updatePreloadSetting()
    }

    // MARK: Keys

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertTab(_:)): toggleMode(); return true
        case #selector(NSResponder.insertBacktab(_:)): toggleTemporary(); return true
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
            if e.keyCode == UInt16(kVK_Tab) {
                if f.isEmpty { self.toggleMode(); return nil }
                if f == [.shift] { self.toggleTemporary(); return nil }
            }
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
        if tab === self.tab { root.chip.configure(mode: mode, available: hasConversation, temporary: displayedChatIsTemporary,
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
        isMovable = true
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

    let dragHandle = WindowDragHandle()
    var onToggleTemporary: (() -> Void)?
    private let temporaryButton = NSButton(title: "⇧⇥", target: nil, action: nil)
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
    private var nativeReply: NSTextView?

    /// Collapsing the panel keeps the current page attached for Continue.
    var expanded = false { didSet { separator.isHidden = !expanded
        footer.isHidden = !expanded; privacy.isHidden = !expanded; body.isHidden = !expanded } }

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
        body.layer?.backgroundColor = Self.bodyColor.cgColor

        footer.attributedStringValue = Self.hints([("↩", "ask"), ("⇥", "new / continue"), ("⌘↩", "open as tab"), ("esc", "close")])
        privacy.attributedStringValue = Self.privacyNote()
        privacy.alignment = .right

        status.font = .systemFont(ofSize: 13, weight: .medium)
        status.textColor = .secondaryLabelColor
        status.alignment = .center
        status.isHidden = true

        temporaryButton.bezelStyle = .roundRect
        temporaryButton.font = .systemFont(ofSize: 12)
        temporaryButton.target = self
        temporaryButton.action = #selector(toggleTemporaryClicked)

        for v in [dragHandle, logo, spinner, field, chip, temporaryButton, separator, body, footer, privacy, status] as [NSView] { addSubview(v) }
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

    private enum Presentation { case web, loading, native }
    private var presentation = Presentation.web
    private let loading = QuickLoadingView()

    /// Covers the page with an animation while ChatGPT loads and starts replying.
    func showLoading() {
        presentation = .loading
        nativeReply?.enclosingScrollView?.isHidden = true
        if loading.superview !== body {
            loading.frame = body.bounds
            loading.autoresizingMask = [.width, .height]
        }
        body.addSubview(loading, positioned: .above, relativeTo: nil)
        loading.isHidden = false
        loading.alphaValue = 1
        loading.start()
    }

    @discardableResult
    func showWeb() -> Bool {
        let changed = presentation != .web
        presentation = .web
        nativeReply?.enclosingScrollView?.isHidden = true
        hideLoading()
        return changed
    }

    /// Returns true the first time native text replaces the loading animation or the page.
    @discardableResult
    func showNative(_ text: String) -> Bool {
        if nativeReply == nil {
            let scroll = NSTextView.scrollableTextView()
            guard let reply = scroll.documentView as? NSTextView else { return false }
            reply.isEditable = false
            reply.isSelectable = true
            reply.textContainerInset = NSSize(width: 22, height: 18)
            reply.font = .systemFont(ofSize: 15)
            reply.textColor = NSColor(white: 0.93, alpha: 1)
            reply.drawsBackground = true
            reply.backgroundColor = Self.bodyColor
            scroll.drawsBackground = true
            scroll.backgroundColor = Self.bodyColor
            reply.setAccessibilityLabel("ChatGPT reply")
            scroll.frame = body.bounds
            scroll.autoresizingMask = [.width, .height]
            nativeReply = reply
        }
        guard let reply = nativeReply, let scroll = reply.enclosingScrollView else { return false }
        if scroll.superview !== body { body.addSubview(scroll, positioned: .above, relativeTo: webView) }
        let first = presentation != .native
        presentation = .native
        if reply.string != text {
            let para = NSMutableParagraphStyle()
            para.lineSpacing = 4
            para.paragraphSpacing = 8
            reply.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor(white: 0.93, alpha: 1), .paragraphStyle: para,
            ]))
            reply.scrollToEndOfDocument(nil)
        }
        scroll.isHidden = false
        hideLoading()
        return first
    }

    private func hideLoading() {
        guard !loading.isHidden, loading.superview != nil else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            loading.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.presentation != .loading else { return }
            self.loading.stop()
            self.loading.isHidden = true
        })
    }

    static let bodyColor = NSColor(srgbRed: 0.13, green: 0.13, blue: 0.13, alpha: 1)

    @objc private func toggleTemporaryClicked() { onToggleTemporary?() }

    func setTemporary(_ temporary: Bool) {
        let action = temporary ? "Switch to saved chat" : "Switch to temporary chat"
        temporaryButton.toolTip = action + " (Shift+Tab)"
        temporaryButton.setAccessibilityLabel(action)
        if temporary {
            privacy.attributedStringValue = Self.privacyNote()
        } else {
            privacy.stringValue = "Saved to ChatGPT history"
            privacy.font = .systemFont(ofSize: 11)
            privacy.textColor = .secondaryLabelColor
        }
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
        dragHandle.frame = NSRect(x: 0, y: barY + 17, width: 20, height: 30)
        logo.frame = NSRect(x: 20, y: barY + (Self.barHeight - 28) / 2, width: 28, height: 28)
        spinner.frame = NSRect(x: 26, y: barY + (Self.barHeight - 16) / 2, width: 16, height: 16)
        let chipSize = chip.fittingSize
        chip.frame = NSRect(x: b.width - chipSize.width - 16, y: barY + (Self.barHeight - chipSize.height) / 2,
                            width: chipSize.width, height: chipSize.height)
        temporaryButton.frame = NSRect(x: chip.frame.minX - 50, y: chip.frame.minY, width: 44, height: 26)
        let fieldH: CGFloat = 30
        field.frame = NSRect(x: 60, y: barY + (Self.barHeight - fieldH) / 2 - 1, width: temporaryButton.frame.minX - 60 - 8, height: fieldH)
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
        label.cell?.truncatesLastVisibleLine = true
        keycap.font = .systemFont(ofSize: 10.5, weight: .semibold)
        keycap.alignment = .center
        keycap.wantsLayer = true
        keycap.layer?.cornerRadius = 4
        keycap.layer?.borderWidth = 1
        icon.imageScaling = .scaleProportionallyDown
        for v in [icon, label, keycap] as [NSView] { addSubview(v) }
        setAccessibilityRole(.button)
        toolTip = "Tab switches between New and Continue. Shift+Tab switches between Temporary and Saved."
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(mode: QuickChatController.Mode, available: Bool, temporary: Bool, conversationTitle: String?) {
        let continuing = mode == .continue && available
        tint = continuing ? NSColor(srgbRed: 0.27, green: 0.84, blue: 0.62, alpha: 1) : NSColor.white
        let sym = continuing ? "arrow.turn.down.right" : "square.and.pencil"
        icon.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        icon.contentTintColor = tint.withAlphaComponent(0.9)
        if continuing, let t = conversationTitle, !t.isEmpty {
            label.stringValue = (temporary ? "Temporary" : "Saved") + " · " + t
        } else {
            label.stringValue = (continuing ? "Continue " : "New ") + (temporary ? "temporary chat" : "saved chat")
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

/// Three softly pulsing dots and a shimmer label. Animations run only while the view is shown.
final class QuickLoadingView: NSView {
    private let dots = (0..<3).map { _ in CALayer() }
    private let label = NSTextField(labelWithString: "Thinking")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = QuickRootView.bodyColor.cgColor
        for d in dots {
            d.backgroundColor = NSColor(white: 0.85, alpha: 1).cgColor
            d.cornerRadius = 5
            layer?.addSublayer(d)
        }
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = NSColor(white: 1, alpha: 0.45)
        label.alignment = .center
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel("Waiting for ChatGPT")
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let size: CGFloat = 10, gap: CGFloat = 10
        let total = size * 3 + gap * 2
        let y = bounds.midY + 6
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for (i, d) in dots.enumerated() {
            d.frame = CGRect(x: bounds.midX - total / 2 + CGFloat(i) * (size + gap), y: y, width: size, height: size)
        }
        CATransaction.commit()
        label.frame = NSRect(x: 0, y: y - 34, width: bounds.width, height: 18)
    }

    func start() {
        guard dots[0].animation(forKey: "pulse") == nil else { return }
        let now = CACurrentMediaTime()
        for (i, d) in dots.enumerated() {
            let pulse = CAKeyframeAnimation(keyPath: "transform.scale")
            pulse.values = [0.6, 1.0, 0.6]
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0.3, 1.0, 0.3]
            let group = CAAnimationGroup()
            group.animations = [pulse, fade]
            group.duration = 1.2
            group.repeatCount = .infinity
            group.beginTime = now + Double(i) * 0.16
            group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            d.add(group, forKey: "pulse")
        }
        let shimmer = CABasicAnimation(keyPath: "opacity")
        shimmer.fromValue = 0.55; shimmer.toValue = 1
        shimmer.duration = 0.9; shimmer.autoreverses = true; shimmer.repeatCount = .infinity
        label.wantsLayer = true
        label.layer?.add(shimmer, forKey: "shimmer")
    }

    func stop() {
        dots.forEach { $0.removeAllAnimations() }
        label.layer?.removeAllAnimations()
    }
}
