import AppKit
import WebKit
import UniformTypeIdentifiers

protocol ChatTabHost: AnyObject {
    var hostWindow: NSWindow? { get }
    func dismissForExternalLink()
    func chatTabDidChange(_ tab: ChatTab)
    func chatTab(_ tab: ChatTab, openInNewTab url: URL)
}

enum WebConfig {
    static let processPool = WKProcessPool()

    /// The Safari version installed on this Mac, so sites (and Google sign-in) see a normal Safari UA.
    static let safariVersion: String = {
        let plist = URL(fileURLWithPath: "/Applications/Safari.app/Contents/Info.plist")
        if let d = NSDictionary(contentsOf: plist), let v = d["CFBundleShortVersionString"] as? String { return v }
        return "18.0"
    }()

    /// Calls a private boolean WKPreferences setter if this WebKit has it (no-op otherwise).
    static func setPrivatePreference(_ prefs: WKPreferences, _ selectorName: String, _ value: Bool) {
        let sel = NSSelectorFromString(selectorName)
        guard prefs.responds(to: sel), let m = class_getInstanceMethod(type(of: prefs), sel) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(method_getImplementation(m), to: Setter.self)(prefs, sel, value)
    }

    static func make() -> WKWebViewConfiguration {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .default() // persistent cookies/localStorage in ~/Library/WebKit/<bundle id>
        c.processPool = processPool
        c.applicationNameForUserAgent = "Version/\(safariVersion) Safari/605.1.15"
        c.preferences.javaScriptCanOpenWindowsAutomatically = true
        c.preferences.isElementFullscreenEnabled = true
        c.mediaTypesRequiringUserActionForPlayback = []
        c.allowsAirPlayForMediaPlayback = true
        c.defaultWebpagePreferences.allowsContentJavaScript = true
        c.defaultWebpagePreferences.preferredContentMode = .desktop
        if Store.shared.state.settings.blockTrackers { ContentBlocker.apply(to: c) }
        return c
    }
}

/// One conversation: a record (persisted) plus a lazily created WKWebView that lives until the tab closes.
final class ChatTab: NSObject {
    var record: TabRecord
    private(set) var webView: WKWebView?
    /// When this tab was last on screen (used by the memory saver).
    var lastViewed = Date()
    /// Quick Chat's background ChatGPT page: sidebar/header hidden, composer moved off-screen
    /// (PopChat's own input bar drives it).
    var quickMode = false
    weak var host: ChatTabHost?
    private var observations: [NSKeyValueObservation] = []
    private var titleProbe: DispatchWorkItem?
    private let shared = SharedWebDelegate.shared

    init(record: TabRecord) {
        self.record = record
        super.init()
    }

    var provider: Provider { record.provider }
    var isLoaded: Bool { webView != nil }

    func ensureWebView() -> WKWebView {
        if let w = webView { return w }
        let config = WebConfig.make()
        if quickMode {
            // Let the warm Quick Chat page finish loading while its panel is hidden. WebKit normally
            // throttles/suspends hidden pages, which made the first question wait seconds for the composer.
            WebConfig.setPrivatePreference(config.preferences, "_setHiddenPageDOMTimerThrottlingEnabled:", false)
            WebConfig.setPrivatePreference(config.preferences, "_setPageVisibilityBasedProcessSuppressionEnabled:", false)
            config.userContentController.addUserScript(WKUserScript(source: QuickStyle.script, injectionTime: .atDocumentEnd,
                                                                    forMainFrameOnly: true))
        }
        let w = WKWebView(frame: .zero, configuration: config)
        w.navigationDelegate = self
        w.uiDelegate = self
        w.allowsBackForwardNavigationGestures = true
        w.allowsMagnification = true
        w.isInspectable = true
        w.autoresizingMask = [.width, .height]
        observations = [
            w.observe(\.url, options: [.new]) { [weak self] _, _ in self?.urlOrTitleChanged() },
            w.observe(\.title, options: [.new]) { [weak self] _, _ in self?.urlOrTitleChanged() },
        ]
        webView = w
        let url = URL(string: record.url) ?? record.provider.newChatURL
        w.load(URLRequest(url: url))
        return w
    }

    /// Turns the Quick Chat page back into a normal ChatGPT page (used when it moves into a tab).
    func exitQuickMode() {
        quickMode = false
        webView?.configuration.userContentController.removeAllUserScripts()
        webView?.evaluateJavaScript(QuickStyle.removeScript, completionHandler: nil)
    }

