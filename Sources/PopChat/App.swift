import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var controller: HotWindowController!
    private var statusItem: NSStatusItem!
    private var settings: SettingsWindowController?

    func applicationDidFinishLaunching(_ n: Notification) {
        buildMainMenu()
        controller = HotWindowController()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "bubble.left.and.text.bubble.right",
                                           accessibilityDescription: "PopChat")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        if !controller.hotkeyRegistered { showHotkeyProblem() }
        if CommandLine.arguments.contains("--show") { controller.show() }
    }

    func applicationWillTerminate(_ n: Notification) {
        controller.saveNow()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        controller.show()
        return false
    }

    // Rebuilt every time it opens so the state is current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let st = Store.shared.state.settings
        let hk = st.hotkey.display
        let quickItem = NSMenuItem(title: "Quick Chat  (\(hk))", action: #selector(toggleQuick), keyEquivalent: "")
        quickItem.target = self
        menu.addItem(quickItem)
        let wk = st.windowHotkey.map { "  (\($0.display))" } ?? (st.providerHotkeys ? "  (⌥1–⌥4)" : "")
        let toggle = NSMenuItem(title: (controller.isShown ? "Hide PopChat" : "Show PopChat") + wk,
                                action: #selector(toggleWindow), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)
        if !controller.hotkeyRegistered {
            let warn = NSMenuItem(title: "⚠︎ \(hk) is taken by another app — change it in Settings", action: #selector(openSettings), keyEquivalent: "")
            warn.target = self
            menu.addItem(warn)
        }
        let newItem = NSMenuItem(title: "New Chat", action: nil, keyEquivalent: "")
        newItem.submenu = controller.newChatMenu()
        menu.addItem(newItem)
        menu.addItem(.separator())
        let s = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        s.target = self
        menu.addItem(s)
        menu.addItem(NSMenuItem(title: "Quit PopChat", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc func toggleWindow() { controller.toggle() }
    @objc func toggleQuick() { controller.quick.toggle() }

    @objc func openSettings() {
        if settings == nil { settings = SettingsWindowController(controller: controller) }
        settings?.present()
    }

    private func showHotkeyProblem() {
        NSLog("PopChat: global shortcut \(Store.shared.state.settings.hotkey.display) could not be registered")
    }

    private func buildMainMenu() {
        // Accessory apps never show this bar, but it gives ⌘C/⌘V/⌘Z/⌘A/⌘Q to the web views.
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(NSMenuItem(title: "Hide PopChat", action: #selector(toggleWindow), keyEquivalent: "h"))
        appMenu.items.last?.target = self
        appMenu.addItem(NSMenuItem(title: "Quit PopChat", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        let pm = NSMenuItem(title: "Paste and Match Style", action: #selector(NSTextView.pasteAsPlainText(_:)), keyEquivalent: "v")
        pm.keyEquivalentModifierMask = [.command, .option, .shift]
        edit.addItem(pm)
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        let find = NSMenuItem(title: "Find…", action: #selector(NSTextView.performFindPanelAction(_:)), keyEquivalent: "f")
        find.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
        edit.addItem(find)
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }
}

// MARK: - Settings

final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private weak var controller: HotWindowController?
    private let shortcutButton = NSButton(title: "", target: nil, action: nil)
    private let status = NSTextField(labelWithString: "")
    private let hideBox = NSButton(checkboxWithTitle: "Hide when I switch to another app", target: nil, action: nil)
    private let globalBox = NSButton(checkboxWithTitle: "⌥1–⌥4 from any app open ChatGPT, Claude, Gemini, Grok (press again to hide)", target: nil, action: nil)
    private let windowButton = NSButton(title: "", target: nil, action: nil)
    private let windowClear = NSButton(title: "Clear", target: nil, action: nil)
    private enum RecordTarget { case quick, window }
    private var recordTarget = RecordTarget.quick
    private let loginBox = NSButton(checkboxWithTitle: "Open PopChat at login", target: nil, action: nil)
    private let blockBox = NSButton(checkboxWithTitle: "Block trackers & analytics on chat sites (saves memory/CPU)", target: nil, action: nil)
    private let preloadQuickChatBox = NSButton(checkboxWithTitle: "Preload Quick Chat at launch (uses memory while idle)", target: nil, action: nil)
    private let nativeRepliesBox = NSButton(checkboxWithTitle: "Render plain Quick Chat replies as native text (experimental)", target: nil, action: nil)
    private let memoryPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private var recorder: Any?

    init(controller: HotWindowController) {
        self.controller = controller
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 450),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "PopChat Settings"
        window.isReleasedWhenClosed = false
        window.level = .modalPanel
        window.delegate = self

        let label = NSTextField(labelWithString: "Quick Chat:")
        shortcutButton.bezelStyle = .rounded
        shortcutButton.target = self
        shortcutButton.action = #selector(recordQuick)
        let windowLabel = NSTextField(labelWithString: "PopChat window:")
        windowButton.bezelStyle = .rounded
        windowButton.target = self
        windowButton.action = #selector(recordWindow)
        windowClear.bezelStyle = .rounded
        windowClear.target = self
        windowClear.action = #selector(clearWindowHotkey)
        for l in [label, windowLabel] { l.alignment = .right; l.widthAnchor.constraint(equalToConstant: 110).isActive = true }
        status.textColor = .systemRed
        status.font = .systemFont(ofSize: 11)
        status.lineBreakMode = .byWordWrapping
        status.maximumNumberOfLines = 3
        status.preferredMaxLayoutWidth = 420
        for b in [hideBox, globalBox, loginBox, blockBox, preloadQuickChatBox, nativeRepliesBox] { b.target = self; b.action = #selector(toggled(_:)) }
        memoryPopup.addItems(withTitles: MemoryMode.allCases.map(\.title))
        memoryPopup.target = self
        memoryPopup.action = #selector(memoryChanged)
        let memLabel = NSTextField(labelWithString: "Memory saver (never unloads a tab with a draft or a reply in progress):")
        memLabel.font = .systemFont(ofSize: 12)
        let row = NSStackView(views: [label, shortcutButton])
        let windowRow = NSStackView(views: [windowLabel, windowButton, windowClear])
        let help = NSTextField(wrappingLabelWithString:
            "Quick Chat: ↩ ask · ⇥ new / continue · ⇧⇥ temporary / saved · ⌘↩ open as a tab · esc close.\nIn the window: ⌃⇥ / ⌃⇧⇥ cycle conversations · ⌥⇧1–4 new chat · ⌘T new · ⌘L open URL · ⌘W close · ⌘1–9 select tab.")
        help.font = .systemFont(ofSize: 11)
        help.textColor = .secondaryLabelColor
        help.preferredMaxLayoutWidth = 420
        let stack = NSStackView(views: [row, windowRow, status, globalBox, hideBox, loginBox, blockBox, preloadQuickChatBox, nativeRepliesBox, memLabel, memoryPopup, help])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        window.contentView = stack
        refresh()
    }

    func present() {
        refresh()
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func refresh() {
        let s = Store.shared.state.settings
        shortcutButton.title = s.hotkey.display
        windowButton.title = s.windowHotkey?.display ?? "None (record…)"
        windowClear.isHidden = s.windowHotkey == nil
        hideBox.state = s.hideOnFocusLoss ? .on : .off
        globalBox.state = s.providerHotkeys ? .on : .off
        loginBox.state = SMAppService.mainApp.status == .enabled ? .on : .off
        blockBox.state = s.blockTrackers ? .on : .off
        preloadQuickChatBox.state = s.preloadQuickChat ? .on : .off
        nativeRepliesBox.state = s.nativeQuickReplies ? .on : .off
        memoryPopup.selectItem(at: MemoryMode.allCases.firstIndex(of: s.memoryMode) ?? 1)
        if controller?.hotkeyRegistered == false {
            status.stringValue = "\(s.hotkey.display) is already registered by another app (for example the ChatGPT desktop app's launcher). Pick another shortcut or change it there."
        } else {
            status.stringValue = ""
        }
    }

    @objc private func recordQuick() { record(.quick) }
    @objc private func recordWindow() { record(.window) }

    @objc private func clearWindowHotkey() {
        Store.shared.state.settings.windowHotkey = nil
        Store.shared.save()
        controller?.registerHotKeys()
        refresh()
    }

    private func record(_ target: RecordTarget) {
        recordTarget = target
        (target == .quick ? shortcutButton : windowButton).title = "Press a shortcut… (esc cancels)"
        if let r = recorder { NSEvent.removeMonitor(r) }
        recorder = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            if e.keyCode == 53 { self.stopRecording(); return nil }
            let mods = e.modifierFlags.intersection([.command, .option, .control])
            let isFKey = (96...122).contains(Int(e.keyCode))
            guard !mods.isEmpty || isFKey else { NSSound.beep(); return nil }
            if self.recordTarget == .quick { Store.shared.state.settings.hotkey = HotKeySpec(event: e) }
            else { Store.shared.state.settings.windowHotkey = HotKeySpec(event: e) }
            Store.shared.save()
            self.controller?.registerHotKeys()
            self.stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        if let r = recorder { NSEvent.removeMonitor(r) }
        recorder = nil
        refresh()
    }

    @objc private func toggled(_ sender: NSButton) {
        switch sender {
        case preloadQuickChatBox:
            Store.shared.state.settings.preloadQuickChat = sender.state == .on
            controller?.quick.updatePreloadSetting()
        case nativeRepliesBox:
            Store.shared.state.settings.nativeQuickReplies = sender.state == .on
            controller?.quick.updateReplyPreviewSetting()
        case hideBox: Store.shared.state.settings.hideOnFocusLoss = sender.state == .on
        case blockBox: Store.shared.state.settings.blockTrackers = sender.state == .on // applies to newly loaded tabs
        case globalBox:
            Store.shared.state.settings.providerHotkeys = sender.state == .on
            controller?.registerHotKeys()
        case loginBox:
            do {
                if sender.state == .on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                status.stringValue = "Login item: \(error.localizedDescription)"
            }
        default: break
        }
        Store.shared.save()
        refresh()
    }

    @objc private func memoryChanged() {
        Store.shared.state.settings.memoryMode = MemoryMode.allCases[memoryPopup.indexOfSelectedItem]
        Store.shared.save()
    }

    func windowWillClose(_ notification: Notification) { stopRecording() }
}
