import AppKit

/// The chat sites PopChat knows about. `web` is a fallback for any other URL a user pastes.
enum Provider: String, Codable, CaseIterable {
    case chatgpt, claude, gemini, grok, web

    static let chatProviders: [Provider] = [.chatgpt, .claude, .gemini, .grok]

    var displayName: String {
        switch self {
        case .chatgpt: return "ChatGPT"
        case .claude: return "Claude"
        case .gemini: return "Gemini"
        case .grok: return "Grok"
        case .web: return "Web"
        }
    }

    var newChatURL: URL {
        switch self {
        case .chatgpt: return URL(string: "https://chatgpt.com/")!
        case .claude: return URL(string: "https://claude.ai/new")!
        case .gemini: return URL(string: "https://gemini.google.com/app")!
        case .grok: return URL(string: "https://grok.com/")!
        case .web: return URL(string: "about:blank")!
        }
    }

    var color: NSColor {
        switch self {
        case .chatgpt: return NSColor(srgbRed: 0.06, green: 0.64, blue: 0.50, alpha: 1)
        case .claude: return NSColor(srgbRed: 0.85, green: 0.47, blue: 0.34, alpha: 1)
        case .gemini: return NSColor(srgbRed: 0.30, green: 0.52, blue: 0.96, alpha: 1)
        case .grok: return NSColor(white: 0.85, alpha: 1)
        case .web: return NSColor.systemGray
        }
    }

    /// Hosts that belong to the provider itself (a tab's saved URL must be on one of these).
    var homeHosts: [String] {
        switch self {
        case .chatgpt: return ["chatgpt.com", "chat.openai.com"]
        case .claude: return ["claude.ai"]
        case .gemini: return ["gemini.google.com"]
        case .grok: return ["grok.com"]
        case .web: return []
        }
    }

    static func detect(_ url: URL?) -> Provider? {
        guard let host = url?.host?.lowercased() else { return nil }
        for p in chatProviders where p.homeHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return p
        }
        return nil
    }

    /// Paths that mean "fresh chat, no conversation yet".
    func isNewChatPath(_ url: URL) -> Bool {
        let path = url.path
        switch self {
        case .chatgpt: return path == "/" || path.isEmpty
        case .claude: return path == "/new" || path == "/" || path.isEmpty
        case .gemini: return path == "/app" || path == "/" || path.isEmpty
        case .grok: return path == "/" || path.isEmpty
        case .web: return false
        }
    }

    /// Turns a page title into a tab label, or nil when the title is just the site name.
    func cleanTitle(_ raw: String?) -> String? {
        guard var t = raw?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(["\u{200E}", "\u{200F}"])), !t.isEmpty else { return nil }
        for suffix in [" - Claude", " | Claude", " - ChatGPT", " | ChatGPT", " - Gemini", " | Gemini",
                       " - Grok", " | Grok", " – Grok", " – Claude"] where t.hasSuffix(suffix) {
            t = String(t.dropLast(suffix.count))
        }
        let generic: Set<String> = ["chatgpt", "claude", "gemini", "google gemini", "grok", "new chat",
                                    "new conversation", "new session", "x", "sign in", "log in", "login", "just a moment...",
                                    "‎gemini - direct access to google ai", "gemini - direct access to google ai"]
        if generic.contains(t.lowercased()) || t.lowercased().hasPrefix("sign in") { return nil }
        if t.hasPrefix("http://") || t.hasPrefix("https://") { return nil }
        let lower = t.lowercased()
        for name in ["chatgpt", "claude", "gemini", "grok"] where lower.hasPrefix(name + ":") || lower.hasPrefix(name + " -") || lower.hasPrefix(name + " |") {
            return nil // marketing titles like "ChatGPT: Chat, Work, Create"
        }
        return t
    }
}

/// Decides which URLs stay inside PopChat (provider pages + sign-in flows) and which go to the default browser.
enum LinkPolicy {
    private static let inAppHosts: [String] = [
        // providers
        "chatgpt.com", "chat.openai.com", "openai.com", "oaiusercontent.com",
        "claude.ai", "claude.com", "anthropic.com",
        "gemini.google.com",
        "grok.com", "x.ai",
        // sign-in & account flows
        "accounts.google.com", "accounts.youtube.com", "myaccount.google.com", "consent.google.com",
        "gds.google.com", "ogs.google.com", "accounts.google.co.in",
        "appleid.apple.com", "idmsa.apple.com",
        "login.live.com", "login.microsoftonline.com", "account.live.com",
        "challenges.cloudflare.com",
        "checkout.stripe.com", "billing.stripe.com", "js.stripe.com",
    ]

    static func staysInApp(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return true }
        if scheme == "about" || scheme == "blob" || scheme == "data" { return true }
        guard scheme == "http" || scheme == "https", let host = url.host?.lowercased() else { return false }
        if inAppHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return true }
        // X/Twitter only for its login/OAuth pages (Grok sign-in), not for post links in answers.
        if host == "x.com" || host == "twitter.com" || host.hasSuffix(".x.com") || host.hasSuffix(".twitter.com") {
            let p = url.path.lowercased()
            return p.hasPrefix("/i/oauth") || p.hasPrefix("/i/flow") || p.hasPrefix("/login") ||
                p.hasPrefix("/oauth") || p.hasPrefix("/i/api") || p.hasPrefix("/account/")
        }
        return false
    }
}
