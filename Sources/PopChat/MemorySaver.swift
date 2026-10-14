import AppKit
import WebKit

enum MemoryMode: String, Codable, CaseIterable {
    case off, balanced, maximum

    var title: String {
        switch self {
        case .off: return "Off: keep every conversation loaded"
        case .balanced: return "Balanced: unload after 5 min in the background, keep ≤ 3 loaded"
        case .maximum: return "Maximum: unload after 1 min, keep only the current one"
        }
    }
    var idleSeconds: TimeInterval { self == .maximum ? 60 : 300 }
    var maxLive: Int { self == .maximum ? 1 : 3 }
}

/// Unloads background conversations (their WebContent process exits) and reloads them from the saved URL
/// when you come back. Never unloads the current tab, a tab with an unsent draft, a reply still streaming,
/// or playing audio/video.
final class MemorySaver {
    private var timer: Timer?
    private weak var controller: HotWindowController?

    static let busyCheckJS = """
    (() => {
      // Only real, visible inputs (sites keep hidden measuring textareas around).
      const eds = [...document.querySelectorAll('textarea, [contenteditable="true"], input[type="text"]')]
        .filter(e => e.offsetWidth > 40 && e.offsetHeight > 8 && getComputedStyle(e).visibility !== 'hidden'
                     && !e.closest('[aria-hidden="true"]'));
      const draft = eds.some(e => (((e.value !== undefined ? e.value : e.innerText) || '').trim().length > 0));
      const streaming = !!document.querySelector('[data-testid="stop-button"], button[aria-label*="stop" i], button[aria-label*="Stop" i]');
      const media = [...document.querySelectorAll('audio, video')].some(m => !m.paused);
      return draft || streaming || media;
    })()
    """

    init(controller: HotWindowController) {
        self.controller = controller
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.sweep() }
        timer?.tolerance = 10 // let macOS coalesce wake-ups
    }

    func sweep() {
        guard let c = controller else { return }
        let mode = Store.shared.state.settings.memoryMode
        guard mode != .off else { return }
        let current = c.currentTab
        // Background tabs, least recently viewed first.
        let candidates = c.tabs.filter { $0.isLoaded && $0 !== current && Date().timeIntervalSince($0.lastViewed) >= 20 }
            .sorted { $0.lastViewed < $1.lastViewed }
        guard !candidates.isEmpty else { return }
        var busy: [ObjectIdentifier: Bool] = [:]
        let group = DispatchGroup()
        for tab in candidates {
            guard let w = tab.webView else { continue }
            group.enter()
            w.evaluateJavaScript(MemorySaver.busyCheckJS) { result, _ in
                busy[ObjectIdentifier(tab)] = (result as? Bool) ?? true // unknown → keep it
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak c] in
            guard let c else { return }
            var live = c.tabs.filter(\.isLoaded).count
            for tab in candidates where tab.isLoaded && tab !== c.currentTab && busy[ObjectIdentifier(tab)] == false {
                let idle = Date().timeIntervalSince(tab.lastViewed)
                guard idle >= mode.idleSeconds || live > mode.maxLive else { continue }
                TestHooks.log("memory saver: unloaded \(tab.record.title) (idle \(Int(idle))s, live \(live))")
                c.unload(tab)
                live -= 1
            }
        }
    }
}

/// Blocks third-party analytics / session-replay / ad scripts on the chat sites. Saves memory, CPU and
/// network without touching anything the sites need to work (sign-in, feature flags, uploads).
enum ContentBlocker {
    static let blockedDomains = [
        "google-analytics.com", "googletagmanager.com", "doubleclick.net", "googleadservices.com",
        "googlesyndication.com", "segment.io", "segment.com", "intercom.io", "intercomcdn.com",
        "sentry.io", "browser-intake-datadoghq.com", "browser-intake-us5-datadoghq.com", "datadoghq-browser-agent.com",
        "hotjar.com", "fullstory.com", "amplitude.com", "mixpanel.com", "clarity.ms", "heapanalytics.com",
        "connect.facebook.net", "bat.bing.com", "snap.licdn.com", "ads.linkedin.com", "static.cloudflareinsights.com",
        "js.hs-scripts.com", "js.hs-analytics.net", "cdn.mxpnl.com", "analytics.tiktok.com", "ads-twitter.com",
        "static.ads-twitter.com", "s.yimg.com", "cdn.cookielaw.org", "cdn.onetrust.com",
    ]

    static var ruleList: WKContentRuleList?
    private static var waiting: [(WKContentRuleList) -> Void] = []

    static func load() {
        let rules = blockedDomains.map { d -> [String: Any] in
            // Swift "\\." is a regex-escaped dot; JSONSerialization escapes the backslash for us.
            let escaped = d.replacingOccurrences(of: ".", with: "\\.")
            return ["trigger": ["url-filter": "^https?://([^/]+\\.)?" + escaped + "[:/]"], "action": ["type": "block"]]
        }
        let json = String(data: try! JSONSerialization.data(withJSONObject: rules), encoding: .utf8)!
        let id = "popchat-blocker-v1-\(blockedDomains.count)"
        WKContentRuleListStore.default()?.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json) { list, error in
            if let error { NSLog("PopChat content blocker failed: \(error)") }
            TestHooks.log("content blocker: \(list != nil ? "compiled \(blockedDomains.count) rules" : "FAILED \(String(describing: error))")")
            guard let list else { return }
            ruleList = list
            waiting.forEach { $0(list) }
            waiting = []
        }
    }

    static func apply(to config: WKWebViewConfiguration) {
        if let ruleList { config.userContentController.add(ruleList); return }
        waiting.append { [weak ucc = config.userContentController] in ucc?.add($0) }
    }
}
