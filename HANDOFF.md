# NotchHermes — Project Handoff (paste into a new session)

## What it is
A native macOS Swift/AppKit menubar+notch app that gives access to the Hermes CLI from the notch of a 13" notched MacBook Air (2560×1664 Retina, macOS 27.0.1, arm64). Clicking the notch drops a chat panel (NotchBox-style).

## Current state — WORKING, installed
- **App**: `/Applications/NotchHermes.app` (LSUIElement, ad-hoc codesigned, launch-at-login item exists)
- **Source**: `~/Developer/NotchHermes/NotchHermes.swift` (also in /tmp/notchhermes/ — tmp is volatile)
- **Build**: `cd ~/Developer/NotchHermes && swiftc -O -framework AppKit -framework Carbon -Xlinker -lsqlite3 NotchHermes.swift -o NotchHermes`, then copy binary into `/Applications/NotchHermes.app/Contents/MacOS/` and `codesign --force -s - /Applications/NotchHermes.app`. No Xcode — CommandLineTools only (Swift 6.4, SwiftUI macros missing → pure AppKit, no @main attribute, top-level code bootstrap).

## Features working (verified)
- Click notch → panel slides down; click again → slides up. Also ⌥⇧H global hotkey (Carbon RegisterEventHotKey, mods = `UInt32(optionKey | shiftKey)` — NOT >>8) and ▲ status item, Esc closes.
- Notch catcher: invisible `NotchCatcher: NSPanel` (borderless + .nonactivatingPanel) at `CGShieldingWindowLevel()`, 200×34pt centered on notch, click handled via **`override func sendEvent`** on the panel (NOT mouseDown on a view — clicks in menu-bar zone never reach views).
- Chat UI (Hermes white/blue client style): left sidebar (190pt) with past sessions, model dropdown (Default/glm-5.3-flash/glm-5.3/claude-opus-5.5/gpt-5.2/gemini-3-pro → `-m` flag), message bubbles (user blue-tinted right, assistant gray left), input bar with blue ↑ button, Enter sends.
- Backend: spawns `/Users/simonjouanique/.hermes/hermes-agent/venv/bin/hermes chat -q "<msg>" [--resume <id>] [-m <model>]`, strips ANSI + CLI banner (text between ╭─/╰─ box), shows answer.
- Session continuity: on first send, app adopts newest session id (`sessions.first`) as `currentSession`; follow-ups pass `--resume`.
- Session list: parses `hermes sessions list` table (split on 2+ spaces, columns Title/Preview/LastActive/ID).
- Old chats: sqlite3 direct read of `~/.hermes/state.db` (`SELECT role, content FROM messages WHERE session_id=?`), clicking a sidebar row loads full history.

## Known remaining issues (user's last feedback, unfixed)
1. **Previous sessions sometimes invisible in sidebar** — root cause was GUI PATH breaking `env hermes`; fixed by absolute path but user says still can't see them (verify).
2. **Text box + bubbles unprofessional**: rounded corners clip text (bubbles use `wrappingLabelWithString` + masksToBounds + cornerRadius 12, no horizontal padding constraint inside the bubble → text touches/cuts at rounded edges). Fix: add padding constraints (e.g. tf width + height with insets, or put text in a container view with 10-12pt padding) and larger min bubble width.
3. **App's 4 outer corners not transparent** — window bg is clear but `clip` view masks with cornerRadius 18 while the `root` layer draws shadow; the square corners visible are likely from the window contentView (`root`) still painting white beyond the clip, or shadowPath mismatch. Ensure `w.isOpaque = false`, root layer has no background color, and clip fully covers root.

## Hard-won gotchas (do not rediscover)
- Borderless NSWindow: must subclass with `canBecomeKey = true` or typing never works. Window auto-shrinks to fitting size unless contentView has explicit width/height constraints.
- Auto Layout constraints must be activated only AFTER both views share a superview; NSTextField `setValue forKey:"preferredMaxLayoutWidth"` crashes; `acceptsFirstMouse(for: NSEvent?)` is the correct signature.
- All subprocesses need the ABSOLUTE venv hermes path (`/Users/simonjouanique/.hermes/hermes-agent/venv/bin/hermes`) — `env hermes` fails under GUI PATH. Same for `hermes sessions list`.
- osascript `click at` does NOT post real clicks; test clicks with a tiny CGEvent swift file (post .leftMouseDown/.leftMouseUp at coords).
- NSLog from GUI apps is unreliable to capture; use file-append debug helper.
- AX window coordinates are top-left origin; NSScreen.setFrame is bottom-left.
- AppDelegate palette: blue (0.10,0.35,0.95), blueLight, ink, subText, hairline, fieldBg, bubbleGray. Panel 580×660, radius 18 continuous.

## Env facts
Hermes CLI: `hermes chat -q`, `hermes sessions list`, sessions DB `~/.hermes/state.db` (tables sessions/messages). User: Simon, teenager in Kigali (CAT), plays Minecraft (Modrinth, Fabric 26.3). Session DB has sessions like "Friendly greeting #2", "Simple addition 2+2".
