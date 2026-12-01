# NotchHermes — Project Handoff (paste into a new session)

## What it is
A native macOS Swift/AppKit menubar+notch app that gives access to the Hermes CLI from the notch of a 13" notched MacBook Air (2560×1664 Retina, macOS 27.0.1, arm64). Clicking the notch drops a chat panel (NotchBox-style).

## Current state — WORKING, installed
- **App**: `/Applications/NotchHermes.app` (LSUIElement, ad-hoc codesigned, launch-at-login item exists)
- **Source**: `~/Developer/NotchHermes/NotchHermes.swift` (also in /tmp/notchhermes/ — tmp is volatile)
- Build (multi-file now): `cd ~/Developer/NotchHermes && swiftc -O -framework AppKit -framework Carbon -Xlinker -lsqlite3 NotchHermes.swift SelectableTextView.swift main.swift -o NotchHermes`, then copy binary into `NotchHermes.app/Contents/MacOS/`, `codesign --force -s - NotchHermes.app`, `touch`, `open`. No Xcode — top-level bootstrap lives in `main.swift` (top-level expressions are only allowed in main.swift in multi-file builds).

## Features working (verified)
- Click notch → panel slides down; click again → slides up. Also ⌥⇧H global hotkey (Carbon RegisterEventHotKey, mods = `UInt32(optionKey | shiftKey)` — NOT >>8) and ▲ status item, Esc closes.
- Notch catcher: invisible `NotchCatcher: NSPanel` (borderless + .nonactivatingPanel) at `CGShieldingWindowLevel()`, 200×34pt centered on notch, click handled via **`override func sendEvent`** on the panel (NOT mouseDown on a view — clicks in menu-bar zone never reach views).
- Chat UI (Hermes white/blue client style): left sidebar (190pt) with past sessions, model dropdown (Default/glm-5.3-flash/glm-5.3/claude-opus-5.5/gpt-5.2/gemini-3-pro → `-m` flag), message bubbles (user blue-tinted right, assistant gray left), input bar with blue ↑ button, Enter sends.
- Backend: spawns `/Users/simonjouanique/.hermes/hermes-agent/venv/bin/hermes chat -q "<msg>" [--resume <id>] [-m <model>]`, strips ANSI + CLI banner (text between ╭─/╰─ box), shows answer.
- Session continuity: on first send, app adopts newest session id (`sessions.first`) as `currentSession`; follow-ups pass `--resume`.
- Session list: parses `hermes sessions list` table (split on 2+ spaces, columns Title/Preview/LastActive/ID).
- Old chats: sqlite3 direct read of `~/.hermes/state.db` (`SELECT role, content FROM messages WHERE session_id=?`), clicking a sidebar row loads full history.

## Dec 1 2026 — approval card fake-dismiss (v2.4)
- **Symptom**: clicking Allow/Deny in the notch dismissed the card, but the Hermes app's approval prompt stayed up — the approval was never actually resolved; the agent thread stayed blocked.
- **Root cause (two bugs)**: (1) `approveClicked` ignored the `approval.respond` response frame (`{ [weak self] _ in }`) — a backend error or a nil frame (socket down) dismissed the card anyway. (2) The backend **detaches the session on every WS disconnect**; the notch client's socket drops every ~3-4 min (code 1006, seen in gui.log), so the runtime sid the card was minted with is often dead by click time — `approval.respond`/`approval.pending` then 4001 ("session not found"). 1,378 such rejections logged. The backend's own hint: "client should resume the stored session" — NotchHermes never did.
- **Fix** (`respondApproval(rid:choice:retriesLeft:)`): send respond → check `result.resolved > 0`; on failure re-attach via `session.resume(stored)` for a fresh runtime sid and retry once; on final failure re-enable buttons + `flashStatus("Couldn't reach Hermes — approve in the Hermes app")`. Added `pollPendingApprovals()` (shared by post-respond drain + the 4-min safety poll) that also dismisses the card when the queue drained (answered elsewhere).
- **Why 4001 is recoverable**: backend `approval.respond` resolves by `request_id` across ALL live sessions, then by stored id (`_approval_respond_session_fallback`) — so a retry after re-attach lands.
- **Not yet E2E-tested with a live prompt**: test commands passed the auto-allow rules without gating. Next time an approval card appears (both surfaces), click Allow in the notch — expect `approval respond OK` in /tmp/notchhermes/debug.txt and the Hermes app's prompt to clear.

## Known remaining issues (user's last feedback, unfixed)
1. **Previous sessions sometimes invisible in sidebar** — root cause was GUI PATH breaking `env hermes`; fixed by absolute path but user says still can't see them (verify).
2. **Text box + bubbles unprofessional**: rounded corners clip text (bubbles use `wrappingLabelWithString` + masksToBounds + cornerRadius 12, no horizontal padding constraint inside the bubble → text touches/cuts at rounded edges). Fix: add padding constraints (e.g. tf width + height with insets, or put text in a container view with 10-12pt padding) and larger min bubble width.
3. **App's 4 outer corners not transparent** — window bg is clear but `clip` view masks with cornerRadius 18 while the `root` layer draws shadow; the square corners visible are likely from the window contentView (`root`) still painting white beyond the clip, or shadowPath mismatch. Ensure `w.isOpaque = false`, root layer has no background color, and clip fully covers root.

