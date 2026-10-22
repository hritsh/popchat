# PopChat

A drop-down (iTerm2-style hotkey window) for the real ChatGPT, Claude, Gemini and Grok websites, one conversation per tab.
Native Swift/AppKit + the system WebKit. No Electron, no API keys. The app binary is under 1 MB.

## Install / run
- Prebuilt: `~/Applications/PopChat.app` (Apple Silicon). Open it; a menu-bar icon appears (no Dock icon).
- From source: `./build.sh`, which produces `build/PopChat.app` (needs Xcode / Swift 5.9+, macOS 14+).
  Regenerate the icon with `swift tools/make_icon.swift`.
- First run: sign in on each tab. Sessions persist in `~/Library/WebKit/app.popchat.PopChat`.
  macOS may ask once for keychain access to "WebCrypto master key": click **Always Allow**.
  It asks again after each *rebuild*, because ad-hoc-signed apps are identified by hash.
- Open at login: Settings (menu-bar icon → Settings…).

## Keys
| Key | Action |
|---|---|
| ⌥Space (configurable) | show / hide from any app; hiding returns focus to the previous app |
| ⌃⇥ / ⌃⇧⇥ | next / previous conversation (wraps; works while typing) |
| ⌥1 ⌥2 ⌥3 ⌥4 | jump to ChatGPT / Claude / Gemini / Grok (press again to cycle that provider's tabs; opens one if none) |
| ⌥⇧1–4 | new chat on that provider |
| ⌘T / ⌘W | new chat (same provider) / close tab |
| ⌘L | open a conversation URL (pre-fills from the clipboard) |
| ⌘1–9, ⌘⇧[ ] | select tab |
| ⌘R, ⌘[ ⌘], ⌘= ⌘- ⌘0 | reload, back/forward, zoom |

Drag tabs to reorder; middle-click closes. The pin button keeps the window open when you click another app.
⌘-clicking a conversation link opens it as a new tab. External links open in your default browser.

## Memory
- **Memory saver** (Settings): *Balanced* (default) unloads background conversations after 5 min, keeping at most 3 loaded.
  *Maximum* keeps only the current one. Tabs with an unsent draft, a reply still streaming or playing media are
  never unloaded. Unloaded tabs reload from their saved URL when selected.
- **Tracker blocker**: a WebKit content rule list blocks third-party analytics/session-replay scripts (on by default).

## Files
- `Sources/PopChat/`: `HotWindowController` (panel, tabs, shortcuts), `ChatTab` (WKWebView, sign-in popups,
  uploads, downloads), `MemorySaver` (saver + content blocker), `HotKeys` (Carbon global hotkeys), `Store` (state JSON).
- State: `~/Library/Application Support/PopChat/state.json` (tabs, order, selection, size, settings).
- `TestHooks.swift` is only active when launched with `--test <file>` (used for scripted GUI verification).
