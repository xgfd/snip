# Snip

Point at anything on screen, capture it, and ask your AI agent about it.

- **Website:** https://xgfd.github.io/snip/
- **Download:** https://github.com/xgfd/snip/releases/latest

Snip is a native macOS menu bar app that mirrors the macOS Screenshot experience with a compact floating composer anchored right next to your selection. Click a window or drag a region with `⌥⌘S`, attach multiple screenshots (`#1`, `#2`, …) or clipboard images (`⌘V`), and send directly to **Antigravity**, **Claude Code**, **Codex CLI**, **Claude**, **ChatGPT**, or **Codex**.

## Shortcuts

- `⌥⌘S` — activate capture overlay (or add another screenshot while the composer is open)
- **Click** — capture the hovered window
- **Drag** — capture a custom screen region
- `⌘1`–`⌘9` — jump to or insert `#1`–`#9` image references in your prompt
- `⌘V` — paste clipboard images directly into the attachment strip
- `⌘N` — switch target to a new conversation
- `Shift+Enter` — insert a newline (`Enter` sends)
- `Esc` — cancel overlay or dismiss composer

## Supported Backends

- **Antigravity (direct ConnectRPC):** Discovers the local `~/.gemini/antigravity/daemon/hub_*.json` Language Server to list conversations, auto-match the most relevant session locally (using window titles, created artifacts, recent messages, learned window affinity, and fallback on-device Vision OCR), queue messages while a session is running, and attach inline PNGs without stealing focus. Falls back cleanly to paste mode if the hub isn't running.
- **Claude Code (`claude`) and Codex CLI (`codex`):** Automatically shown when installed on your Mac (via `PATH`, Homebrew, `~/.local/bin`, nvm, etc.). Lists recent local sessions from `~/.claude/projects/` and `~/.codex/sessions/`, auto-matches screenshots to the right session and workspace, and opens or resumes the session in iTerm2 or Terminal (`claude --resume` with `--add-dir`, `codex resume -i <image>`) with zero Accessibility or AppleScript permissions required (when `Claude.app` is already running and Accessibility is granted, Claude Code can also hand off directly to Claude Desktop).
- **Claude, ChatGPT, and Codex desktop apps:** Automatically shown in the menu when installed on your Mac (`Claude.app`, `ChatGPT.app`, `Codex.app`), sending screenshots and prompts via Accessibility + clipboard paste.
- **Extensible SwiftPM libraries (`SnipCore`, `SnipApp`):** Implement `AgentBackendProvider` and register it with `BackendRegistry` from a wrapper package to plug in custom backends, local hub descriptors, or session-matching rules without forking core code.

## Build & Install

Requires macOS 14+ and Swift 6.0+ (Xcode or Xcode Command Line Tools).

```bash
./Scripts/make_app.sh
rm -rf /Applications/Snip.app && ditto dist/Snip.app /Applications/Snip.app
open /Applications/Snip.app
```

To keep macOS permissions stable across rebuilds, create a self-signed code-signing certificate in Keychain Access and pass it via `SNIP_SIGN_IDENTITY`:

```bash
SNIP_SIGN_IDENTITY="Snip Dev" ./Scripts/make_app.sh
```

## Permissions

- **Screen & System Audio Recording** (required): Used via ScreenCaptureKit to freeze and crop the screen cleanly.
- **Accessibility** (optional): Only needed when sending to desktop paste apps (Claude, ChatGPT, Codex) or legacy Antigravity paste fallback.
- **Microphone & Speech Recognition** (optional): Only requested if you click the microphone button for voice dictation.

## Architecture

- `Sources/SnipCore/` — Pure, testable matching, brain-context and CLI session parsing, `#N` reference editing, Quartz/AppKit geometry, EXIF-aware PNG encoding, and payload building.
- `Sources/SnipApp/` — Native AppKit + SwiftUI overlay, floating composer, ConnectRPC client, `AgentBackendProvider` / `BackendRegistry`, CLI terminal launchers, and desktop app senders.
- `Sources/SnipMain/` — Minimal executable entrypoint (`SnipAppLauncher.run()`).
- `Tests/SnipTests/` — Swift Testing unit test suite for `SnipCore` and `SnipApp`.