## Dec 1 2026 (later) — clipped bubble text (v2.3)
- **Symptom**: user screenshot — last line of long messages cut off by the bubble edge.
- **Root cause**: consequence of the v2.2 compression fix. With compression 250 the chat-area width WINS, so text views get assigned ~318pt, but `intrinsicContentSize` still measured the wrapped HEIGHT at `maxWrapWidth` (334) — fewer wrapped lines than reality → bubble too short → `masksToBounds` clips the last line.
- **Fix** (SelectableTextView.swift): `intrinsicContentSize` measures height at `bounds.width` when already laid out (334-cap only as pre-layout fallback); `layout()` invalidates the intrinsic size whenever the assigned width changes (extra layout pass, converges). Plus a CLIP audit in `layout()` (debugLog when usedRect exceeds bounds — silent when healthy).
- **Verification trap**: an external AX probe re-measuring strings at the AX width OVER-estimates needed height ~10% (markdown fonts differ, AX string loses newlines) — don't trust it as a clip oracle; the in-app usedRect-vs-bounds audit is authoritative.

## Dec 1 2026 — right-side flash on open (v2.2)
- **Symptom**: opening the panel, the right side flashed/cut off then came back.
- **Root cause**: SelectableTextView's intrinsic width (natural text capped at 334) was enforced at default REQUIRED compression resistance (1000) → every bubble demanded ≥360pt (334+2×13 padding) → via the `bubble ≤ 360` / `wrap == stack` / `stack == chatWidth−32` chain the chat area demanded more than 580 allowed → **AppKit grew the window to 596 the instant it became key**, and the old slide-down animation ended back at 580 → visible snap = the flash.
- **Fix**: `setContentCompressionResistancePriority(250, .horizontal)` + `setContentHuggingPriority(250, .horizontal)` on SelectableTextView at init — chat-area width wins, text wraps to available space. Open/close are now pure alpha fades (no frame animation); openPanel keeps a frame-drift reset as belt-and-braces.
- **Testing gotchas**: synthetic notch-clicks/drag scripts are pace-sensitive — clicks landing while `isAnimating` get dropped; retest human-paced (sleep ≥2s) before concluding app breakage. `NH_X=1 open App.app` does NOT pass env (open strips it) — flip bisects in source instead. Bisection method that convicted the view: swap addBubble's text view back to NSTextField → window stayed 580.

## Nov 30 2026 — text selection + window-move rework (v2.1)
- **Message bubbles are selectable now**: new `SelectableTextView.swift` — read-only `NSTextView` subclass (editable=false, selectable=true) replacing the `isSelectable=false` wrapping `NSTextField`s in `addBubble` + streaming bubble; `streamingField` is `SelectableTextView?`, stream updates go through `updateText(_:)`. Do NOT set `t.font` after setting the attributed string (re-applies font over full range, wiping markdown/code styling). A selectable `NSTextField` would rebuild its cell from plain `stringValue` on click — that's why the text view, not the field.
- **SelectableTextView pitfalls (both shipped broken once)**: (a) `NSTextView(frame:textContainer:)` with a BARE `NSTextContainer` gives `layoutManager == nil` and `textStorage == nil` — no crash, bubbles just measure 0x0 forever. Wire the stack first: `NSTextStorage` → `storage.addLayoutManager(NSLayoutManager())` → `lm.addTextContainer(container)` → then `NSTextView(frame:textContainer: container)`. (b) A bare NSTextView has NO fitting size for autolayout — `override intrinsicContentSize` must measure: lay out at width 100_000 (natural, unwrapped) → `min(ceil(naturalWidth), maxWrapWidth=334)` → re-lay-out at that width → height. Set the container's `height = .greatestFiniteMagnitude` during measurement (not 0) or the usedRect collapses. Sync `container.size.width = bounds.width` in `layout()` so wrapping matches.
- **Window moves ONLY by its 4 border strips** (10pt, invisible `MoveHandle: NSView` on root, above the clip view): `mouseDown` → `beginMove` tracking loop. Background dragging (`isMovableByWindowBackground`) is OFF so clicks in text select text. Resize handles REMOVED per user's explicit choice — resizing is gone; saved size (`panelSize2`) still restores on relaunch.
- `beginMove` pumps events with `NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], inMode: .eventTracking)` — the old `NSApp.currentEvent`-guard loop broke immediately (currentEvent is the mouseDown inside the handler) and never moved/tracked anything.
- Strip constraint gotcha (bottom-left origin): right strip = `trailingAnchor == root.trailing`; TOP strip = `topAnchor == root.top` (a `bottomAnchor + strip` pin lands 10pt above the BOTTOM edge, not at the top); full-height sides = `heightAnchor == root.heightAnchor` (not 9999 constants).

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