    func close() {
        observations.removeAll()
        titleProbe?.cancel()
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView = nil
    }

    private func urlOrTitleChanged() {
        guard let w = webView else { return }
        var changed = false
        if let url = w.url, let p = Provider.detect(url) {
            // Only conversation pages on the provider's own host are worth saving (not login/redirect pages).
            if record.url != url.absoluteString {
                let oldURL = URL(string: record.url)
                record.url = url.absoluteString
                changed = true
                if oldURL?.path != url.path {
                    // Navigated to a different conversation: drop the old label until a new one arrives.
                    record.title = p.isNewChatPath(url) ? "New chat" : p.displayName
                }
            }
            if record.provider != p { record.provider = p; changed = true }
        }
        if let t = record.provider.cleanTitle(w.title), t != record.title {
            record.title = t
            changed = true
        } else if record.provider.cleanTitle(w.title) == nil, let url = w.url, record.provider.isNewChatPath(url),
                  record.title != "New chat" {
            record.title = "New chat"
            changed = true
        } else if record.provider == .gemini || record.provider == .grok {
            scheduleTitleProbe()
        }
        if changed { host?.chatTabDidChange(self) }
    }

    /// Gemini (and sometimes Grok) keep a generic document.title; read the conversation title from the page.
    private func scheduleTitleProbe() {
        titleProbe?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.probeTitle(attempt: 0) }
        titleProbe = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    private func probeTitle(attempt: Int) {
        guard let w = webView, let url = w.url, !record.provider.isNewChatPath(url) else { return }
        let js = """
        (() => {
          const t = s => { const e = document.querySelector(s); return e ? (e.innerText || e.textContent || '').trim() : ''; };
          return t('[data-test-id="conversation-title"]')
            || t('.conversation-title-container')
            || t('.conversation.selected .conversation-title')
            || t('[aria-current="page"] .conversation-title')
            || t('a[aria-current="page"]')
            || t('a.active [class*="title"]')
            || '';
        })()
        """
        w.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self else { return }
            let s = (result as? String)?.split(separator: "\n").first.map(String.init)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            if let t = self.record.provider.cleanTitle(s), t.count < 120 {
                if t != self.record.title { self.record.title = t; self.host?.chatTabDidChange(self) }
            } else if attempt < 4 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.probeTitle(attempt: attempt + 1) }
            }
        }
    }
}

// MARK: - Navigation

extension ChatTab: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(shared.policy(for: action, in: webView, host: host, tab: self))
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(response.canShowMIMEType ? .allow : .download)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = shared
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = shared
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        urlOrTitleChanged()
    }
}

// MARK: - UI (popups, file pickers, alerts, mic/camera)

extension ChatTab: WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        shared.createPopup(configuration: configuration, action: action, host: host, tab: self)
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        shared.runOpenPanel(parameters, window: webView.window, completion: completionHandler)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        shared.alert(message, window: webView.window, buttons: ["OK"]) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        shared.alert(message, window: webView.window, buttons: ["OK", "Cancel"]) { completionHandler($0 == 0) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        shared.prompt(prompt, defaultText: defaultText, window: webView.window, completion: completionHandler)
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.prompt)
    }
}

// MARK: - Shared behaviour for tabs and sign-in popups

final class SharedWebDelegate: NSObject, WKDownloadDelegate {
    static let shared = SharedWebDelegate()
    private var popups: Set<PopupWindow> = []

    private func openExternally(_ url: URL, host: ChatTabHost?) {
        host?.dismissForExternalLink()
        NSWorkspace.shared.open(url)
    }

    func policy(for action: WKNavigationAction, in webView: WKWebView, host: ChatTabHost?,
                tab: ChatTab?) -> WKNavigationActionPolicy {
        if action.shouldPerformDownload { return .download }
        guard let url = action.request.url else { return .allow }
        let scheme = url.scheme?.lowercased() ?? ""
        if !["http", "https", "about", "blob", "data", "file"].contains(scheme) {
            openExternally(url, host: host) // mailto:, tel:, app links…
            return .cancel
        }
        let isMainFrame = action.targetFrame?.isMainFrame ?? true
        // User clicked a link that leaves the chat sites: hand it to the default browser (Cra).
        if isMainFrame, action.navigationType == .linkActivated, !LinkPolicy.staysInApp(url) {
            openExternally(url, host: host)
            return .cancel
        }
        // ⌘-click on a conversation link → open as another PopChat tab.
        if isMainFrame, action.navigationType == .linkActivated, action.modifierFlags.contains(.command),
           Provider.detect(url) != nil, let tab, let host {
            host.chatTab(tab, openInNewTab: url)
            return .cancel
        }
        return .allow
    }

