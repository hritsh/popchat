# PopChat

A drop-down (iTerm2-style hotkey window) for the real ChatGPT, Claude, Gemini and Grok websites, one conversation per tab.
Native Swift/AppKit + the system WebKit. No Electron, no API keys. The app binary is under 1 MB.

## Install / run
- Prebuilt: `~/Applications/PopChat.app` (Apple Silicon). Open it; a menu-bar icon appears (no Dock icon).
- From source: `./build.sh`, which produces `build/PopChat.app` (needs Xcode / Swift 5.9+, macOS 14+).
  Regenerate the icon with `swift tools/make_icon.swift`.
- First run: sign in on each tab. Sessions persist in `~/Library/WebKit/app.popchat.PopChat`.
  PopChat gives WebKit its own WebCrypto key (`~/Library/Application Support/PopChat/webcrypto-master.key`, readable only by you), so macOS no longer asks for keychain access.
  `build.sh` signs with a local certificate named **PopChat Local Signing** if it exists in your login keychain, and signs ad hoc otherwise. Either works.
- Open at login: Settings (menu-bar icon → Settings…).

## Keys
| Key | Action |
|---|---|
| ⌥Space (configurable) | **Quick Chat**: Spotlight-style bar backed by a ChatGPT temporary chat |
| ⌥1 ⌥2 ⌥3 ⌥4 | from any app: open PopChat on ChatGPT / Claude / Gemini / Grok (most recent tab; opens one if none). Press the same key again to hide |
| ⌃⇥ / ⌃⇧⇥ | next / previous conversation (wraps; works while typing) |
| ⌥⇧1–4 | new chat on that provider |
| ⌘T / ⌘W | new chat (same provider) / close tab |
| ⌘L | open a conversation URL (pre-fills from the clipboard) |
| ⌘1–9, ⌘⇧[ ] | select tab |
| ⌘R, ⌘[ ⌘], ⌘= ⌘- ⌘0 | reload, back/forward, zoom |

An optional separate show/hide shortcut for the window can be recorded in Settings.

### Quick Chat
Type a question and press ↩. The answer streams in below, rendered by ChatGPT itself (markdown, code, images).
It runs in a **temporary chat**, so nothing lands in your ChatGPT history or memory. By default, the chat page loads when you submit your first message. Enable **Preload Quick Chat at launch** in Settings to load it in the background at startup. Later new chats reuse the loaded page when ChatGPT supports switching in place.
- **⇥** (or clicking the chip) toggles between **New chat** and **Continue** (the previous one).
  Re-opening within 5 minutes defaults to Continue.
- **⇧⇥** (or clicking the adjacent button) chooses **Temporary** or **Saved** for your next new chat. Saved chats appear in ChatGPT history.
- **⌘↩** moves the conversation into a regular PopChat tab without reloading it. **esc** closes.
- Temporary chats can't be reopened after PopChat quits, so a moved tab reopens as a fresh temporary chat after a relaunch.

Drag the grip to move either PopChat window. Drag tabs to reorder; middle-click closes. The pin button keeps the window open when you click another app.
⌘-clicking a conversation link opens it as a new tab. External links open in your default browser.

## Memory
- **Render plain Quick Chat replies as native text** (Settings, off by default) previews extracted reply text. ChatGPT still runs in WebKit, and PopChat reads the DOM only while the preview is visible and active. Rich replies stay in ChatGPT’s renderer so images, diagrams, and interactive layouts retain their original behavior.
- **Memory saver** (Settings): *Balanced* (default) unloads background conversations after 5 min, keeping at most 3 loaded.
  *Maximum* keeps only the current one. Tabs with an unsent draft, a reply still streaming or playing media are
  never unloaded. Unloaded tabs reload from their saved URL when selected.
- **Tracker blocker**: a WebKit content rule list blocks third-party analytics/session-replay scripts (on by default).

## Files
- `Sources/PopChat/`: `HotWindowController` (panel, tabs, shortcuts), `ChatTab` (WKWebView, sign-in popups,
  uploads, downloads), `MemorySaver` (saver + content blocker), `HotKeys` (Carbon global hotkeys), `Store` (state JSON).
- State: `~/Library/Application Support/PopChat/state.json` (tabs, order, selection, size, settings).
- `TestHooks.swift` is only active when launched with `--test <file>` (used for scripted GUI verification).
