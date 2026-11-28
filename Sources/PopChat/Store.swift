import AppKit
import Carbon.HIToolbox

struct HotKeySpec: Codable, Equatable {
    var keyCode: UInt32
    var carbonModifiers: UInt32

    static let `default` = HotKeySpec(keyCode: UInt32(kVK_Space), carbonModifiers: UInt32(optionKey))

    init(keyCode: UInt32, carbonModifiers: UInt32) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
    }

    init(event: NSEvent) {
        keyCode = UInt32(event.keyCode)
        var m: UInt32 = 0
        let f = event.modifierFlags
        if f.contains(.command) { m |= UInt32(cmdKey) }
        if f.contains(.option) { m |= UInt32(optionKey) }
        if f.contains(.control) { m |= UInt32(controlKey) }
        if f.contains(.shift) { m |= UInt32(shiftKey) }
        carbonModifiers = m
    }

    var display: String {
        var s = ""
        if carbonModifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if carbonModifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if carbonModifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if carbonModifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        return s + HotKeySpec.keyName(keyCode)
    }

    static func keyName(_ code: UInt32) -> String {
        let names: [Int: String] = [
            kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Escape: "⎋", kVK_Delete: "⌫",
            kVK_ANSI_Grave: "`", kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5",
            kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11",
            kVK_F12: "F12", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_LeftArrow: "←", kVK_RightArrow: "→",
        ]
        if let n = names[Int(code)] { return n }
        // Ask the current keyboard layout for the character.
        if let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
           let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) {
            let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
            var dead: UInt32 = 0
            var chars = [UniChar](repeating: 0, count: 4)
            var len = 0
            data.withUnsafeBytes { raw in
                let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress!
                UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                               OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &len, &chars)
            }
            if len > 0 { return String(utf16CodeUnits: chars, count: len).uppercased() }
        }
        return "Key\(code)"
    }
}

struct TabRecord: Codable, Equatable {
    var id: UUID
    var provider: Provider
    var url: String
    var title: String
}

struct AppSettings: Codable, Equatable {
    /// Quick Chat (Spotlight-style ChatGPT temporary chat).
    var hotkey: HotKeySpec = .default
    /// Optional show/hide shortcut for the main PopChat window (⌥1–⌥4 also open it).
    var windowHotkey: HotKeySpec?
    /// ⌥1–⌥4 from any app: ChatGPT, Claude, Gemini, Grok.
    var hideOnFocusLoss: Bool = true
    var providerHotkeys: Bool = true
    var animate: Bool = false
    var memoryMode: MemoryMode = .balanced
    var nativeQuickReplies = false
    var preloadQuickChat = false
    var blockTrackers: Bool = true

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hotkey = (try? c.decode(HotKeySpec.self, forKey: .hotkey)) ?? .default
        hideOnFocusLoss = (try? c.decode(Bool.self, forKey: .hideOnFocusLoss)) ?? true
        windowHotkey = try? c.decode(HotKeySpec.self, forKey: .windowHotkey)
        providerHotkeys = (try? c.decode(Bool.self, forKey: .providerHotkeys)) ?? true
        animate = (try? c.decode(Bool.self, forKey: .animate)) ?? false
        memoryMode = (try? c.decode(MemoryMode.self, forKey: .memoryMode)) ?? .balanced
        blockTrackers = (try? c.decode(Bool.self, forKey: .blockTrackers)) ?? true
        preloadQuickChat = (try? c.decode(Bool.self, forKey: .preloadQuickChat)) ?? false
        nativeQuickReplies = (try? c.decode(Bool.self, forKey: .nativeQuickReplies)) ?? false
    }
}

struct AppState: Codable {
    var tabs: [TabRecord] = []
    var selected: Int = 0
    var width: Double?
    var height: Double?
    var settings = AppSettings()
    var firstLaunchDone = false

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tabs = (try? c.decode([TabRecord].self, forKey: .tabs)) ?? []
        selected = (try? c.decode(Int.self, forKey: .selected)) ?? 0
        width = try? c.decode(Double.self, forKey: .width)
        height = try? c.decode(Double.self, forKey: .height)
        settings = (try? c.decode(AppSettings.self, forKey: .settings)) ?? AppSettings()
        firstLaunchDone = (try? c.decode(Bool.self, forKey: .firstLaunchDone)) ?? false
    }
}

/// Loads/saves `~/Library/Application Support/PopChat/state.json`. Writes are debounced.
final class Store {
    static let shared = Store()
    var state: AppState
    private var pending: DispatchWorkItem?

    let fileURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PopChat", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("state.json")
    }()

    private init() {
        if let data = try? Data(contentsOf: fileURL), let s = try? JSONDecoder().decode(AppState.self, from: data) {
            state = s
        } else {
            state = AppState()
        }
    }

    func save(immediately: Bool = false) {
        pending?.cancel()
        if immediately { write(); return }
        let item = DispatchWorkItem { [weak self] in self?.write() }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    private func write() {
        pending = nil
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(state) { try? data.write(to: fileURL, options: .atomic) }
    }
}