    func createPopup(configuration: WKWebViewConfiguration, action: WKNavigationAction, host: ChatTabHost?,
                     tab: ChatTab?) -> WKWebView? {
        let url = action.request.url
        if let url, url.scheme?.hasPrefix("http") == true {
            if !LinkPolicy.staysInApp(url) {
                openExternally(url, host: host) // target=_blank citation/source links
                return nil
            }
            if action.navigationType == .linkActivated, Provider.detect(url) != nil, let tab, let host {
                host.chatTab(tab, openInNewTab: url) // "open chat in new tab"
                return nil
            }
        }
        // Everything else (OAuth / Google sign-in popups, about:blank windows) gets a real in-app popup
        // that shares the opener's process, cookies and window.opener.
        let popup = PopupWindow(configuration: configuration, parent: host?.hostWindow)
        popups.insert(popup)
        popup.onClose = { [weak self, weak popup] in if let popup { self?.popups.remove(popup) } }
        return popup.webView
    }

    func runOpenPanel(_ parameters: WKOpenPanelParameters, window: NSWindow?, completion: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        if let window {
            panel.beginSheetModal(for: window) { completion($0 == .OK ? panel.urls : nil) }
        } else {
            completion(panel.runModal() == .OK ? panel.urls : nil)
        }
    }

    func alert(_ message: String, window: NSWindow?, buttons: [String], completion: @escaping (Int) -> Void) {
        let a = NSAlert()
        a.messageText = message
        buttons.forEach { a.addButton(withTitle: $0) }
        let done: (NSApplication.ModalResponse) -> Void = { completion($0.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue) }
        if let window { a.beginSheetModal(for: window, completionHandler: done) } else { done(a.runModal()) }
    }

    func prompt(_ message: String, defaultText: String?, window: NSWindow?, completion: @escaping (String?) -> Void) {
        let a = NSAlert()
        a.messageText = message
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = defaultText ?? ""
        a.accessoryView = field
        let done: (NSApplication.ModalResponse) -> Void = { completion($0 == .alertFirstButtonReturn ? field.stringValue : nil) }
        if let window { a.beginSheetModal(for: window, completionHandler: done) } else { done(a.runModal()) }
    }

    // Downloads (generated images, files) go to ~/Downloads.
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let base = (suggestedFilename as NSString).deletingPathExtension
        let ext = (suggestedFilename as NSString).pathExtension
        var dest = dir.appendingPathComponent(suggestedFilename)
        var n = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
            n += 1
        }
        completionHandler(dest)
    }

    func downloadDidFinish(_ download: WKDownload) {
        NSSound(named: "Glass")?.play()
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        NSLog("PopChat download failed: \(error)")
    }
}

/// A plain titled window for sign-in popups (Google, Apple, X…). Closes itself when the page calls window.close().
final class PopupWindow: NSObject, WKUIDelegate, WKNavigationDelegate, NSWindowDelegate {
    let webView: WKWebView
    let window: NSWindow
    var onClose: (() -> Void)?

    init(configuration: WKWebViewConfiguration, parent: NSWindow?) {
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 680), configuration: configuration)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 680),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.contentView = webView
        window.delegate = self
        window.level = .modalPanel
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.title = "Sign in"
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.isInspectable = true
        if let parent {
            let pf = parent.frame
            window.setFrameOrigin(NSPoint(x: pf.midX - 260, y: pf.maxY - 720))
        } else {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        titleObs = webView.observe(\.title) { [weak self] w, _ in
            if let t = w.title, !t.isEmpty { self?.window.title = t }
        }
    }

    private var titleObs: NSKeyValueObservation?

    func webViewDidClose(_ webView: WKWebView) {
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        titleObs = nil
        webView.stopLoading()
        onClose?()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(SharedWebDelegate.shared.policy(for: action, in: webView, host: nil, tab: nil))
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        SharedWebDelegate.shared.createPopup(configuration: configuration, action: action, host: nil, tab: nil)
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        SharedWebDelegate.shared.runOpenPanel(parameters, window: window, completion: completionHandler)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        SharedWebDelegate.shared.alert(message, window: window, buttons: ["OK"]) { _ in completionHandler() }
    }
}
