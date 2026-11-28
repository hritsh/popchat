import Foundation
import Security
import WebKit

/// WebKit encrypts the CryptoKeys that sites store in IndexedDB with a "master key". By default it keeps
/// that key in the login keychain, and macOS asks for the keychain password whenever the app's code
/// signature changes (every rebuild of a locally signed app). While that prompt waits, pages that use
/// WebCrypto (ChatGPT) stall. PopChat supplies its own key instead, stored in a 0600 file next to
/// the rest of its website data, so the keychain is never touched.
enum WebCryptoKey {
    static let data: Data? = {
        let fm = FileManager.default
        guard let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("PopChat", isDirectory: true) else { return nil }
        let url = dir.appendingPathComponent("webcrypto-master.key")
        if let existing = try? Data(contentsOf: url), existing.count == 16 { return existing }
        var bytes = [UInt8](repeating: 0, count: 16) // AES-128, the size WebKit generates itself
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let key = Data(bytes)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        guard fm.createFile(atPath: url.path, contents: key, attributes: [.posixPermissions: 0o600]) else { return nil }
        return key
    }()
}

/// WKNavigationDelegatePrivate hooks; WebKit calls these instead of reading the keychain.
extension ChatTab {
    @objc(_webCryptoMasterKeyForWebView:completionHandler:)
    func webCryptoMasterKey(for webView: WKWebView, completionHandler: @escaping (Data?) -> Void) {
        completionHandler(WebCryptoKey.data)
    }

    @objc(_webCryptoMasterKeyForWebView:)
    func webCryptoMasterKey(for webView: WKWebView) -> Data? { WebCryptoKey.data }
}

extension PopupWindow {
    @objc(_webCryptoMasterKeyForWebView:completionHandler:)
    func webCryptoMasterKey(for webView: WKWebView, completionHandler: @escaping (Data?) -> Void) {
        completionHandler(WebCryptoKey.data)
    }

    @objc(_webCryptoMasterKeyForWebView:)
    func webCryptoMasterKey(for webView: WKWebView) -> Data? { WebCryptoKey.data }
}
