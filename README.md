# NotchHermes

A native macOS (Swift/AppKit) menubar + notch chat panel for the [Hermes Agent](https://hermes-agent.nousresearch.com) CLI. Clicking the notch of a notched MacBook (13" Air/Pro) drops down a NotchBox-style chat panel — sessions sidebar, model picker, message bubbles, multiline input.

## Features
- **Click the notch** to open/close the panel (also ⌥⇧H, or the ▲ status item; Esc closes)
- Slide-down/up animation from the notch, floating panel with rounded card design
- Session sidebar (reads `~/.hermes/state.db` directly via SQLite) — click a past session to load its history
- Model picker (Default / glm-5.3-flash / glm-5.3 / claude-opus-5.5 / gpt-5.2 / gemini-3-pro)
- Messaging-style bubbles (user right / assistant left), multiline input that grows, Enter sends / Shift+Enter newline
- Manual edge/corner resize handles with persisted panel size

## Build

Xcode not required — Command Line Tools only:

```bash
cd NotchHermes
swiftc -O -framework AppKit -framework Carbon -Xlinker -lsqlite3 NotchHermes.swift -o NotchHermes
```

## Package as .app

```
NotchHermes.app/
  Contents/
    Info.plist
    MacOS/NotchHermes
```

Minimal `Info.plist` needs `CFBundleExecutable`, `CFBundleIdentifier`, `LSUIElement=true`, `NSHighResolutionCapable`. Then:

```bash
codesign --force -s - NotchHermes.app
open NotchHermes.app
```

(If Gatekeeper complains: right-click → Open.)

## Configuration

The app shells out to the Hermes CLI. Edit the path in `runCLI()` (`NotchHermes.swift`) if your install differs:

```swift
p.executableURL = URL(fileURLWithPath: "/Users/<you>/.hermes/hermes-agent/venv/bin/hermes")
```

Absolute path is required — GUI-launched apps get a minimal PATH.

## Platform
- macOS 26+ (built with Swift 6.4, CommandLineTools), arm64 (notched MacBooks)
- Reads Hermes sessions from `~/.hermes/state.db`

## License
MIT
