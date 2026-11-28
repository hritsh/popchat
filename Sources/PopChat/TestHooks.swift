import AppKit

/// Only active when launched with `--test <file>`: on the distributed notification "app.popchat.dump"
/// PopChat writes its window/tab state to <file> as JSON. Used for scripted GUI verification.
enum TestHooks {
    static var lastShowMs: Double = 0
    static var dumpPath: String? = {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--test"), i + 1 < a.count else { return nil }
        return a[i + 1]
    }()

    static func log(_ msg: String) {
        guard let path = dumpPath else { return }
        let line = "\(Date().timeIntervalSince1970) \(msg)\n"
        if let h = FileHandle(forWritingAtPath: path + ".log") { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile() }
        else { try? line.write(toFile: path + ".log", atomically: true, encoding: .utf8) }
    }

    static func install(_ c: HotWindowController) {
        guard let path = dumpPath else { return }
        DistributedNotificationCenter.default().addObserver(forName: .init("app.popchat.dump"), object: nil, queue: .main) { _ in
            let d: [String: Any] = [
                "visible": c.window.isVisible,
                "key": c.window.isKeyWindow,
                "appActive": NSApp.isActive,
                "frontmost": NSWorkspace.shared.frontmostApplication?.localizedName ?? "",
                "selected": c.selected,
                "quick": ["visible": c.quick.panel.isVisible, "key": c.quick.panel.isKeyWindow, "frame": NSStringFromRect(c.quick.panel.frame),
                          "hasConversation": c.quick.hasConversation, "temporary": c.quick.displayedChatIsTemporary, "mode": c.quick.mode == .new ? "new" : "continue",
                          "url": c.quick.tab.webView?.url?.absoluteString ?? "", "title": c.quick.tab.record.title],
                "lastShowMs": lastShowMs,
                "firstResponder": String(describing: type(of: c.window.firstResponder as Any)),
                "tabs": c.tabs.map { ["title": $0.record.title, "url": $0.record.url, "provider": $0.provider.rawValue,
                                      "loaded": $0.isLoaded, "pid": ($0.webView?.value(forKey: "_webProcessIdentifier") as? Int) ?? 0, "liveURL": $0.webView?.url?.absoluteString ?? ""] },
            ]
            if let data = try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        // Select tab N (read from <file>.tab) without keystrokes
        DistributedNotificationCenter.default().addObserver(forName: .init("app.popchat.select"), object: nil, queue: .main) { _ in
            if let n = (try? String(contentsOfFile: path + ".tab", encoding: .utf8)).flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) {
                c.select(n)
            }
        }
        // Evaluate JS (read from <file>.js) in the selected tab; result goes to <file>.out
        DistributedNotificationCenter.default().addObserver(forName: .init("app.popchat.eval"), object: nil, queue: .main) { _ in
            let idx = (try? String(contentsOfFile: path + ".tab", encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            let tab = idx == -1 ? c.quick.tab : (idx.flatMap { c.tabs.indices.contains($0) ? c.tabs[$0] : nil } ?? c.currentTab)
            guard let js = try? String(contentsOfFile: path + ".js", encoding: .utf8), let w = tab?.webView else { return }
            w.evaluateJavaScript(js) { r, e in
                let out = e.map { "ERROR: \($0)" } ?? String(describing: r ?? "nil")
                try? out.write(toFile: path + ".out", atomically: true, encoding: .utf8)
            }
        }
    }
}
