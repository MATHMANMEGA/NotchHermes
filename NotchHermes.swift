import AppKit
import Carbon.HIToolbox
import SQLite3

// MARK: - Debug

@inline(__always) func debugLog(_ s: String) {
    let line = "\(Date()) \(s)\n"
    let path = "/tmp/notchhermes/debug.txt"
    if let fh = FileHandle(forWritingAtPath: path) { fh.seekToEndOfFile(); fh.write(line.data(using: .utf8)!); fh.closeFile() }
    else { try? FileManager.default.createDirectory(atPath: "/tmp/notchhermes", withIntermediateDirectories: true); try? line.write(toFile: path, atomically: true, encoding: .utf8) }
}

// v2.17/v2.18: margins for the card's own layer-drawn shadow (a layer shadow
// only renders inside the window's frame). SIDES + BOTTOM ONLY — the card's
// TOP is flush with the window top, and the window top sits exactly at the
// menu bar's bottom edge (visibleFrame.maxY), right under the notch. v2.17
// also put a margin on top: the card slid 22pt UNDER the menu bar where the
// system menu bar draws OVER it — the panel looked like it "didn't reach the
// top of the screen", and the unfold sliver was completely hidden behind it.
let kShadowMargin: CGFloat = 22

// v2.25: the Hermes wing logo — the same blue wing the desktop app shows on a
// new chat (artwork-wing), bundled as a transparent PNG in
// Contents/Resources/wing.png. nil when the asset is missing; callers fall
// back to the old ⌬ text glyph.
let wingLogoImage: NSImage? = {
    guard let p = Bundle.main.path(forResource: "wing", ofType: "png") else { return nil }
    return NSImage(contentsOfFile: p)
}()
/// Pixel aspect of the bundled wing.png (1463 × 622) — keeps the icon undistorted.
let wingAspect: CGFloat = 1463.0 / 622.0

/// JSON numbers arrive as Int, Int64, Double, or NSNumber depending on the bridge.
func jsonInt(_ value: Any?) -> Int? {
    switch value {
    case let i as Int: return i
    case let i as Int64: return Int(i)
    case let d as Double: return Int(d)
    case let n as NSNumber: return n.intValue
    default: return nil
    }
}

func jsonString(_ value: Any?) -> String? {
    guard let s = value as? String else { return nil }
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? nil : t
}

func mimeForImage(_ path: String) -> String {
    switch (path as NSString).pathExtension.lowercased() {
    case "jpg", "jpeg": return "image/jpeg"
    case "gif": return "image/gif"
    case "webp": return "image/webp"
    case "heic": return "image/heic"
    case "bmp": return "image/bmp"
    case "tif", "tiff": return "image/tiff"
    default: return "image/png"
    }
}

/// Notch open/close curve: fast out of the notch, long settle. Close uses the reverse feel.
func notchTiming(_ opening: Bool) -> CAMediaTimingFunction {
    opening
        ? CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
        : CAMediaTimingFunction(controlPoints: 0.4, 0, 1, 1)
}

let sessionClock: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm"
    return f
}()

// MARK: - Keyable borderless window

final class InputTextView: NSTextView {
    var onMouseDown: (() -> Void)?
    var onImageDrop: ((String) -> Void)?
    var onFocus: ((Bool) -> Void)?
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        onMouseDown?()   // fired the instant the field is clicked, before typing
    }
    // v2.13: non-activating panel may not be key yet when clicked (e.g. after
    // the user clicked away); accept the first click so it both re-keys and
    // places the caret in one click (same reasoning as CatcherView).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // Event-level ⌘V catch (v2.12): AppKit's menu key-equivalent matching proved
    // unreliable in this borderless/accessory-panel setup — with the panel open,
    // the app frontmost and a Paste menu item present, ⌘V still never reached
    // paste:. performKeyEquivalent is called on every view in the key window's
    // hierarchy regardless of menu state or first responder, so this catches
    // the keystroke directly. Returning true stops further processing.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown,
           event.modifierFlags.contains(.command),
           !event.modifierFlags.contains(.shift),
           !event.modifierFlags.contains(.option) {
            let key = event.charactersIgnoringModifiers?.lowercased()
            if key == "v" {
                paste(nil)
                return true
            }
            // v2.13: the app never activates, so no Edit menu can backstop key
            // equivalents — the input owns ⌘C/⌘A itself. GUARDED: an input with
            // no selection must not steal ⌘C from a bubble that holds one, and
            // ⌘A only applies when the input itself is first responder.
            if key == "c", selectedRange().length > 0 {
                copy(nil)
                return true
            }
            if key == "a", NSApp.keyWindow?.firstResponder === self {
                selectAll(nil)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
    // ⌘V with image data on the clipboard (screenshots, copied images) →
    // attach as a temp-file MEDIA: token instead of pasting nothing. Text
    // pastes fall through to the default behavior. v2.6.
    override func paste(_ sender: Any?) {
        let pb = NSPasteboard.general
        debugLog("paste: types=\(pb.types?.map { $0.rawValue } ?? [])")
        if let path = InputTextView.imagePathFromPasteboard(pb) {
            debugLog("paste: image attached → \(path)")
            onImageDrop?(path)
            return
        }
        // Fallback: let the system synthesize an NSImage from ANY image-bearing
        // flavor (covers private/exotic UTIs like Shottr's). No image → nil list.
        if let imgs = pb.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           let img = imgs.first, let path = InputTextView.writePastePNG(img) {
            debugLog("paste: image via NSImage synthesis → \(path)")
            onImageDrop?(path)
            return
        }
        // The clipboard held text: log WHAT text so paste mysteries are diagnosable.
        if let t = pb.string(forType: .string) {
            let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
            debugLog("paste: text '\(trimmed.prefix(80))'")
            // Pasted a path to an existing image file? Stage it as an attachment.
            if trimmed.hasPrefix("/"), FileManager.default.fileExists(atPath: trimmed) {
                let ext = (trimmed as NSString).pathExtension.lowercased()
                if ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp"].contains(ext) {
                    debugLog("paste: text is an image file path → \(trimmed)")
                    onImageDrop?(trimmed)
                    return
                }
            }
        }
        debugLog("paste: no image on pasteboard; default text paste")
        super.paste(sender)
    }
    /// Image on the pasteboard → temp-file path (nil if the pasteboard has no image).
    static func imagePathFromPasteboard(_ pb: NSPasteboard) -> String? {
        let rawTypes = Set((pb.types ?? []).map { $0.rawValue })
        let imageTypes: [String] = [
            "public.tiff", "public.png", "public.jpeg", "public.jpg",
            NSPasteboard.PasteboardType.fileURL.rawValue,
        ]
        guard !rawTypes.isDisjoint(with: imageTypes) else { return nil }
        // Raw image data flavors (TIFF/PNG/JPEG) — decode first-match wins.
        for flavor in ["public.tiff", "public.png", "public.jpeg", "public.jpg"] {
            guard let data = pb.data(forType: NSPasteboard.PasteboardType(rawValue: flavor)) else { continue }
            debugLog("paste: decoding \(flavor), \(data.count) bytes")
            guard let img = NSImage(data: data), let path = writePastePNG(img) else { continue }
            return path
        }
        // Image FILE URL on the pasteboard (Finder/Preview copy): attach in place.
        if let urls = pb.readObjects(forClasses: [NSURL.self],
                                      options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            debugLog("paste: file URLs = \(urls.map { $0.path })")
            for u in urls {
                let ext = u.pathExtension.lowercased()
                if ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp"].contains(ext) {
                    return u.path
                }
            }
        }
        return nil
    }
    /// Encode clipboard image data as PNG under /tmp (the MEDIA: extractor only
    /// recognizes /Users, /private and /tmp roots; NSTemporaryDirectory() is a
    /// /var/folders path that would NOT match and silently drop the image).
    static func writePastePNG(_ img: NSImage) -> String? {
        guard let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        let dir = "/tmp/notchhermes-paste"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = dir + "/paste-" + UUID().uuidString + ".png"
        do { try png.write(to: URL(fileURLWithPath: path)); return path }
        catch { return nil }
    }
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocus?(true) }
        return ok
    }
    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocus?(false) }
        return ok
    }
    // Drag-and-drop of image files: insert a MEDIA: token instead of the default behavior
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let board = sender.draggingPasteboard
        if let urls = board.readObjects(forClasses: [NSURL.self],
                                         options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let u = urls.first {
            let ext = u.pathExtension.lowercased()
            if ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp"].contains(ext) {
                onImageDrop?(u.path)
                return true
            }
        }
        return super.performDragOperation(sender)
    }
}

final class KeyablePanel: NSPanel {
    // Spotlight-pattern window: a NON-ACTIVATING key panel. It becomes the KEY
    // window (typing, caret, ⌘V, Esc, responder chain) while the app stays
    // .accessory and never becomes active — so the previously-used app keeps
    // its menu bar, Dock icon and frontmost status. Requires .nonactivatingPanel
    // in the styleMask at creation time (set in buildWindow); without it,
    // makeKeyAndOrderFront would activate the app.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - WhatsApp-style typing dots (three pulsing circles)

final class TypingDotsView: NSView {
    private var dots: [CALayer] = []
    var animating = false { didSet { syncAnimation() } }
    var dotColor: NSColor = NSColor(srgbRed: 0.42, green: 0.45, blue: 0.50, alpha: 1) {
        didSet { for d in dots { d.backgroundColor = dotColor.cgColor } }
    }

    override init(frame: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: 34, height: 14))
        wantsLayer = true
        for _ in 0..<3 {
            let d = CALayer()
            d.cornerRadius = 4
            d.backgroundColor = dotColor.cgColor
            layer?.addSublayer(d)
            dots.append(d)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Without this, Auto Layout (stack views) collapses the view to a garbage
    /// size — the dots rendered squashed/overlapping in the status pill. v2.9.
    override var intrinsicContentSize: NSSize { NSSize(width: 34, height: 14) }

    override func layout() {
        super.layout()
        let r: CGFloat = 4, gap: CGFloat = 5
        for (i, d) in dots.enumerated() {
            let x = CGFloat(i) * (r * 2 + gap)
            d.frame = NSRect(x: x, y: (bounds.height - r * 2) / 2, width: r * 2, height: r * 2)
        }
    }

    private func syncAnimation() {
        // WhatsApp-faithful cadence (v2.13): each dot follows a half-rectified
        // sine — rises smoothly, settles, RESTS at the baseline until the next
        // wave. Dots are phase-shifted so a wave sweeps left→right. Sampled at
        // 24 frames/keyframes so motion is buttery, not the stiff 2-keyframe hop.
        let period = 1.35
        let stagger = 0.15   // fraction of period between dots
        let amp: CGFloat = 4.2
        let samples = 24
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, d) in dots.enumerated() {
            d.removeAnimation(forKey: "pulse")
            d.removeAnimation(forKey: "lift")
            guard animating else {
                d.opacity = 0.35
                d.transform = CATransform3DIdentity
                continue
            }
            d.opacity = 1
            var yVals: [Any] = []
            var oVals: [Any] = []
            var times: [NSNumber] = []
            for s in 0...samples {
                let t = Double(s) / Double(samples)
                let phase = t - Double(i) * stagger
                let wave = max(0, sin(2 * Double.pi * phase))
                yVals.append(-amp * CGFloat(wave))
                oVals.append(0.35 + 0.65 * CGFloat(wave))
                times.append(NSNumber(value: t))
            }
            let rise = CAKeyframeAnimation(keyPath: "transform.translation.y")
            rise.values = yVals
            rise.keyTimes = times
            rise.duration = period
            rise.repeatCount = Float.greatestFiniteMagnitude
            d.add(rise, forKey: "lift")
            let dim = CAKeyframeAnimation(keyPath: "opacity")
            dim.values = oVals
            dim.keyTimes = times
            dim.duration = period
            dim.repeatCount = Float.greatestFiniteMagnitude
            d.add(dim, forKey: "pulse")
        }
        CATransaction.commit()
    }
}

/// Minimal app menu: without an Edit menu, ⌘V is never dispatched in an
/// accessory (menu-bar-less) app — the key-equivalent has no menu item to
/// match, so paste: never reaches the text view. This restores standard
/// Cut/Copy/Paste/Select All key handling.
func buildAppMenu() -> NSMenu {
    let main = NSMenu()
    func item(_ title: String, _ sel: Selector, _ key: String, _ menu: NSMenu, mods: NSEvent.ModifierFlags = [.command]) {
        let mi = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        mi.keyEquivalentModifierMask = mods
        menu.addItem(mi)
    }
    let app = NSMenu(title: "NotchHermes")
    app.addItem(NSMenuItem(title: "Quit NotchHermes", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    let appItem = NSMenuItem(); appItem.submenu = app; main.addItem(appItem)
    let edit = NSMenu(title: "Edit"); let editItem = NSMenuItem(); editItem.submenu = edit; main.addItem(editItem)
    item("Undo", Selector(("undo:")), "z", edit)
    item("Redo", Selector(("redo:")), "Z", edit)
    edit.addItem(.separator())
    item("Cut", #selector(NSText.cut(_:)), "x", edit)
    item("Copy", #selector(NSText.copy(_:)), "c", edit)
    item("Paste", #selector(NSText.paste(_:)), "v", edit)
    item("Select All", #selector(NSText.selectAll(_:)), "a", edit)
    let win = NSMenu(title: "Window"); let winItem = NSMenuItem(); winItem.submenu = win; main.addItem(winItem)
    item("Close Panel", #selector(AppDelegate.toggle), "w", win)
    return main
}

/// Chat transcript stack: a flipped stack so origin.y = 0 is the TOP.
/// NSScrollView's clip view uses flipped coordinates; with the default
/// non-flipped stack, our scroll(to:) math with "height - offset" lands on
/// the wrong end. Flipped makes scroll(to: .zero) = top and
/// scroll(to: y: contentHeight - viewportHeight) = bottom, intuitively.
final class NotchStackView: NSStackView {
    override var isFlipped: Bool { true }
}

// MARK: - Manual move + resize handles

final class MoveHandle: NSView {
    override func mouseDown(with event: NSEvent) {
        (window as? KeyablePanel)?.beginMove(startMouse: NSEvent.mouseLocation)
    }
}

/// Borderless window can't use .resizable without square-corner artifacts.
final class ResizeHandle: NSView {
    enum Edge { case left, right, bottom, bottomLeft, bottomRight }
    let edge: Edge
    init(edge: Edge) { self.edge = edge; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseDown(with event: NSEvent) {
        (window as? KeyablePanel)?.beginResize(edge, startMouse: NSEvent.mouseLocation)
    }
    override func resetCursorRects() {
        switch edge {
        case .left, .right: addCursorRect(bounds, cursor: .resizeLeftRight)
        case .bottom: addCursorRect(bounds, cursor: .resizeUpDown)
        case .bottomLeft, .bottomRight: addCursorRect(bounds, cursor: .resizeLeftRight)
        }
    }
}

extension KeyablePanel {
    // v2.13 move loop: only translates the frame.
    // NOTE: pump the app event queue with nextEvent(matching:) — NSApp.currentEvent
    // inside this handler is the mouseDown itself, so the old guard-style loop broke
    // immediately and never moved anything.
    func beginMove(startMouse: NSPoint) {
        let startFrame = frame
        let mask: NSEvent.EventTypeMask = [.leftMouseDragged, .leftMouseUp]
        while true {
            guard let e = NSApp.nextEvent(matching: mask, until: Date.distantFuture,
                                          inMode: .eventTracking, dequeue: true) else { break }
            if e.type == .leftMouseUp {
                NSApp.postEvent(e, atStart: false)   // let AppKit see the release
                break
            }
            let now = NSEvent.mouseLocation
            let f = NSRect(x: startFrame.origin.x + now.x - startMouse.x,
                            y: startFrame.origin.y + now.y - startMouse.y,
                            width: startFrame.width,
                            height: startFrame.height)
            if f.origin != frame.origin { setFrame(f, display: true) }
        }
    }

    /// Live edge resize, restored per the cursor PR: same event-pump pattern as
    /// beginMove (`currentEvent` never advances inside a handler loop, so the
    /// old tracker exited on the mouse-down and the edges did nothing).
    func beginResize(_ edge: ResizeHandle.Edge, startMouse: NSPoint) {
        let startFrame = frame
        var last = startFrame
        // window = card + kShadowMargin on sides+bottom; mins are CARD mins
        let minW: CGFloat = 460 + 2 * kShadowMargin
        let minH: CGFloat = 500 + kShadowMargin
        let mask: NSEvent.EventTypeMask = [.leftMouseDragged, .leftMouseUp]
        while true {
            guard let e = NSApp.nextEvent(matching: mask, until: Date.distantFuture,
                                          inMode: .eventTracking, dequeue: true) else { break }
            if e.type == .leftMouseUp {
                NSApp.postEvent(e, atStart: false)   // let AppKit see the release
                DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.persistSize() }
                break
            }
            let now = NSEvent.mouseLocation
            var f = startFrame
            let dx = now.x - startMouse.x
            // y grows UPWARD in global coords: dragging the bottom edge DOWN
            // lowers now.y, so a positive dy (start - now) means "extend down".
            let dy = startMouse.y - now.y
            switch edge {
            case .right:
                f.size.width = max(minW, startFrame.width + dx)
            case .left:
                f.size.width = max(minW, startFrame.width - dx)
                f.origin.x = startFrame.maxX - f.width
            case .bottom:
                f.size.height = max(minH, startFrame.height + dy)
                f.origin.y = startFrame.maxY - f.height
            case .bottomLeft:
                f.size.width = max(minW, startFrame.width - dx)
                f.origin.x = startFrame.maxX - f.width
                f.size.height = max(minH, startFrame.height + dy)
                f.origin.y = startFrame.maxY - f.height
            case .bottomRight:
                f.size.width = max(minW, startFrame.width + dx)
                f.size.height = max(minH, startFrame.height + dy)
                f.origin.y = startFrame.maxY - f.height
            }
            if abs(f.width - last.width) >= 0.5 || abs(f.height - last.height) >= 0.5
                || abs(f.origin.x - last.origin.x) >= 0.5 || abs(f.origin.y - last.origin.y) >= 0.5 {
                setFrame(f, display: true)
                last = f
            }
        }
    }
}

// MARK: - Data helpers (SQLite — sidebar fallback + transcript source of truth)

struct SessionInfo {
    let id: String
    let title: String
    let preview: String
    let lastActive: String
}

func loadSessions() -> [SessionInfo] {
    // Read straight from the sessions DB — no subprocess, no PATH issues.
    // A schema that lacks `source` used to fail the filtered query and show an empty sidebar.
    let dbPath = NSHomeDirectory() + "/.hermes/state.db"
    // v2.22: read `title` (the column every Hermes surface reads — session.list
    // serves it directly); display_name was never populated and the backend
    // ignores it, which is why SQLite-fallback titles never matched the app.
    let rows = DatabaseHelper.query(dbPath: dbPath,
        sql: "SELECT id, COALESCE(title,''), COALESCE(model,''), started_at FROM sessions WHERE COALESCE(source,'') NOT IN ('cron','subagent','kanban','tool') AND COALESCE(hidden,0) = 0 ORDER BY started_at DESC LIMIT 20",
        args: [])
    debugLog("loadSessions: \(rows.count) rows from \(dbPath)")
    return rows.compactMap { row in
        guard let id = row[0] as? String else { return nil }
        var title = row[1] as? String ?? ""
        if title.isEmpty {
            let t = DatabaseHelper.query(dbPath: dbPath,
                sql: "SELECT content FROM messages WHERE session_id = ? AND role='user' ORDER BY rowid LIMIT 1",
                args: [id]) ?? []
            title = (t.first?.first as? String) ?? id
        }
        if title.count > 26 { title = String(title.prefix(26)) + "…" }
        let ts = (row[3] as? Double) ?? Double(jsonInt(row[3]) ?? 0)
        let when = ts > 0 ? sessionClock.string(from: Date(timeIntervalSince1970: ts)) : ""
        return SessionInfo(id: id, title: title, preview: "", lastActive: when)
    }
}

func loadMessages(sessionID: String) -> [(role: String, text: String)] {
    let dbPath = NSHomeDirectory() + "/.hermes/state.db"
    let rich = "SELECT role, content FROM messages WHERE session_id = ? AND role IN ('user','assistant') AND COALESCE(display_kind,'') <> 'hidden' AND (active = 1 OR compacted = 1) ORDER BY rowid"
    let plain = "SELECT role, content FROM messages WHERE session_id = ? AND role IN ('user','assistant') ORDER BY rowid"
    let db = DatabaseHelper.query(dbPath: dbPath, sql: rich, args: [sessionID])
        ?? DatabaseHelper.query(dbPath: dbPath, sql: plain, args: [sessionID])
        ?? []
    return db.compactMap { row in
        guard let role = row[0] as? String, let text = row[1] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return (role, text)
    }
}

enum DatabaseHelper {
    /// v2.22: rename writes the `title` column with title_source='user' — that
    /// is what session.list reads (list_sessions_rich → row["title"]), and the
    /// user provenance means auto-titlers (derived/llm) can NEVER overwrite it.
    /// The earlier v2.21 wrote `display_name`, which the backend ignores →
    /// every sidebar refresh silently wiped the rename. Same WRITE path the
    /// backend's own set_session_title() uses, minus the Bot Chat guard; we
    /// enforce that guard client-side. READWRITE + busy_timeout: the backend
    /// holds the same DB; SQLite arbitrates briefly.
    @discardableResult
    static func renameSession(sessionID: String, name: String) -> Bool {
        if name == "Bot Chat" { return false }   // canonical Bot Chat: title is identity
        var db: OpaquePointer?
        let dbPath = NSHomeDirectory() + "/.hermes/state.db"
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(db); return false
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)
        // Read current row, apply the backend's guards client-side, then write.
        var sel: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COALESCE(title,''), hidden FROM sessions WHERE id = ?1",
                                 -1, &sel, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(sel) }
        sqlite3_bind_text(sel, 1, sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(sel) == SQLITE_ROW else { return false }   // session not in DB
        let curTitle = String(cString: sqlite3_column_text(sel, 0))
        let hidden = sqlite3_column_int(sel, 1)
        // Mirrors the backend's Bot Chat guard: a HIDDEN canonical "Bot Chat"
        // cannot be renamed (its title is its identity). Visible ones can.
        if hidden != 0 && curTitle == "Bot Chat" { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "UPDATE sessions SET title = ?1, title_source = 'user' WHERE id = ?2",
                                 -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, name, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let stepped = sqlite3_step(stmt)
        let changed = sqlite3_changes(db)
        debugLog("renameSession(\(sessionID), '\(name.prefix(40))'): step=\(stepped) changes=\(changed)")
        return stepped == SQLITE_DONE && changed > 0
    }

    /// v2.26: the canonical gateway authority no longer serves session.delete
    /// (nor .close/.archive) over the WS — the desktop deletes through an
    /// authenticated REST route this client cannot dial. Same direct-WRITE
    /// pattern as renameSession (the backend holds the same DB; busy_timeout
    /// arbitrates): remove the row and every per-session table's rows.
    @discardableResult
    static func deleteSession(sessionID: String) -> Bool {
        var db: OpaquePointer?
        let dbPath = NSHomeDirectory() + "/.hermes/state.db"
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            if db != nil { sqlite3_close(db) }
            return false
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)
        // v2.26c: sessions_runtime_ledger_delete_guard (schema trigger) ABORTS a
        // sessions-row delete while session_admissions or worker_executions
        // rows still reference it — clear those FIRST or every real chat's
        // delete fails.
        for table in ["session_admissions"] {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM \(table) WHERE target_session_id = ?1", -1, &stmt, nil) == SQLITE_OK else {
                sqlite3_finalize(stmt); continue
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            _ = sqlite3_step(stmt)
        }
        for table in ["messages", "session_model_usage", "compression_locks",
                      "worker_executions", "hosted_room_remote_runs"] {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM \(table) WHERE session_id = ?1", -1, &stmt, nil) == SQLITE_OK else {
                sqlite3_finalize(stmt); continue   // schema without the table: skip
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            _ = sqlite3_step(stmt)
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM sessions WHERE id = ?1", -1, &stmt, nil) == SQLITE_OK else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let stepped = sqlite3_step(stmt)
        let changed = sqlite3_changes(db)
        debugLog("deleteSession(\(sessionID)): step=\(stepped) changes=\(changed)")
        return stepped == SQLITE_DONE && changed > 0
    }

    static func query(dbPath: String, sql: String, args: [Any]) -> [[Any?]] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            if db != nil { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            if let c = sqlite3_errmsg(db) { debugLog("sqlite: \(String(cString: c))") }
            return []
        }
        defer { sqlite3_finalize(stmt) }
        for (i, arg) in args.enumerated() {
            if let s = arg as? String { sqlite3_bind_text(stmt, Int32(i + 1), s, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            else if let n = arg as? Int { sqlite3_bind_int64(stmt, Int32(i + 1), Int64(n)) }
        }
        var rows: [[Any?]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var row: [Any?] = []
            for i in 0..<sqlite3_column_count(stmt) {
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_TEXT: row.append(String(cString: sqlite3_column_text(stmt, i)))
                case SQLITE_INTEGER: row.append(Int(sqlite3_column_int64(stmt, i)))
                case SQLITE_FLOAT: row.append(Double(sqlite3_column_double(stmt, i)))
                default: row.append(nil)
                }
            }
            rows.append(row)
        }
        return rows
    }
}

// MARK: - Gateway client (JSON-RPC over WebSocket to the Hermes desktop backend)

/// Talks to the same `hermes serve` backend the Hermes desktop app uses:
/// `ws://127.0.0.1:<port>/api/ws?token=<HERMES_DASHBOARD_SESSION_TOKEN>`.
/// Port + token are discovered from the running backend process each (re)connect,
/// so a desktop-app restart is followed transparently.
final class GatewayClient {
    struct BackendInfo { let port: Int; let token: String; var ticketAuth = false }

    private let queue = DispatchQueue(label: "notchhermes.gateway")
    private var session: URLSession!
    private var task: URLSessionWebSocketTask?
    private var nextId = 1
    private var pending: [Int: ([String: Any]?) -> Void] = [:]
    private var reconnectItem: DispatchWorkItem?
    private var pingTimer: DispatchSourceTimer?
    private(set) var connected = false

    /// Live event frames — delivered on the main queue.
    var onEvent: (([String: Any]) -> Void)?
    /// Fires once per (re)connection after the server's gateway.ready frame — main queue.
    var onConnected: (() -> Void)?
    var onDisconnected: (() -> Void)?

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        session = URLSession(configuration: cfg)
    }

    func start() { connect() }

    private func connect() {
        queue.async { [self] in
            guard let found = Self.discoverBackend() else {
                debugLog("gateway: backend not found; will retry")
                scheduleReconnect()
                return
            }
            debugLog("gateway: connecting to 127.0.0.1:\(found.port)\(found.ticketAuth ? " (gateway ticket auth)" : "")")
            // v2.25: the current desktop backend is the hermes GATEWAY itself
            // (a Dec 5 2026 `hermes update` retired the separate `hermes serve`
            // dashboard backends). Local clients dial the gateway's /api/ws with
            // a single-use ticket minted on the owner-only control socket,
            // passed as WebSocket subprotocols — URL tokens are rejected there.
            let request: URLRequest
            if found.ticketAuth {
                var r = URLRequest(url: URL(string: "ws://127.0.0.1:\(found.port)/api/ws")!)
                r.setValue("hermes-gateway-v1, hermes-gateway-ticket.\(found.token)",
                           forHTTPHeaderField: "Sec-WebSocket-Protocol")
                request = r
            } else {
                request = URLRequest(url: URL(string: "ws://127.0.0.1:\(found.port)/api/ws?token=\(found.token)")!)
            }
            let t = session.webSocketTask(with: request)
            task = t
            t.resume()
            receiveLoop(t)
        }
    }

    private func scheduleReconnect() {
        queue.async { [self] in
            guard reconnectItem == nil else { return }
            let item = DispatchWorkItem { [self] in
                reconnectItem = nil
                connect()
            }
            reconnectItem = item
            queue.asyncAfter(deadline: .now() + 3, execute: item)
        }
    }

    private func receiveLoop(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(.string(let s)):
                self.handleFrame(s)
                if t === self.task { self.receiveLoop(t) }
            case .success:
                if t === self.task { self.receiveLoop(t) }
            case .failure(let e):
                debugLog("gateway: receive failed: \(e.localizedDescription)")
                if t === self.task { self.dropConnection() }
            }
        }
    }

    private func handleFrame(_ s: String) {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] else { return }
        if let method = obj["method"] as? String, method == "event" {
            let params = obj["params"] as? [String: Any] ?? [:]
            let type = params["type"] as? String ?? ""
            if type == "gateway.ready" {
                queue.async { [self] in
                    if !connected {
                        connected = true
                        startPing()
                        debugLog("gateway: connected")
                        DispatchQueue.main.async { [self] in onConnected?() }
                    }
                }
                return
            }
            DispatchQueue.main.async { [self] in onEvent?(params) }
            return
        }
        if let id = obj["id"] as? Int {
            queue.async { [self] in
                if let cb = pending.removeValue(forKey: id) {
                    DispatchQueue.main.async { cb(obj) }
                }
            }
        }
    }

    private func dropConnection() {
        queue.async { [self] in
            task?.cancel(with: .goingAway, reason: nil)
            task = nil
            pingTimer?.cancel(); pingTimer = nil
            let orphans = pending
            pending.removeAll()
            for (_, cb) in orphans { DispatchQueue.main.async { cb(nil) } }
            if connected {
                connected = false
                debugLog("gateway: disconnected")
                DispatchQueue.main.async { [self] in onDisconnected?() }
            }
            scheduleReconnect()
        }
    }

    private func startPing() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 20, repeating: 20)
        timer.setEventHandler { [self] in
            guard let t = task, connected else { return }
            t.sendPing { [weak self] err in
                if err != nil { self?.dropConnection() }
            }
        }
        pingTimer = timer
        timer.resume()
    }

    /// JSON-RPC request. `completion` receives the whole response frame
    /// (`["result": …]` and/or `["error": …]`) on the main queue, or nil on failure/timeout.
    func request(_ method: String, _ params: [String: Any], completion: (([String: Any]?) -> Void)? = nil) {
        queue.async { [self] in
            guard let t = task, connected else {
                if let c = completion { DispatchQueue.main.async { c(nil) } }
                return
            }
            let id = nextId
            nextId += 1
            if let c = completion {
                pending[id] = { frame in c(frame) }
                queue.asyncAfter(deadline: .now() + 25) { [self] in
                    if let c = pending.removeValue(forKey: id) {
                        debugLog("gateway: request timed out: \(method)")
                        DispatchQueue.main.async { c(nil) }
                    }
                }
            }
            let frame: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
            guard let data = try? JSONSerialization.data(withJSONObject: frame),
                  let str = String(data: data, encoding: .utf8) else { return }
            t.send(.string(str)) { [weak self] err in
                if let err = err {
                    debugLog("gateway: send failed \(method): \(err.localizedDescription)")
                    guard let self else { return }
                    self.queue.async {
                        if let c = self.pending.removeValue(forKey: id) { DispatchQueue.main.async { c(nil) } }
                        self.dropConnection()
                    }
                }
            }
        }
    }

    // MARK: Backend discovery

    @discardableResult
    static func runCmd(_ path: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func discoverBackend() -> BackendInfo? {
        // 0) v2.25: the hermes gateway control socket — the CURRENT desktop
        //    backend. Identify over ~/.hermes/gateway.sock, then mint a
        //    single-use /api/ws ticket. Tried FIRST; the paths below are the
        //    pre-Dec-2026 `hermes serve` backend discovery, kept as fallback.
        if let gw = gatewayBackendViaControlSocket() { return gw }
        // 1) The desktop app's backend registry (canonical PID).
        var pids: [Int32] = []
        let ownPath = NSHomeDirectory() + "/Library/Application Support/Hermes/backend-ownership.json"
        if let data = FileManager.default.contents(atPath: ownPath),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let arr = obj["backends"] as? [[String: Any]] {
            pids = arr.compactMap { ($0["pid"] as? Int).map(Int32.init) }
        }
        for pid in pids {
            if let info = backendInfo(pid: pid) { return info }
        }
        // 2) Fallback: scan for any live `hermes serve` process.
        guard let out = runCmd("/bin/ps", ["axeww", "-o", "pid=,command="]) else { return nil }
        let ns = out as NSString
        guard let re = try? NSRegularExpression(
            pattern: "^\\s*(\\d+)\\s+\\S*hermes.*serve.*HERMES_DASHBOARD_SESSION_TOKEN=([A-Za-z0-9_\\-]+)") else { return nil }
        for line in out.components(separatedBy: "\n").reversed() {
            if let m = re.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)),
               m.numberOfRanges >= 3 {
                let pidStr = ns.substring(with: m.range(at: 1))
                let token = ns.substring(with: m.range(at: 2))
                if let pid = Int32(pidStr), let port = listenPort(pid: pid) {
                    return BackendInfo(port: port, token: token)
                }
            }
        }
        return nil
    }

    static func backendInfo(pid: Int32) -> BackendInfo? {
        guard let out = runCmd("/bin/ps", ["eww", String(pid)]),
              out.contains("serve") else { return nil }
        let ns = out as NSString
        guard let re = try? NSRegularExpression(pattern: "HERMES_DASHBOARD_SESSION_TOKEN=([A-Za-z0-9_\\-]+)"),
              let m = re.firstMatch(in: out, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let token = ns.substring(with: m.range(at: 1))
        guard let port = listenPort(pid: pid) else { return nil }
        return BackendInfo(port: port, token: token)
    }

    // MARK: v2.25 — gateway control socket (current desktop backend)

    /// One JSON request → one JSON answer line over the gateway control socket
    /// (~/.hermes/gateway.sock). The socket's peer gate (same OS user) is the
    /// auth. Returns nil on any failure — callers fall back to legacy paths.
    static func controlQuery(_ payload: [String: Any]) -> [String: Any]? {
        let path = NSHomeDirectory() + "/.hermes/gateway.sock"
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        path.withCString { cPath in
            withUnsafeMutableBytes(of: &addr.sun_path) { dest in
                _ = strncpy(dest.baseAddress?.assumingMemoryBound(to: CChar.self), cPath, dest.count - 1)
            }
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        // Never hang the connect queue: 5s ceilings on both directions.
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let line = String(data: data, encoding: .utf8) else { return nil }
        // Wire contract: ONE newline-terminated JSON line in, one out.
        var sent = 0
        let bytes = Array((line + "\n").utf8)
        bytes.withUnsafeBufferPointer { buf in
            while sent < buf.count {
                let n = Darwin.send(fd, buf.baseAddress! + sent, buf.count - sent, 0)
                if n <= 0 { return }
                sent += n
            }
        }
        guard sent == bytes.count else { return nil }
        // One line back, then the server closes (wire contract).
        var buf = Data()
        var byte: UInt8 = 0
        while buf.count < 65536 {
            let n = recv(fd, &byte, 1, 0)
            if n <= 0 { break }
            if byte == 0x0A { break }
            buf.append(byte)
        }
        guard !buf.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: buf) as? [String: Any] else { return nil }
        return obj
    }

    /// Identify the running gateway over the control socket, mint an
    /// interactive /api/ws ticket, and hand back a ticketAuth BackendInfo.
    static func gatewayBackendViaControlSocket() -> BackendInfo? {
        guard let ident = controlQuery(["protocol": 1, "id": 1, "verb": "identify"]),
              ident["ok"] as? Bool == true,
              let result = ident["result"] as? [String: Any],
              let origin = result["api_origin"] as? String,
              let instance = result["instance_id"] as? String,
              let profiles = result["served_profiles"] as? [[String: Any]],
              let profile = (profiles.first?["profile_id"] as? String),
              let port = origin.split(separator: ":").last.flatMap({ Int($0) })
        else { return nil }
        guard let tick = controlQuery(["protocol": 1, "id": 1, "verb": "session-ticket",
                                        "params": ["profile_id": profile,
                                                   "instance_id": instance,
                                                   "purpose": "interactive"]]),
              tick["ok"] as? Bool == true,
              let tresult = tick["result"] as? [String: Any],
              let ticket = tresult["ticket"] as? String, !ticket.isEmpty
        else {
            debugLog("gateway: control socket identified but ticket mint failed")
            return nil
        }
        return BackendInfo(port: port, token: ticket, ticketAuth: true)
    }

    static func listenPort(pid: Int32) -> Int? {
        guard let out = runCmd("/usr/sbin/lsof", ["-nP", "-a", "-iTCP", "-sTCP:LISTEN", "-p", String(pid)]) else { return nil }
        let ns = out as NSString
        guard let re = try? NSRegularExpression(pattern: ":(\\d+)\\s+\\(LISTEN\\)"),
              let m = re.firstMatch(in: out, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return Int(ns.substring(with: m.range(at: 1)))
    }
}

// MARK: - App

final class CatcherView: NSView {
    override func mouseDown(with event: NSEvent) {
        (NSApp.delegate as? AppDelegate)?.toggle()
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ p: NSPoint) -> NSView? { self }
}

final class NotchCatcher: NSPanel {
    override var canBecomeKey: Bool { false }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            (NSApp.delegate as? AppDelegate)?.toggle()
            return
        }
        super.sendEvent(event)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var window: KeyablePanel?
    var notchWindow: NotchCatcher?
    var panelVisible = false
    var isAnimating = false

    var scroll = NSScrollView()
    var stack = NSStackView()
    var inputText = InputTextView()
    var scrollInputHeight: NSLayoutConstraint?
    var sessionList = NSStackView()
    var scrollSessions = NSScrollView()
    var modelPopup = NSPopUpButton()
    var sendButton: NSButton?
    var scrollBottomButton: NSButton? = nil
    var scrollBtnTarget: Bool? = nil   // v2.17: last pill visibility target (dedupe fades)
    var scrollButtonShown = false
    var connectionDot: NSView?
    var inputChrome: NSView?
    var currentSession: String? = nil
    var sessions: [SessionInfo] = []
    var sidebarView: NSView?
    var sidebarWidth: NSLayoutConstraint?
    var sidebarToggle: NSButton?
    var sidebarHidden = false
    var panelSize = NSSize(width: 580, height: 660)
    var outlineLayer: CALayer?
    var cardFillLayer: CALayer?
    var pollTimer: Timer? = nil

    // Palette — Hermes white/blue
    let blue = NSColor(srgbRed: 0.10, green: 0.35, blue: 0.95, alpha: 1)
    let blueLight = NSColor(srgbRed: 0.925, green: 0.945, blue: 1.0, alpha: 1)
    let ink = NSColor(srgbRed: 0.12, green: 0.13, blue: 0.16, alpha: 1)
    let subText = NSColor(srgbRed: 0.42, green: 0.45, blue: 0.50, alpha: 1)
    let hairline = NSColor(srgbRed: 0.88, green: 0.89, blue: 0.92, alpha: 1)
    let fieldBg = NSColor(srgbRed: 0.955, green: 0.96, blue: 0.975, alpha: 1)
    let bubbleGray = NSColor(srgbRed: 0.945, green: 0.95, blue: 0.965, alpha: 1)

    // Gateway / live-session state
    let gw = GatewayClient()
    var connected = false
    var runtimeSid: String? = nil          // live UI session id the backend keys events by
    var currentStoredId: String? = nil     // stored (DB) id runtimeSid maps to; "__new__" = created but unlisted
    var pickedStoredId: String? = nil      // explicit sidebar pick (sticky)
    var newDraft = false                  // "＋ New" pressed: next send creates a fresh session
    var justCreated = false                // created session awaiting its first submit (blocks auto-follow)
    var lastCreateError: String? = nil     // v2.26: honest cause for the "Couldn't open a session" bubble
    var followBusy = false
    var resumeDeferred = false
    var lastAutoFollowAt = Date.distantPast
    var lastSessionsRefresh = Date.distantPast
    var sessionsRefreshPending = false
    var lastRefreshSessionsAt = Date.distantPast   // v2.26b: in-function rate limit for refreshSessions
    var sessionsRefreshQueued = false
    var running = false
    var executionGeneration: Int? = nil   // current turn; approval.respond and interrupt must name it
    var waitingForInput = false
    var waitingForApproval = false
    var lastToolName: String? = nil
    var inflightText = ""
    var deltaCount = 0
    var refreshingTranscript = false
    var streamingWrap: NSView? = nil
    var streamingField: SelectableTextView? = nil
    var statusOverlay: NSView? = nil
    var statusLabel: NSTextField? = nil
    var statusDots: TypingDotsView? = nil
    var clip: NSView? = nil
    var cardWrap: NSView? = nil   // v2.17: shadow-carrying card container (open/close transform)
    var bar: NSStackView? = nil
    var bottomZone: NSStackView? = nil   // reserved strip+chip area above the input bar
    var pendingImages: [String] = []
    var imageStrip: NSStackView? = nil
    var imageStripRow: NSView? = nil
    var approvalCard: NSView? = nil
    var approvalButtons: [NSButton] = []
    var pendingApproval: [String: Any]? = nil
    // v2.27: clarify (agent questions) card
    var clarifyCard: NSView? = nil
    var clarifyButtons: [NSButton] = []
    var pendingClarify: [String: Any]? = nil
    var clarifyTextField: NSTextField? = nil
    var lastStreamRender = Date.distantPast
    var streamPaintTimer: Timer? = nil   // v2.25: steady-cadence streaming repaint
    var streamDirty = false
    var lastRenderedStoredId: String? = nil   // v2.29: chat switch renders in parallel with the attach RPC
    var fullTranscript: [(role: String, text: String)] = []   // v2.29: windowed transcript render
    var transcriptLimit = 40          // v2.29: bubbles built per render (was 150 — the chat-switch hitch)
    var lastStreamFollow = Date.distantPast   // v2.29: throttle follow-scroll during streaming paints
    var lastSidebarSignature: String? = nil   // v2.29: skip no-op sidebar rebuilds
    var statusFlashText: String? = nil
    var statusFlashUntil = Date.distantPast

    // v2.21: chat management — pin / rename / delete
    var pinnedSessions: [String] {
        get { UserDefaults.standard.stringArray(forKey: "pinnedSessions") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "pinnedSessions") }
    }
    var renamingSessionId: String? = nil     // inline rename in progress (blocks sidebar rebuilds)
    var renameField: NSTextField? = nil
    var armedDeleteIds: [String: Date] = [:] // delete-confirm arms: id → when armed
    var hoveredSessionId: String? = nil       // keeps hover dots visible across rebuilds
    var expandedOptionsId: String? = nil      // v2.22: row whose ⋮ options are open

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem.button?.title = "▲"
        statusItem.button?.font = NSFont.systemFont(ofSize: 11)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(toggle)
        statusItem.menu = nil
        NSApp.setActivationPolicy(.accessory)
        NSApp.mainMenu = buildAppMenu()   // required for ⌘V paste dispatch
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.buildWindow()
            self.registerHotkey()
            self.gw.onEvent = { [weak self] p in self?.handleGatewayEvent(p) }
            self.gw.onConnected = { [weak self] in self?.handleGatewayConnected() }
            self.gw.onDisconnected = { [weak self] in self?.handleGatewayDisconnected() }
            self.gw.start()
            self.startScrollObserving()
            self.pollTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
                self?.pollActiveSessions()
            }
        }
    }

    func buildWindow() {
        // restore last panel size (persisted in defaults)
        if let saved = UserDefaults.standard.string(forKey: "panelSize2") {
            let parts = saved.split(separator: "x").compactMap { Double($0) }
            if parts.count == 2, parts[0] >= 460, parts[1] >= 500 {
                panelSize = NSSize(width: parts[0], height: parts[1])
            }
        }
        let panelW = panelSize.width, panelH = panelSize.height
        let w = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: panelW + 2 * kShadowMargin, height: panelH + kShadowMargin),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.level = .floating
        w.backgroundColor = .clear
        // Moving: only via the border strips below — the background itself must
        // NOT drag, or text selection clicks anywhere in the panel would move it.
        // v2.17: native window shadow OFF — the card's layer draws its own
        // shadow (see cardWrap below) so the shadow tracks the card during
        // the open/close transform animations (window-server shadow
        // recomputation was the source of the old right-edge flash artifacts).
        w.hasShadow = false
        w.appearance = NSAppearance(named: .aqua)
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.isOpaque = false   // allow true transparency outside the rounded card
        w.minSize = NSSize(width: 460 + 2 * kShadowMargin, height: 500 + kShadowMargin)
        w.hidesOnDeactivate = false   // v2.13: panel never auto-hides; closing is explicit
        w.delegate = self

        // Root: transparent shadow carrier
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor
        w.contentView = root
        root.translatesAutoresizingMaskIntoConstraints = true   // track window frame for resize
        let rl = root.layer!
        rl.backgroundColor = NSColor.clear.cgColor

        outlineLayer = nil
        cardFillLayer = nil

        // Card wrap (v2.17): carries the card's SHADOW as a layer property so
        // it can animate with the card's transform on open/close. The window is
        // the card + kShadowMargin on each side; cardWrap is pinned inside that
        // margin, and the clip (the visible white rounded card) fills cardWrap.
        let cardWrap = NSView()
        cardWrap.wantsLayer = true
        cardWrap.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(cardWrap)
        self.cardWrap = cardWrap
        let cw = cardWrap.layer!
        cw.shadowColor = NSColor.black.cgColor
        cw.shadowOpacity = 0.30
        cw.shadowRadius = 16
        cw.shadowOffset = CGSize(width: 0, height: -6)   // downward, like the old native shadow
        cw.shadowPath = CGPath(roundedRect: CGRect(x: 0, y: 0, width: panelW, height: panelH),
                               cornerWidth: 18, cornerHeight: 18, transform: nil)

        // Clip: everything inside is clipped to the rounded card
        let clip = NSView()
        clip.wantsLayer = true
        clip.translatesAutoresizingMaskIntoConstraints = false
        cardWrap.addSubview(clip)
        self.clip = clip
        let cl = clip.layer!
        cl.cornerRadius = 18
        cl.cornerCurve = .continuous
        cl.masksToBounds = true
        cl.backgroundColor = NSColor.white.cgColor
        cl.borderWidth = 1
        cl.borderColor = NSColor.black.withAlphaComponent(0.08).cgColor
        NSLayoutConstraint.activate([
            cardWrap.topAnchor.constraint(equalTo: root.topAnchor),
            // v2.19 BUG FIX: this constant MUST be NEGATIVE. A.bottom == B.bottom + c
            // moves A's bottom c points DOWN; with +22 the card hung 22pt BELOW the
            // window frame — the input bar + rounded bottom corners were clipped
            // away ("bottom of the window is cut off"). -22 keeps the margin inside.
            cardWrap.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -kShadowMargin),
            cardWrap.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: kShadowMargin),
            cardWrap.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -kShadowMargin),
            clip.topAnchor.constraint(equalTo: cardWrap.topAnchor),
            clip.bottomAnchor.constraint(equalTo: cardWrap.bottomAnchor),
            clip.leadingAnchor.constraint(equalTo: cardWrap.leadingAnchor),
            clip.trailingAnchor.constraint(equalTo: cardWrap.trailingAnchor),
        ])
        debugLog("buildWindow: window \(Int(w.frame.width))x\(Int(w.frame.height)), card \(Int(panelW))x\(Int(panelH)), margin \(Int(kShadowMargin))")

        // Invisible move strips: drag any side of the window to move it.
        // (Replaces the old resize handles — resizing is removed by design;
        //  size still persists via panelSize2 and is restored on relaunch.)
        // Strips are above the content, so keep them thin; the header controls
        // start 12pt below the top edge, so a 10pt top strip clears them.
        // Geometry is bottom-left origin: \"top strip\" pins its BOTTOM to
        // root.bottom + strip (i.e. 10pt above the root's bottom edge = the TOP),
        // \"bottom strip\" pins to root.bottom exactly.
        let strip: CGFloat = 10
        // Left strip: x 0..strip
        do {
            let handle = MoveHandle()
            handle.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(handle)
            NSLayoutConstraint.activate([
                handle.leadingAnchor.constraint(equalTo: cardWrap.leadingAnchor),
                handle.bottomAnchor.constraint(equalTo: cardWrap.bottomAnchor),
                handle.widthAnchor.constraint(equalToConstant: strip),
                handle.heightAnchor.constraint(equalTo: cardWrap.heightAnchor),
            ])
        }
        // Right strip: x W-strip..W
        do {
            let handle = MoveHandle()
            handle.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(handle)
            NSLayoutConstraint.activate([
                handle.trailingAnchor.constraint(equalTo: cardWrap.trailingAnchor),
                handle.bottomAnchor.constraint(equalTo: cardWrap.bottomAnchor),
                handle.widthAnchor.constraint(equalToConstant: strip),
                handle.heightAnchor.constraint(equalTo: cardWrap.heightAnchor),
            ])
        }
        // Top strip: pin TOP to root's top (bottomAnchor+strip would land 10pt
        // above the BOTTOM edge in bottom-left-origin window coords)
        do {
            let handle = MoveHandle()
            handle.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(handle)
            NSLayoutConstraint.activate([
                handle.leadingAnchor.constraint(equalTo: cardWrap.leadingAnchor),
                handle.topAnchor.constraint(equalTo: cardWrap.topAnchor),
                handle.widthAnchor.constraint(equalTo: cardWrap.widthAnchor),
                handle.heightAnchor.constraint(equalToConstant: strip),
            ])
        }
        // Bottom strip: y 0..strip
        do {
            let handle = MoveHandle()
            handle.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(handle)
            NSLayoutConstraint.activate([
                handle.leadingAnchor.constraint(equalTo: cardWrap.leadingAnchor),
                handle.bottomAnchor.constraint(equalTo: cardWrap.bottomAnchor),
                handle.widthAnchor.constraint(equalTo: cardWrap.widthAnchor),
                handle.heightAnchor.constraint(equalToConstant: strip),
            ])
        }

        // v2.23 (PR #1): live edge RESIZE handles restored, with the event-pump
        // fix (the old tracker saw only the mouse-down and quit). Strips MOVE the
        // window; these resize it. Anchored to root (the window incl. shadow
        // margins) so dragging an edge changes the real window frame; corners get
        // bigger hit zones.
        let handles: [(ResizeHandle.Edge, CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (.left,       8.0,  9999.0, 0.0,   0.0),
            (.right,      8.0,  9999.0, -8.0,  0.0),
            (.bottom,     9999.0, 8.0,  0.0,   0.0),
            (.bottomLeft, 20.0, 20.0,  0.0,   0.0),
            (.bottomRight,20.0, 20.0, -20.0,  0.0),
        ]
        for (edge, hw, hh, dx, dy) in handles {
            let h = ResizeHandle(edge: edge)
            h.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(h)
            if edge == .bottomLeft {
                NSLayoutConstraint.activate([
                    h.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                    h.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                    h.widthAnchor.constraint(equalToConstant: hw),
                    h.heightAnchor.constraint(equalToConstant: hh),
                ])
            } else if edge == .bottomRight {
                NSLayoutConstraint.activate([
                    h.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                    h.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                    h.widthAnchor.constraint(equalToConstant: hw),
                    h.heightAnchor.constraint(equalToConstant: hh),
                ])
            } else if edge == .left {
                NSLayoutConstraint.activate([
                    h.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                    h.centerYAnchor.constraint(equalTo: root.centerYAnchor),
                    h.widthAnchor.constraint(equalToConstant: hw),
                    h.heightAnchor.constraint(equalToConstant: hh),
                ])
            } else if edge == .right {
                NSLayoutConstraint.activate([
                    h.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                    h.centerYAnchor.constraint(equalTo: root.centerYAnchor),
                    h.widthAnchor.constraint(equalToConstant: hw),
                    h.heightAnchor.constraint(equalToConstant: hh),
                ])
            } else {
                NSLayoutConstraint.activate([
                    h.centerXAnchor.constraint(equalTo: root.centerXAnchor),
                    h.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                    h.widthAnchor.constraint(equalToConstant: hw),
                    h.heightAnchor.constraint(equalToConstant: hh),
                ])
            }
            _ = dx; _ = dy
        }

        // Sidebar
        let sidebar = NSView()
        sidebar.wantsLayer = true
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        clip.addSubview(sidebar)
        let sl = sidebar.layer!
        sl.backgroundColor = NSColor(srgbRed: 0.965, green: 0.97, blue: 0.985, alpha: 1).cgColor
        let sidebarW: CGFloat = 190

        // Sidebar header — v2.25: the real Hermes wing logo (was a ⌬ text glyph)
        let logo: NSView
        if let wing = wingLogoImage {
            let iv = NSImageView(image: wing)
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.heightAnchor.constraint(equalToConstant: 11).isActive = true
            iv.widthAnchor.constraint(equalToConstant: 11 * wingAspect).isActive = true
            let label = NSTextField(labelWithString: "Hermes")
            label.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
            label.textColor = blue
            let h = NSStackView(views: [iv, label])
            h.spacing = 6
            logo = h
        } else {
            logo = NSTextField(labelWithString: "⌬ Hermes")
            (logo as? NSTextField)?.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
            (logo as? NSTextField)?.textColor = blue
        }
        let newBtn = NSButton(title: "＋ New", target: self, action: #selector(newSession))
        newBtn.isBordered = false
        newBtn.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        newBtn.contentTintColor = blue
        let sideHead = NSStackView(views: [logo, NSView(), newBtn])
        sideHead.spacing = 4
        sideHead.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(sideHead)

        // Sidebar session list
        sessionList = NSStackView()
        sessionList.orientation = .vertical
        sessionList.alignment = .leading
        sessionList.spacing = 1
        sessionList.edgeInsets = NSEdgeInsets(top: 2, left: 8, bottom: 8, right: 8)

        scrollSessions = NSScrollView()
        scrollSessions.translatesAutoresizingMaskIntoConstraints = false
        scrollSessions.hasVerticalScroller = true
        scrollSessions.autohidesScrollers = true
        scrollSessions.drawsBackground = false
        scrollSessions.documentView = sessionList
        sessionList.translatesAutoresizingMaskIntoConstraints = false
        sessionList.widthAnchor.constraint(equalTo: scrollSessions.contentView.widthAnchor, constant: -16).isActive = true
        sidebar.addSubview(scrollSessions)

        let sep1 = NSView()
        sep1.wantsLayer = true
        sep1.translatesAutoresizingMaskIntoConstraints = false
        sep1.layer!.backgroundColor = hairline.cgColor
        sidebar.addSubview(sep1)

        sidebarWidth = sidebar.widthAnchor.constraint(equalToConstant: sidebarW)
        NSLayoutConstraint.activate([
            sidebar.topAnchor.constraint(equalTo: clip.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: clip.bottomAnchor),
            sidebar.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            sidebarWidth!,
        ])
        sidebarView = sidebar

        NSLayoutConstraint.activate([
            sideHead.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 14),
            sideHead.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 14),
            sideHead.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -10),
            sideHead.heightAnchor.constraint(equalToConstant: 22),

            sep1.topAnchor.constraint(equalTo: sideHead.bottomAnchor, constant: 10),
            sep1.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 12),
            sep1.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -12),
            sep1.heightAnchor.constraint(equalToConstant: 1),

            scrollSessions.topAnchor.constraint(equalTo: sep1.bottomAnchor, constant: 6),
            scrollSessions.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -8),
            scrollSessions.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            scrollSessions.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
        ])

        // Main column
        // Header: model picker
        let modelLabel = NSTextField(labelWithString: "Model")
        modelLabel.font = NSFont.systemFont(ofSize: 11)
        modelLabel.textColor = subText
        modelPopup = NSPopUpButton()
        modelPopup.addItems(withTitles: ["Default", "glm-5.3-flash", "glm-5.3", "claude-opus-5.5", "gpt-5.2", "gemini-3-pro"])
        modelPopup.font = NSFont.systemFont(ofSize: 11)
        let head = NSStackView(views: [NSView(), modelLabel, modelPopup])
        head.spacing = 6
        head.translatesAutoresizingMaskIntoConstraints = false
        clip.addSubview(head)

        let dot = NSView()
        dot.wantsLayer = true
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.layer!.cornerRadius = 3.5
        dot.layer!.backgroundColor = NSColor(srgbRed: 0.72, green: 0.75, blue: 0.80, alpha: 1).cgColor
        dot.toolTip = "Hermes is not connected"
        clip.addSubview(dot)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
            dot.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 16),
            dot.centerYAnchor.constraint(equalTo: head.centerYAnchor),
        ])
        connectionDot = dot

        // Sidebar hide/show toggle: small pill chip left of the Model picker
        let sideToggle = NSButton(title: "◧", target: self, action: #selector(toggleSidebar))
        sideToggle.isBordered = false
        sideToggle.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        sideToggle.contentTintColor = subText
        sideToggle.wantsLayer = true
        sideToggle.layer!.backgroundColor = fieldBg.cgColor
        sideToggle.layer!.cornerRadius = 9
        sideToggle.layer!.cornerCurve = .continuous
        sideToggle.layer!.borderWidth = 1
        sideToggle.layer!.borderColor = hairline.cgColor
        sideToggle.translatesAutoresizingMaskIntoConstraints = false
        sideToggle.toolTip = "Hide/show chat list"
        clip.addSubview(sideToggle)
        NSLayoutConstraint.activate([
            sideToggle.trailingAnchor.constraint(equalTo: modelLabel.leadingAnchor, constant: -8),
            sideToggle.centerYAnchor.constraint(equalTo: head.centerYAnchor),
            sideToggle.widthAnchor.constraint(equalToConstant: 26),
            sideToggle.heightAnchor.constraint(equalToConstant: 24),
        ])
        sidebarToggle = sideToggle

        // Chat area
        scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        stack = NotchStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 20, bottom: 12, right: 20)
        scroll.documentView = stack
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor, constant: -32).isActive = true
        clip.addSubview(scroll)

        let sep2 = NSView()
        sep2.wantsLayer = true
        sep2.translatesAutoresizingMaskIntoConstraints = false
        sep2.layer!.backgroundColor = hairline.cgColor
        clip.addSubview(sep2)

        // Input bar: field + square send button, both 34pt tall.
        let send = NSButton(title: "↑", target: self, action: #selector(sendClicked))
        send.isBordered = false
        send.font = NSFont.systemFont(ofSize: 14, weight: .bold)
        send.contentTintColor = .white
        send.identifier = NSUserInterfaceItemIdentifier("send")
        send.wantsLayer = true
        send.layer!.backgroundColor = blue.cgColor
        send.layer!.cornerRadius = 10
        send.layer!.cornerCurve = .continuous
        sendButton = send

        let field = NSView()
        field.wantsLayer = true
        field.translatesAutoresizingMaskIntoConstraints = false
        let fl = field.layer!
        fl.backgroundColor = fieldBg.cgColor
        fl.cornerRadius = 14
        fl.cornerCurve = .continuous
        fl.borderWidth = 1
        fl.borderColor = hairline.cgColor

        let scrollInput = NSScrollView()
        scrollInput.translatesAutoresizingMaskIntoConstraints = false
        scrollInput.hasVerticalScroller = true
        scrollInput.autohidesScrollers = true
        scrollInput.drawsBackground = false
        let tv = InputTextView()
        // dropped/pasted image → thumbnail chip above the input bar (v2.7)
        tv.onImageDrop = { [weak self] path in
            self?.addPendingImage(path)
        }
        tv.isRichText = false
        tv.font = NSFont.systemFont(ofSize: 13)
        tv.textColor = ink
        tv.drawsBackground = false
        tv.isEditable = true
        tv.isSelectable = true
        tv.minSize = NSSize(width: 0, height: 20)
        tv.maxSize = NSSize(width: 4000, height: 4000)
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width, .height]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainerInset = NSSize(width: 2, height: 9)
        tv.delegate = self
        tv.onFocus = { [weak self] focused in
            guard let self, let layer = self.inputChrome?.layer else { return }
            let color = (focused ? self.blue.withAlphaComponent(0.55) : self.hairline).cgColor
            let anim = CABasicAnimation(keyPath: "borderColor")
            anim.fromValue = layer.borderColor
            anim.toValue = color
            anim.duration = 0.16
            layer.add(anim, forKey: "borderColor")
            layer.borderColor = color
        }
        tv.string = ""
        tv.frame = NSRect(x: 0, y: 0, width: 280, height: 50)
        scrollInput.documentView = tv
        field.addSubview(scrollInput)
        scrollInput.topAnchor.constraint(equalTo: field.topAnchor).isActive = true
        scrollInput.leadingAnchor.constraint(equalTo: field.leadingAnchor).isActive = true
        scrollInput.trailingAnchor.constraint(equalTo: field.trailingAnchor).isActive = true
        scrollInput.bottomAnchor.constraint(equalTo: field.bottomAnchor).isActive = true
        inputText = tv
        inputChrome = field
        scrollInputHeight = scrollInput.heightAnchor.constraint(equalToConstant: 34)
        scrollInputHeight!.isActive = true

        let bar = NSStackView(views: [field, send])
        bar.spacing = 8
        bar.alignment = .centerY
        bar.translatesAutoresizingMaskIntoConstraints = false
        clip.addSubview(bar)
        self.bar = bar
        field.widthAnchor.constraint(equalTo: bar.widthAnchor, constant: -42).isActive = true
        send.widthAnchor.constraint(equalToConstant: 34).isActive = true
        send.heightAnchor.constraint(equalToConstant: 34).isActive = true

        NSLayoutConstraint.activate([
            head.topAnchor.constraint(equalTo: clip.topAnchor, constant: 12),
            head.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 32),
            head.trailingAnchor.constraint(equalTo: clip.trailingAnchor, constant: -14),
            head.heightAnchor.constraint(equalToConstant: 26),

            scroll.topAnchor.constraint(equalTo: head.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: sep2.topAnchor, constant: -8),

            sep2.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 14),
            sep2.trailingAnchor.constraint(equalTo: clip.trailingAnchor, constant: -14),
            sep2.heightAnchor.constraint(equalToConstant: 1),
        ])

        // Bottom zone (v2.14): a reserved LAYOUT row between the separator and
        // the input bar. The image strip and the status chip live HERE, inside
        // the layout — so when they appear the chat area SHRINKS and pushes
        // text up, instead of the strip floating over the transcript.
        let zone = NSStackView()
        zone.orientation = .vertical
        zone.alignment = .leading
        zone.spacing = 6
        zone.translatesAutoresizingMaskIntoConstraints = false
        clip.addSubview(zone)
        NSLayoutConstraint.activate([
            zone.topAnchor.constraint(equalTo: sep2.bottomAnchor, constant: 8),
            zone.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -8),
            zone.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 16),
            zone.trailingAnchor.constraint(equalTo: clip.trailingAnchor, constant: -16),

            bar.bottomAnchor.constraint(equalTo: clip.bottomAnchor, constant: -14),
            bar.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 16),
            bar.trailingAnchor.constraint(equalTo: clip.trailingAnchor, constant: -16),
        ])
        bottomZone = zone

        w.initialFirstResponder = inputText
        window = w

        // Floating "jump to bottom" pill, bottom-right of the chat area
        let jump = NSButton(title: "↓", target: self, action: #selector(jumpToBottom))
        jump.isBordered = false
        jump.font = NSFont.systemFont(ofSize: 15, weight: .bold)
        jump.contentTintColor = blue
        jump.wantsLayer = true
        jump.layer!.backgroundColor = NSColor.white.cgColor
        jump.layer!.cornerRadius = 16
        jump.layer!.cornerCurve = .continuous
        jump.layer!.borderWidth = 1
        jump.layer!.borderColor = hairline.cgColor
        jump.layer!.shadowColor = NSColor.black.cgColor
        jump.layer!.shadowOpacity = 0.15
        jump.layer!.shadowRadius = 4
        jump.layer!.shadowOffset = CGSize(width: 0, height: -1)
        jump.translatesAutoresizingMaskIntoConstraints = false
        jump.isHidden = true
        clip.addSubview(jump)
        NSLayoutConstraint.activate([
            jump.widthAnchor.constraint(equalToConstant: 32),
            jump.heightAnchor.constraint(equalToConstant: 32),
            jump.trailingAnchor.constraint(equalTo: clip.trailingAnchor, constant: -24),
            jump.bottomAnchor.constraint(equalTo: sep2.topAnchor, constant: -12),
        ])
        scrollBottomButton = jump
        jump.toolTip = "Jump to latest messages"

        rebuildSidebar(sqliteSessions: loadSessions())
        showEmptyPlaceholder()
        buildNotchCatcher()
        updateSendButton()
        updateScrollButton()
    }

    // MARK: Empty-state placeholder (logo + wordmark, centered)
    var emptyPlaceholder: NSView?

    func showEmptyPlaceholder() {
        emptyPlaceholder?.removeFromSuperview()
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false

        // v2.25: the Hermes wing logo, big and centered (was a ⌬ text glyph)
        let logo: NSView
        if let wing = wingLogoImage {
            let iv = NSImageView(image: wing)
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.heightAnchor.constraint(equalToConstant: 52).isActive = true
            iv.widthAnchor.constraint(equalToConstant: 52 * wingAspect).isActive = true
            logo = iv
        } else {
            let g = NSTextField(labelWithString: "⌬")
            g.font = NSFont.systemFont(ofSize: 44, weight: .light)
            g.textColor = blue.withAlphaComponent(0.85)
            g.alignment = .center
            logo = g
        }

        let wordmark = NSTextField(labelWithString: "Hermes")
        wordmark.font = NSFont.systemFont(ofSize: 22, weight: .semibold)
        wordmark.textColor = blue
        wordmark.alignment = .center

        let stackV = NSStackView(views: [logo, wordmark])
        stackV.orientation = .vertical
        stackV.spacing = 6
        stackV.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(stackV)
        NSLayoutConstraint.activate([
            stackV.centerXAnchor.constraint(equalTo: v.centerXAnchor),
            stackV.centerYAnchor.constraint(equalTo: v.centerYAnchor, constant: -40),
        ])
        scroll.documentView = stack
        stack.addArrangedSubview(v)
        v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        v.heightAnchor.constraint(equalToConstant: 380).isActive = true
        emptyPlaceholder = v
        animateRowIn(v, duration: 0.3)   // v2.17: empty state fades in gently
        scrollToDate()
    }

    func clearPlaceholderIfPresent() {
        if let p = emptyPlaceholder {
            stack.removeArrangedSubview(p)
            p.removeFromSuperview()
            emptyPlaceholder = nil
        }
    }

    // MARK: Notch click-catcher

    func buildNotchCatcher() {
        guard let screen = NSScreen.main else { return }
        let f = screen.frame
        let notchW: CGFloat = 200, notchH: CGFloat = 34
        let notchRect = NSRect(x: f.midX - notchW/2, y: f.maxY - notchH, width: notchW, height: notchH)
        let nw = NotchCatcher(
            contentRect: notchRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        nw.isReleasedWhenClosed = false
        nw.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        nw.backgroundColor = .clear
        nw.isOpaque = false
        nw.hasShadow = false
        nw.ignoresMouseEvents = false
        nw.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let v = CatcherView()
        v.wantsLayer = true
        nw.contentView = v
        nw.makeKeyAndOrderFront(nil)
        notchWindow = nw
    }

    // MARK: Sidebar sessions

    @objc func toggleSidebar() {
        guard let sb = sidebarView, let wConstraint = sidebarWidth else { return }
        sidebarHidden.toggle()
        if !sidebarHidden { sb.isHidden = false }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.32
            ctx.timingFunction = notchTiming(true)
            ctx.allowsImplicitAnimation = true
            wConstraint.animator().constant = sidebarHidden ? 0 : 190
        }, completionHandler: {
            if self.sidebarHidden { sb.isHidden = true }
        })
        sidebarToggle?.contentTintColor = sidebarHidden ? self.blue : self.subText
    }

    func persistSize() {
        if let w = window {
            // v2.18: window = card + side margins + bottom margin; persist the CARD size
            panelSize = NSSize(width: w.frame.width - 2 * kShadowMargin, height: w.frame.height - kShadowMargin)
            UserDefaults.standard.set("\(Int(panelSize.width))x\(Int(panelSize.height))", forKey: "panelSize2")
            updateShadowPath()
        }
    }

    func updateShadowPath() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cardWrap?.layer?.shadowPath = CGPath(roundedRect: CGRect(x: 0, y: 0, width: panelSize.width, height: panelSize.height),
                                             cornerWidth: 18, cornerHeight: 18, transform: nil)
        CATransaction.commit()
    }

    /// Rebuild the sidebar from whatever the freshest session list is (RPC when connected, SQLite otherwise).
    /// v2.26b: rate-limited INSIDE the function — panel opens, the 4s poll and
    /// sessions.changed bursts could stack 8+ full (live+stored) list cycles per
    /// second (each 2 RPCs + a sidebar rebuild), momentarily starving the DB
    /// writer a session.create needs (transient storage_unavailable). Max one
    /// refresh per second, with one trailing catch-up so the last state always
    /// lands.
    func refreshSessions() {
        let now = Date()
        let since = now.timeIntervalSince(lastRefreshSessionsAt)
        if since < 1.0 {
            if !sessionsRefreshQueued {
                sessionsRefreshQueued = true
                DispatchQueue.main.asyncAfter(deadline: .now() + (1.0 - since)) { [weak self] in
                    guard let self else { return }
                    self.sessionsRefreshQueued = false
                    self.refreshSessions()
                }
            }
            return
        }
        lastRefreshSessionsAt = now
        if gw.connected {
            // v2.26: the canonical session.list defaults to scope=live, which
            // lists ONLY the 3-4 open runtime sessions, and scope=stored EXCLUDES
            // any session that is currently live — one call alone either showed a
            // handful of chats or a history missing the open desktop ones. Fetch
            // BOTH and merge (live first, then stored, deduped by id) so the
            // sidebar shows the full history plus the currently-open chats.
            gw.request("session.list", ["scope": "live", "limit": 50]) { [weak self] liveFrame in
                guard let self else { return }
                guard let liveRes = liveFrame?["result"] as? [String: Any],
                      let liveRows = liveRes["sessions"] as? [[String: Any]] else {
                    self.refreshSessionsSQLite()
                    return
                }
                self.gw.request("session.list", ["scope": "stored", "limit": 50]) { [weak self] storedFrame in
                    guard let self else { return }
                    var rows = liveRows
                    if let storedRes = storedFrame?["result"] as? [String: Any],
                       let storedRows = storedRes["sessions"] as? [[String: Any]] {
                        let liveIds = Set(liveRows.compactMap { $0["id"] as? String })
                        rows.append(contentsOf: storedRows.filter { row in
                            guard let id = row["id"] as? String, !id.isEmpty else { return false }
                            return !liveIds.contains(id)
                        })
                    }
                    self.sessions = rows.compactMap { row in
                        guard let id = row["id"] as? String, !id.isEmpty else { return nil }
                        var title = row["title"] as? String ?? ""
                        if title.isEmpty {
                            let pv = row["preview"] as? String ?? ""
                            title = pv.isEmpty ? "Untitled" : String(pv.prefix(24)) + "…"
                        }
                        if title.count > 26 { title = String(title.prefix(26)) + "…" }
                        let ts = (row["started_at"] as? Double) ?? Double(jsonInt(row["started_at"]) ?? 0)
                        return SessionInfo(id: id, title: title, preview: row["preview"] as? String ?? "",
                                           lastActive: ts > 0 ? sessionClock.string(from: Date(timeIntervalSince1970: ts)) : "")
                    }
                    self.rebuildSidebar(sqliteSessions: nil)
                    debugLog("sidebar: \(self.sessions.count) chats (live \(liveRows.count) + stored rest)")
                    self.autoFollowIfNeeded(rows)
                }
            }
        } else {
            refreshSessionsSQLite()
        }
    }

    func refreshSessionsSQLite() {
        sessions = loadSessions()
        rebuildSidebar(sqliteSessions: nil)
    }

    func rebuildSidebar(sqliteSessions: [SessionInfo]?) {
        if let s = sqliteSessions { sessions = s }
        // v2.21: an inline rename in progress — rebuilding would destroy the
        // editor mid-typing; the rename ends with its own rebuild.
        if renamingSessionId != nil { return }
        // v2.21: pinned chats sort to the top.
        let pins = pinnedSessions
        sessions = sessions.filter { pins.contains($0.id) } + sessions.filter { !pins.contains($0.id) }
        // v2.29: DIFF-SKIP. The 4s poll + sessions.changed bursts rebuild all
        // rows every few seconds even when the list is byte-identical — constant
        // view churn for nothing. If the signature matches, the on-screen sidebar
        // is already correct (hover/expanded state included); do nothing.
        let sig = sessions.map { "\($0.id)|\($0.title)|\($0.lastActive)" }.joined(separator: ";")
            + "|pins=" + pins.joined(separator: ",")
            + "|sel=\(pickedStoredId ?? "")/\(currentStoredId ?? "")"
            + "|armed=" + armedDeleteIds.keys.sorted().joined(separator: ",")
            + "|expand=\(expandedOptionsId ?? "")"
        if sig == lastSidebarSignature { return }
        lastSidebarSignature = sig
        for v in sessionList.arrangedSubviews { sessionList.removeArrangedSubview(v); v.removeFromSuperview() }
        if sessions.isEmpty {
            let none = NSTextField(labelWithString: "No sessions yet")
            none.font = NSFont.systemFont(ofSize: 11)
            none.textColor = subText
            sessionList.addArrangedSubview(none)
            return
        }
        var isFirst = true
        for s in sessions.prefix(14) {
            if !isFirst {
                let sep = NSView()
                sep.wantsLayer = true
                sep.translatesAutoresizingMaskIntoConstraints = false
                sep.layer!.backgroundColor = hairline.cgColor
                sep.heightAnchor.constraint(equalToConstant: 1).isActive = true
                sessionList.addArrangedSubview(sep)
                sep.widthAnchor.constraint(equalTo: sessionList.widthAnchor).isActive = true
            }
            isFirst = false
            let rowContainer = makeSessionRowContainer(s, pinned: pins.contains(s.id))
            sessionList.addArrangedSubview(rowContainer)
            // v2.21a: width tie to the list is safe only AFTER the view is in
            // the hierarchy (activating before addArrangedSubview throws).
            rowContainer.widthAnchor.constraint(equalTo: sessionList.widthAnchor).isActive = true
        }
    }

    /// v2.22: one sidebar row = chat button + ⋮ (revealed after a 3s hover;
    /// clicking it shows the 📌 ✎ 🗑 options).
    private func makeSessionRowContainer(_ s: SessionInfo, pinned: Bool) -> NSView {
        let display = SessionInfo(id: s.id, title: (pinned ? "📌 " : "") + s.title,
                                  preview: s.preview, lastActive: s.lastActive)
        let row = SessionRow(info: display, target: self, action: #selector(sessionPicked(_:)))
        row.applySelected(s.id == pickedStoredId || s.id == currentStoredId)
        row.frame = NSRect(x: 0, y: 0, width: 116, height: 24)

        func actionBtn(_ title: String, _ action: Selector, _ tip: String) -> NSButton {
            let b = NSButton(title: title, target: self, action: action)
            b.identifier = NSUserInterfaceItemIdentifier(s.id)
            b.isBordered = false
            b.font = NSFont.systemFont(ofSize: 10)
            b.contentTintColor = subText
            b.toolTip = tip
            b.wantsLayer = true
            b.layer!.cornerRadius = 4
            return b
        }
        let pin = actionBtn(pinned ? "📍" : "📌", #selector(pinClicked(_:)), pinned ? "Unpin chat" : "Pin chat")
        if pinned { pin.contentTintColor = blue }
        let ren = actionBtn("✎", #selector(renameClicked(_:)), "Rename chat")
        let del = actionBtn("🗑", #selector(deleteClicked(_:)), "Delete chat")
        let armed = armedDeleteIds[s.id].map { Date().timeIntervalSince($0) < 3 } ?? false
        if armed {
            del.title = "✓?"
            del.font = NSFont.systemFont(ofSize: 9, weight: .bold)
            del.contentTintColor = NSColor.white
            del.layer!.backgroundColor = NSColor.systemRed.withAlphaComponent(0.85).cgColor
        }
        pin.frame = NSRect(x: 117, y: 3, width: 18, height: 18)
        ren.frame = NSRect(x: 136, y: 3, width: 18, height: 18)
        del.frame = NSRect(x: 155, y: 3, width: 18, height: 18)

        // v2.22: the ⋮ dots button — hidden by default; 3s hover reveals it,
        // clicking it reveals the pin/rename/delete options.
        let dots = actionBtn("⋮", #selector(dotsClicked(_:)), "Chat options")
        dots.font = NSFont.systemFont(ofSize: 13, weight: .bold)
        dots.frame = NSRect(x: 152, y: 2, width: 18, height: 20)
        dots.isHidden = true

        let container = SessionRowView(id: s.id, row: row, actions: [pin, ren, del], dots: dots)
        container.forceShowActions = armed
        container.onHover = { [weak self, weak container] inside in
            guard let self, let container else { return }
            if inside {
                // v2.22: hover starts a 3s dwell timer; leaving cancels it.
                self.hoveredSessionId = container.sessionID
                container.startDwell()
            } else {
                container.cancelDwell()
                self.hoveredSessionId = (self.hoveredSessionId == container.sessionID ? nil : self.hoveredSessionId)
                // hide dots when the mouse leaves; collapse expanded options too
                container.setDotsVisible(false)
                if self.expandedOptionsId == container.sessionID {
                    self.expandedOptionsId = nil
                    container.setActionsVisible(false)
                }
            }
        }
        // v2.22: restore state across rebuilds. CRITICAL: isHidden defaults to
        // false, so a fresh row must EXPLICITLY hide the action buttons — this
        // missing else-branch is why the icons sat on every row covering the
        // names. forceShowActions (armed delete) still wins inside.
        container.setActionsVisible(expandedOptionsId == s.id)
        if hoveredSessionId == s.id {
            // v2.22b: the mouse is still on this row but the DWELL TIMER died
            // with the old container — background rebuilds (sessions.changed,
            // every few seconds while the backend writes) were resetting the
            // 3s dwell mid-hover, so the dots flickered away. Show them now
            // (dwell already elapsed once) instead of restarting the clock.
            container.setDotsVisible(true)
        }
        container.translatesAutoresizingMaskIntoConstraints = false
        // v2.21a: do NOT activate the width constraint here — the container is
        // not yet in sessionList's hierarchy, and AppKit throws ("views not in
        // the same window") → SIGABRT at launch. rebuildSidebar activates it
        // AFTER addArrangedSubview, same as the separator rows above.
        container.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return container
    }

    /// Auto-follow: with no explicit pick, attach to the most recent session so
    /// conversations started in the Hermes app show up here live. Skipped while
    /// a turn is running or a just-created draft awaits its first message.
    func autoFollowIfNeeded(_ rows: [[String: Any]]) {
        guard pickedStoredId == nil, !newDraft, !justCreated, !followBusy,
              let top = rows.first,
              let topId = top["id"] as? String, !topId.isEmpty else { return }
        if runtimeSid == nil || currentStoredId == nil || (topId != currentStoredId && !running) {
            guard Date().timeIntervalSince(lastAutoFollowAt) > 3 else { return }
            lastAutoFollowAt = Date()
            debugLog("autoFollow: attaching to \(topId)")
            resumeStored(topId)
        }
    }

    @objc func sessionPicked(_ sender: SessionRow) {
        pickedStoredId = sender.info.id
        newDraft = false
        runtimeSid = nil
        currentStoredId = sender.info.id
        running = false
        waitingForInput = false
        waitingForApproval = false
        inflightText = ""
        pendingApproval = nil
        pendingClarify = nil   // v2.27: the question belonged to the old session
        removeClarifyCard()
        removeStreamingBubble()
        if gw.connected {
            // v2.29: render from the DB RIGHT AWAY — the transcript used to wait
            // for the session.resume RPC round trip before the first bubble was
            // even read, which read as "takes forever to switch chats". The attach
            // runs in parallel and skips its own re-render when this chat is
            // already on screen (lastRenderedStoredId guard in resumeStored).
            rerenderTranscript()
            resumeStored(sender.info.id)
        } else {
            rerenderTranscript()
            window?.makeFirstResponder(inputText)
        }
    }

    @objc func newSession() {
        pickedStoredId = nil
        newDraft = true
        justCreated = false
        runtimeSid = nil
        currentStoredId = nil
        running = false
        waitingForInput = false
        waitingForApproval = false
        inflightText = ""
        pendingApproval = nil
        pendingClarify = nil   // v2.27
        removeClarifyCard()
        removeStreamingBubble()
        renderTranscript([])
        window?.makeFirstResponder(inputText)
    }

    // MARK: Chat management (v2.21)

    /// v2.22: ⋮ clicked — reveal the pin/rename/delete options for this row
    /// (clicking a different row's ⋮ collapses the previous one).
    @objc func dotsClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        // collapse any other expanded row first
        if let prev = expandedOptionsId, prev != id,
           let prevContainer = sessionList.arrangedSubviews.first(where: { ($0 as? SessionRowView)?.sessionID == prev }) as? SessionRowView {
            prevContainer.setActionsVisible(false)
        }
        if expandedOptionsId == id {
            // toggle off
            if let c = sessionList.arrangedSubviews.first(where: { ($0 as? SessionRowView)?.sessionID == id }) as? SessionRowView {
                c.setActionsVisible(false)
            }
            expandedOptionsId = nil
        } else {
            if let c = sessionList.arrangedSubviews.first(where: { ($0 as? SessionRowView)?.sessionID == id }) as? SessionRowView {
                c.setActionsVisible(true)
            }
            expandedOptionsId = id
        }
    }

    @objc func pinClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        var pins = pinnedSessions
        if let i = pins.firstIndex(of: id) { pins.remove(at: i) } else { pins.append(id) }
        pinnedSessions = pins
        rebuildSidebar(sqliteSessions: nil)
    }

    @objc func deleteClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        if let armedAt = armedDeleteIds[id], Date().timeIntervalSince(armedAt) < 3 {
            armedDeleteIds[id] = nil
            performDelete(id)
        } else {
            // two-step confirm: 🗑 → ✓? (red) for 3s, click again to really delete
            armedDeleteIds[id] = Date()
            rebuildSidebar(sqliteSessions: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) { [weak self] in
                guard let self else { return }
                if let t = self.armedDeleteIds[id], Date().timeIntervalSince(t) >= 3 {
                    self.armedDeleteIds[id] = nil
                    self.rebuildSidebar(sqliteSessions: nil)
                }
            }
        }
    }

    private func performDelete(_ stored: String) {
        // never delete the chat the agent is actively replying in
        if running && (currentStoredId == stored || pickedStoredId == stored) {
            flashStatus("Wait for the reply to finish first")
            return
        }
        // v2.26: the canonical gateway authority no longer serves session.delete
        // (or session.close) over the WS, so the RPC flow is gone — delete the
        // row + messages directly (the same direct-WRITE path renameSession has
        // used since v2.22). If it's the chat we're attached to, drop our
        // runtime binding first so the next send starts a fresh chat.
        let deletingOpenChat = (currentStoredId == stored || pickedStoredId == stored)
        let ok = DatabaseHelper.deleteSession(sessionID: stored)
        if !ok {
            debugLog("delete failed (sqlite): \(stored)")
            flashStatus("Couldn't delete — chat not found")
            return
        }
        debugLog("deleted session \(stored)")
        if deletingOpenChat {
            runtimeSid = nil
            currentStoredId = nil
            pickedStoredId = nil
            running = false
            inflightText = ""
            newDraft = true        // next send starts a fresh chat, not the neighbour
            removeStreamingBubble()
            renderTranscript([])
        }
        sessions.removeAll { $0.id == stored }
        if !pinnedSessions.isEmpty, pinnedSessions.contains(stored) {
            pinnedSessions.removeAll { $0 == stored }
        }
        armedDeleteIds[stored] = nil
        if expandedOptionsId == stored { expandedOptionsId = nil }
        rebuildSidebar(sqliteSessions: nil)
        flashStatus("Chat deleted")
    }

    @objc func renameClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue, renamingSessionId == nil else { return }
        guard let container = sessionList.arrangedSubviews.first(where: { ($0 as? SessionRowView)?.sessionID == id }) as? SessionRowView else {
            debugLog("renameClicked: container NOT FOUND for \(id)")
            return }
        debugLog("renameClicked: opening editor for \(id)")
        let current = sessions.first(where: { $0.id == id })?.title ?? ""
        renamingSessionId = id
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 174, height: 24))
        field.font = NSFont.systemFont(ofSize: 11.5)
        field.textColor = ink
        field.backgroundColor = NSColor.white
        field.isBordered = true
        field.bezelStyle = .roundedBezel
        field.focusRingType = .exterior
        field.stringValue = current
        field.delegate = self
        container.addSubview(field)
        renameField = field
        // v2.22a: focus + select-all SYNCHRONOUSLY. The old deferred-0.01s
        // selectText(nil) block ended the just-started editing session the
        // instant it ran (controlTextDidEndEditing fired the same second the
        // editor opened, saving the UNCHANGED title — rename looked dead).
        // makeFirstResponder already selects a fresh field editor's content
        // when the field's stringValue is set; selectAll only if it didn't.
        let focused = window?.makeFirstResponder(field) ?? false
        debugLog("rename: makeFirstResponder -> \(focused)")
        if focused, let ed = field.currentEditor() {
            ed.selectAll(nil)
        }
    }

    func endRename(save: Bool) {
        guard let id = renamingSessionId, let field = renameField else { return }
        renamingSessionId = nil
        renameField = nil
        let newTitle = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        debugLog("endRename(save=\(save)) id=\(id) newTitle='\(newTitle.prefix(40))'")
        field.removeFromSuperview()
        guard save, !newTitle.isEmpty, newTitle != sessions.first(where: { $0.id == id })?.title else {
            rebuildSidebar(sqliteSessions: nil)
            return
        }
        if DatabaseHelper.renameSession(sessionID: id, name: newTitle) {
            if let idx = sessions.firstIndex(where: { $0.id == id }) {
                sessions[idx] = SessionInfo(id: id, title: String(newTitle.prefix(26)),
                                            preview: sessions[idx].preview, lastActive: sessions[idx].lastActive)
            }
            flashStatus("Renamed")
        } else {
            flashStatus("Couldn't rename — is the Hermes app open?")
        }
        rebuildSidebar(sqliteSessions: nil)
    }

    var selectedModel: String? {
        let t = modelPopup.titleOfSelectedItem
        return (t == nil || t == "Default") ? nil : t
    }

    // MARK: Gateway wiring

    func handleGatewayConnected() {
        connected = true
        runtimeSid = nil
        currentStoredId = nil
        lastAutoFollowAt = Date.distantPast
        updateSendButton()
        refreshSessions()
    }

    func handleGatewayDisconnected() {
        connected = false
        running = false
        waitingForInput = false
        waitingForApproval = false
        pendingApproval = nil
        pendingClarify = nil   // v2.27
        executionGeneration = nil
        removeApprovalCard()
        removeClarifyCard()
        lastToolName = nil
        inflightText = ""
        removeStreamingBubble()
        updateStatusRow()
        updateSendButton()
        refreshSessions()
    }

    func handleGatewayEvent(_ params: [String: Any]) {
        let type = params["type"] as? String ?? ""
        let sid = params["session_id"] as? String ?? ""
        let payload = params["payload"] as? [String: Any] ?? [:]
        if let g = jsonInt(payload["execution_generation"]) ?? jsonInt(params["execution_generation"]),
           sid.isEmpty || sid == runtimeSid || runtimeSid == nil,
           g >= (executionGeneration ?? -1) {
            executionGeneration = g
        }
        let isMine = (sid == runtimeSid) || runtimeSid == nil
        switch type {
        case "sessions.changed":
            scheduleSessionsRefresh()
        case "message.start":
            guard isMine else { return }
            running = true
            lastToolName = nil
            waitingForInput = false
            inflightText = ""
            deltaCount = 0
            removeStreamingBubble()
            updateStatusRow()
            // v2.20: NO rerenderTranscript here. This fires at EVERY segment of
            // a turn and rebuilt the whole stack (up to 150 markdown re-parses)
            // mid-conversation — a visible hitch exactly when a new segment
            // starts. Sealed segments are already real rows in the stack
            // (sealStreamingBubble keeps them), so the DB rebuild is redundant
            // here; message.complete's delayed rerender resyncs authoritatively.
        case "message.delta":
            guard isMine else { return }
            running = true
            if let t = payload["text"] as? String {
                inflightText += t
                deltaCount += 1
                updateStreamingBubble()
            }
            updateStatusRow()
        case "message.interim":
            guard isMine else { return }
            if let t = payload["text"] as? String, !t.isEmpty {
                // Sealed commentary segment (or pre-nudge final answer): complete it
                // into the transcript NOW so every segment is visible the moment it
                // lands — mirrors the desktop's finalizeInterimAssistantMessage
                // (interim-sealing): seal the live streaming row in place when one
                // exists, else emit a standalone interim bubble. Prior segments are
                // NEVER dropped.
                if streamingWrap != nil {
                    debugLog("interim seal (freeze live bubble): \(t.prefix(60))")
                    sealStreamingBubble(with: t)
                } else {
                    debugLog("interim seal (standalone bubble): \(t.prefix(60))")
                    clearPlaceholderIfPresent()
                    inflightText = ""
                    addBubble(t, role: "assistant")
                }
                scrollToDate()
            }
        case "message.complete":
            guard isMine else { return }
            running = false
            stopStreamPaintTimer()   // v2.25: turn over — no more stream paints
            lastToolName = nil
            waitingForInput = false
            // v2.18: SEAL the live bubble in place instead of removing it.
            // The old remove → rerender-at-0.3s left a ~300ms window where the
            // finished answer was GONE from the screen ("the answer becomes
            // invisible for a little while, before coming back"). Sealing
            // keeps it visible; the delayed DB rerender below then replaces it
            // with the authoritative row.
            let finalText = inflightText
            if !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, streamingWrap != nil {
                debugLog("complete: sealing final bubble (\(finalText.prefix(40)))")
                sealStreamingBubble(with: finalText)
                pendingFinalText = finalText   // DB-sync safety net (rerenderTranscriptNow)
            } else {
                removeStreamingBubble()
            }
            updateStatusRow()
            rerenderTranscript(delay: 0.3)
            scheduleSessionsRefresh()
        case "tool.start":
            guard isMine else { return }
            lastToolName = payload["name"] as? String
            updateStatusRow()
        case "tool.complete":
            guard isMine else { return }
            lastToolName = nil
            updateStatusRow()
        case "approval.request":
            guard isMine else { return }
            presentApproval(payload, sessionID: sid)
            updateStatusRow()
        case "approval.settled":
            let settledID = jsonString(payload["prompt_id"]) ?? jsonString(payload["request_id"])
            let openID = jsonString(pendingApproval?["prompt_id"]) ?? jsonString(pendingApproval?["request_id"])
            guard openID == nil || settledID == openID else { return }
            pendingApproval = nil
            waitingForApproval = false
            removeApprovalCard()
            updateStatusRow()
        // v2.27: the agent asked the user a question (clarify tool) — show it as an
        // answerable card in the notch instead of looking stuck thinking, and tear the
        // card down when the prompt settles (answered, skipped, timed out or cancelled).
        case "clarify.request":
            guard isMine else { return }
            debugLog("clarify.request: \(String(describing: payload["question"] ?? "?").prefix(80))")
            presentClarify(payload, sessionID: sid)
            updateStatusRow()
        case "clarify.settled":
            let settledID = jsonString(payload["prompt_id"]) ?? jsonString(payload["request_id"])
            let openID = jsonString(pendingClarify?["prompt_id"])
            guard openID == nil || settledID == openID else { return }
            pendingClarify = nil
            waitingForInput = false
            removeClarifyCard()
            updateStatusRow()
        default:
            guard isMine else { return }
            if type.hasSuffix(".request") {
                waitingForInput = true
                updateStatusRow()
            } else if type.hasSuffix(".expire") {
                waitingForInput = false
                updateStatusRow()
            }
        }
    }

    /// Debounced sessions refresh: the backend broadcasts sessions.changed up to every ~2s
    /// while a streaming turn writes to the DB; coalesce to avoid sidebar churn.
    func scheduleSessionsRefresh() {
        let now = Date()
        let since = now.timeIntervalSince(lastSessionsRefresh)
        if since >= 2.5 {
            lastSessionsRefresh = now
            refreshSessions()
        } else if !sessionsRefreshPending {
            sessionsRefreshPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + (2.5 - since)) { [weak self] in
                guard let self else { return }
                self.sessionsRefreshPending = false
                self.lastSessionsRefresh = Date()
                self.refreshSessions()
            }
        }
    }

    /// Safety net between events: maps runtime sid → stored id, syncs the running flag,
    /// and re-attaches if the backend reaped our session.
    func pollActiveSessions() {
        guard gw.connected else { return }
        gw.request("session.active_list", [:]) { [weak self] frame in
            guard let self else { return }
            guard let res = frame?["result"] as? [String: Any],
                  let rows = res["sessions"] as? [[String: Any]] else { return }
            guard let sid = self.runtimeSid else {
                self.refreshSessions()   // triggers auto-follow when idle
                return
            }
            if let row = rows.first(where: { $0["id"] as? String == sid }) {
                if let g = jsonInt(row["execution_generation"]) { self.executionGeneration = g }
                if let key = row["session_key"] as? String, !key.isEmpty, key != self.currentStoredId {
                    self.currentStoredId = key
                }
                let st = row["status"] as? String ?? ""
                let nowRunning = (st == "working" || st == "waiting" || st == "starting")
                if nowRunning != self.running {
                    self.running = nowRunning
                    if !nowRunning {
                        self.inflightText = ""
                        self.removeStreamingBubble()
                        self.rerenderTranscript()
                    }
                    self.updateStatusRow()
                }
            } else {
                debugLog("poll: runtime session \(sid) gone; re-attaching")
                self.runtimeSid = nil
                self.currentStoredId = nil
                self.executionGeneration = nil
                self.running = false
                self.waitingForApproval = false
                self.pendingApproval = nil
                self.removeApprovalCard()
                self.updateStatusRow()
                self.refreshSessions()
            }
        }
    }

    // MARK: Session attach / create

    func resumeStored(_ stored: String, onDone: (() -> Void)? = nil) {
        guard !followBusy else {
            // One deferred retry. A recursive schedule every 0.3s piles up while the attach is in flight.
            guard !resumeDeferred else { return }
            resumeDeferred = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self else { return }
                self.resumeDeferred = false
                self.resumeStored(stored, onDone: onDone)
            }
            return
        }
        followBusy = true
        justCreated = false
        gw.request("session.resume", ["session_id": stored, "omit_messages": true]) { [weak self] frame in
            guard let self else { return }
            self.followBusy = false
            if let res = frame?["result"] as? [String: Any], let sid = res["session_id"] as? String {
                self.runtimeSid = sid
                self.currentStoredId = (res["resumed"] as? String) ?? (res["stored_session_id"] as? String) ?? stored
                if let g = jsonInt(res["execution_generation"]) { self.executionGeneration = g }
                let st = res["status"] as? String ?? ""
                self.running = (res["running"] as? Bool) ?? (st == "working" || st == "waiting" || st == "starting")
                self.waitingForApproval = false
                self.pendingApproval = nil
                if let prompts = res["prompts"] as? [[String: Any]],
                   let ap = prompts.first(where: { ($0["kind"] as? String) == "approval" }) {
                    self.presentApproval(ap, sessionID: sid)
                } else if let prompts = res["prompts"] as? [[String: Any]],
                          let cp = prompts.first(where: { ($0["kind"] as? String) == "clarify" }) {
                    // v2.27: an unanswered question survived the reconnect — bring it back
                    self.presentClarify(cp, sessionID: sid)
                } else if let ap = res["pending_approval"] as? [String: Any] {
                    self.presentApproval(ap, sessionID: sid)
                } else {
                    self.removeApprovalCard()
                }
                debugLog("resume: \(stored) → sid \(sid), status \(st), running \(self.running)")
                // v2.29: sessionPicked already rendered this chat from the DB in
                // parallel — re-rendering here would wipe and rebuild up to N
                // bubbles for nothing (and visually restart the scroll).
                if self.lastRenderedStoredId != self.currentStoredId {
                    self.rerenderTranscript()
                }
                self.updateStatusRow()
                self.updateSendButton()
                onDone?()
            } else {
                let errDesc = frame.flatMap { ($0["error"] as? [String: Any]).map { String(describing: $0) } } ?? "nil"
                debugLog("resume failed for \(stored): \(errDesc)")
                self.runtimeSid = nil
                self.currentStoredId = nil
                if self.pickedStoredId == stored {
                    self.pickedStoredId = nil
                }
                self.refreshSessions()
                onDone?()
            }
        }
    }

    func createRuntime(_ done: @escaping () -> Void) {
        createRuntimeAttempt(remaining: 2, done: done)
    }

    /// v2.26: `session.create` with retries. The canonical contract allowlists
    /// `source` to ['cli','tui','gui','acp','tool','oneshot'] — the old
    /// "desktop" value was rejected with invalid_params (the original "Couldn't
    /// open a Hermes session"). "gui" is the honest label for this client.
    /// A storage_unavailable (5001) answer is TRANSIENT DB contention — the
    /// sidebar refresh storm could starve the writer for a moment — so retry
    /// briefly instead of killing the send.
    private func createRuntimeAttempt(remaining: Int, done: @escaping () -> Void) {
        var params: [String: Any] = ["source": "gui", "cwd": NSHomeDirectory()]
        if let m = selectedModel { params["model"] = m }
        gw.request("session.create", params) { [weak self] frame in
            guard let self else { return }
            if let res = frame?["result"] as? [String: Any], let sid = res["session_id"] as? String {
                self.runtimeSid = sid
                self.currentStoredId = "__new__"
                self.newDraft = false
                self.justCreated = true
                self.lastCreateError = nil
                debugLog("create: new session sid \(sid)")
                done()
                return
            }
            let errDesc = frame.flatMap { ($0["error"] as? [String: Any]).map { String(describing: $0) } } ?? "nil frame"
            debugLog("create FAILED (retries left \(remaining)): \(errDesc)")
            let transient = errDesc.lowercased().contains("unavailable") || errDesc.lowercased().contains("busy")
            if remaining > 0 && transient {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    self?.createRuntimeAttempt(remaining: remaining - 1, done: done)
                }
                return
            }
            // Surfaces the real cause instead of the generic "Couldn't open…".
            if errDesc.contains("storage_unavailable") {
                self.lastCreateError = "Hermes storage was busy — try sending again"
            } else if errDesc.contains("invalid_params") {
                self.lastCreateError = "Session create rejected (\(errDesc.prefix(120)))"
            }
            done()
        }
    }

    /// Make sure a runtime session exists before sending. Order of preference:
    /// existing runtime → explicit sidebar pick → currently-followed session → most recent → create new.
    func ensureRuntime(_ done: @escaping () -> Void) {
        if newDraft {
            createRuntime(done)
            return
        }
        if runtimeSid != nil {
            done()
            return
        }
        let afterResume: (Bool) -> Void = { [weak self] ok in
            guard let self else { return }
            if ok && self.runtimeSid != nil { done() } else { self.createRuntime(done) }
        }
        if let picked = pickedStoredId {
            resumeStored(picked) { [weak self] in afterResume(self?.runtimeSid != nil) }
            return
        }
        if let cur = currentStoredId, cur != "__new__" {
            resumeStored(cur) { [weak self] in afterResume(self?.runtimeSid != nil) }
            return
        }
        if let top = sessions.first?.id {
            resumeStored(top) { [weak self] in afterResume(self?.runtimeSid != nil) }
            return
        }
        createRuntime(done)
    }

    // MARK: Sending / stop

    @objc func sendClicked() {
        if running {
            if let sid = runtimeSid {
                debugLog("interrupt \(sid)")
                var params: [String: Any] = ["session_id": sid]
                if let g = executionGeneration { params["execution_generation"] = g }
                gw.request("session.interrupt", params)
            }
            return
        }
        send()
    }

    func send() {
        guard connected else {
            flashStatus("Open the Hermes app to chat")
            return
        }
        let raw = inputText.string.trimmingCharacters(in: .whitespacesAndNewlines)
        // Images: staged chips first, plus any MEDIA:/path tokens typed in text.
        let (q, textImgPaths) = extractImagePaths(raw)
        let prose = q.trimmingCharacters(in: .whitespacesAndNewlines)
        let images = pendingImages + textImgPaths.filter { !pendingImages.contains($0) }
        guard !prose.isEmpty || !images.isEmpty else { return }
        clearPlaceholderIfPresent()
        inputText.string = ""
        pendingImages.removeAll()
        rebuildImageStrip()
        growInput()
        addBubble(raw, role: "user", imagePaths: images, animated: true)
        lastSentOptimistic = prose.isEmpty ? "(image)" : prose
        running = true
        lastToolName = nil
        inflightText = ""
        deltaCount = 0
        pulseSendButton()   // v2.17: tactile ack that the message left
        updateStatusRow()
        let text = prose.isEmpty ? "Describe the attached image." : prose
        ensureRuntime { [weak self] in
            guard let self else { return }
            guard let sid = self.runtimeSid else {
                self.failSend(self.lastCreateError ?? "Couldn't open a Hermes session")
                return
            }
            self.justCreated = false
            // Stage EVERY image (chips + typed tokens), then submit once with attachments.
            self.stageImages(sid: sid, paths: images) { [weak self] staged in
                self?.submitTurn(sid: sid, text: text, image: images.first, attachments: staged, modern: true)
            }
        }
    }

    /// Current Hermes admits a prompt only when it carries `submission_id`, and reads images
    /// from `attachments` (a staged path from `image.attach_bytes`). An older gateway rejects
    /// those keys, so a single invalid_params falls back to `image.attach` + a bare submit.
    func submitTurn(sid: String, text: String, image: String?, attachments: [[String: String]]?, modern: Bool) {
        var params: [String: Any] = ["session_id": sid, "text": text, "queued": true]
        if modern { params["submission_id"] = UUID().uuidString.lowercased() }
        if let attachments, !attachments.isEmpty { params["attachments"] = attachments }
        gw.request("prompt.submit", params) { [weak self] frame in
            guard let self else { return }
            guard let err = frame?["error"] as? [String: Any] else { return }
            let blob = String(describing: err).lowercased()
            if modern && (blob.contains("invalid_params") || blob.contains("unknown method") || blob.contains("method not found")) {
                debugLog("submit rejected modern payload; retrying legacy shape")
                self.legacySubmit(sid: sid, text: text, image: image)
                return
            }
            self.failSend((err["message"] as? String) ?? "send failed")
        }
    }

    func legacySubmit(sid: String, text: String, image: String?) {
        let go = { [weak self] in
            guard let self else { return }
            self.gw.request("prompt.submit", ["session_id": sid, "text": text, "queued": true]) { [weak self] frame in
                guard let self else { return }
                if let err = frame?["error"] as? [String: Any] {
                    self.failSend((err["message"] as? String) ?? "send failed")
                }
            }
        }
        if let image {
            gw.request("image.attach", ["session_id": sid, "path": image]) { _ in go() }
        } else {
            go()
        }
    }

    /// Stage images one by one via image.attach_bytes (desktop-app pattern);
    /// a failed stage falls back to passing the raw path as an attachment.
    func stageImages(sid: String, paths: [String], done: @escaping ([[String: String]]?) -> Void) {
        guard !paths.isEmpty else { done(nil); return }
        var staged: [[String: String]] = []
        func next(_ idx: Int) {
            guard idx < paths.count else { done(staged.isEmpty ? nil : staged); return }
            let path = paths[idx]
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), !data.isEmpty else {
                staged.append(["path": path, "mime": mimeForImage(path)])
                next(idx + 1)
                return
            }
            let name = URL(fileURLWithPath: path).lastPathComponent
            gw.request("image.attach_bytes", [
                "session_id": sid,
                "content_base64": data.base64EncodedString(),
                "filename": name,
            ]) { [weak self] frame in
                if let res = frame?["result"] as? [String: Any], let p = jsonString(res["path"]) {
                    staged.append(["path": p, "mime": jsonString(res["mime"]) ?? mimeForImage(path)])
                } else {
                    staged.append(["path": path, "mime": mimeForImage(path)])
                }
                next(idx + 1)
            }
        }
        next(0)
    }

    func failSend(_ message: String) {
        debugLog("submit error: \(message)")
        addBubble("⚠️ \(message)", role: "assistant", muted: true)
        running = false
        updateStatusRow()
    }

    // MARK: Transcript rendering

    func rerenderTranscript(delay: Double = 0) {
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.running == false || delay > 0 else { return }
                self.rerenderTranscriptNow()
            }
            return
        }
        rerenderTranscriptNow()
    }

    private func rerenderTranscriptNow() {
        refreshingTranscript = true
        transcriptLimit = 40   // v2.29: each fresh DB reload starts at the windowed size
        removeStreamingBubble()
        let stored = currentStoredId
        if let stored = stored, stored != "__new__" {
            // v2.20: OFF-MAIN-THREAD DB read. This ran synchronously on every
            // session switch and sync — SQLite + row decode for hundreds of
            // messages froze the UI for tens of ms each time. Read async, then
            // apply the optimistic/pending nets + render on main.
            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                let msgs = loadMessages(sessionID: stored)   // free function, no self needed
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.finishRerender(msgs)
                }
            }
        } else if newDraft {
            renderTranscript([])
            refreshingTranscript = false
        } else {
            // created but not yet listed in the DB: keep what we know optimistically
            var msgs: [(role: String, text: String)] = []
            if let last = lastSentOptimistic { msgs.append((role: "user", text: last)) }
            renderTranscript(msgs)
            refreshingTranscript = false
        }
    }

    /// v2.20: main-queue tail of the async transcript read — the optimistic/
    /// pending nets and the render itself (all main-thread state).
    private func finishRerender(_ msgsIn: [(role: String, text: String)]) {
        var msgs = msgsIn
        var retrySync = false
        if let pend = pendingFinalText, !pend.isEmpty {
            let lastIsIt = msgs.last?.role == "assistant"
                && (msgs.last?.text == pend || (msgs.last?.text ?? "").hasSuffix(pend))
            if !lastIsIt {
                msgs.append((role: "assistant", text: pend))
                retrySync = true
            }
            pendingFinalText = nil
        }
        if running, let last = lastSentOptimistic, !last.isEmpty,
           !(msgs.last?.role == "user" && msgs.last?.text == last) {
            msgs.removeAll { $0.role == "user" && $0.text == last }
            msgs.append((role: "user", text: last))
        }
        renderTranscript(msgs)
        lastSentOptimistic = nil
        refreshingTranscript = false
        if retrySync {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.rerenderTranscript()
            }
        }
        if running && !inflightText.isEmpty {
            updateStreamingBubble()
        }
    }

    var lastSentOptimistic: String? = nil
    var pendingFinalText: String? = nil   // v2.18: final answer sealed at complete, kept until the DB shows it

    func renderTranscript(_ msgs: [(role: String, text: String)]) {
        fullTranscript = msgs
        userScrolledUp = false   // fresh render: resume auto scroll-to-bottom
        lastRenderedStoredId = currentStoredId   // v2.29: marks this chat as on screen
        for v in stack.arrangedSubviews { stack.removeArrangedSubview(v); v.removeFromSuperview() }
        emptyPlaceholder = nil
        // The typing bubble lives in the stack — the wipe above removed it.
        // Clear the stale refs so showTypingBubble() re-creates it (updateStatusRow below).
        typingBubbleWrap = nil
        typingDots = nil
        if let ov = statusOverlay { ov.removeFromSuperview(); statusOverlay = nil; statusLabel = nil; statusDots = nil }
        approvalCard?.removeFromSuperview(); approvalCard = nil
        if msgs.isEmpty {
            showEmptyPlaceholder()
        } else {
            withTranscriptBuild {   // v2.20: one layout+scroll for the whole batch, not per bubble
                // v2.29: WINDOWED render. Building 150 bubbles (each = markdown
                // parse + NSTextView with two layout passes + autolayout) was the
                // chat-switch freeze. Render the last `transcriptLimit` rows and
                // offer the rest behind a "Show earlier" pill.
                let shown = msgs.suffix(transcriptLimit)
                let hidden = msgs.count - shown.count
                if hidden > 0 { addShowEarlierRow(hidden) }
                for m in shown {
                    addBubble(m.text, role: m.role)
                }
            }
        }
        if waitingForApproval, let p = pendingApproval {
            showApprovalCard(p)
        }
        updateStatusRow()
        scrollToDate()
    }

    /// v2.20: transcript-build coalescing. renderTranscript is fed bubble-by-
    /// bubble via addBubble, and each bubble ends with scrollToDate() — a
    /// FULL-tree layout + scroll PER BUBBLE, up to 150 times in one rebuild:
    /// the single biggest hitch after loading a session. Flag-guard: while a
    /// rebuild is in progress, scrollToDate becomes a no-op; this single
    /// call at the end does one layout + one scroll for the whole batch.
    var buildingTranscript = false

    func withTranscriptBuild(_ body: () -> Void) {
        guard !buildingTranscript else { body(); return }
        buildingTranscript = true
        body()
        buildingTranscript = false
        scrollToDate()
    }

    /// v2.29: "Show earlier messages" pill at the top of a windowed transcript.
    @objc func showEarlierClicked() {
        guard !running else { return }   // never re-render under a live stream (wipe would strand streamingWrap)
        transcriptLimit += 60
        renderTranscript(fullTranscript)   // re-renders with the wider window (scrolls to bottom)
    }

    private func addShowEarlierRow(_ hidden: Int) {
        let btn = NSButton(title: "↑ Show \(min(hidden, 60)) earlier messages", target: self,
                           action: #selector(showEarlierClicked))
        btn.isBordered = false
        btn.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        btn.contentTintColor = blue
        btn.wantsLayer = true
        btn.layer!.cornerRadius = 9
        btn.layer!.cornerCurve = .continuous
        btn.layer!.backgroundColor = NSColor(white: 0.94, alpha: 1).cgColor
        btn.layer!.masksToBounds = true
        btn.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(btn)
        btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        btn.heightAnchor.constraint(equalToConstant: 20).isActive = true
    }

    // MARK: Bubbles

    func renderMessage(_ raw: String, font: NSFont, color: NSColor) -> NSAttributedString {
        // v2.25: fenced code blocks (``` / ~~~) render as distinct, copy-friendly
        // blocks; everything else goes through the inline markdown pipeline.
        if raw.contains("```") || raw.contains("~~~") {
            return renderWithCodeBlocks(raw, font: font, color: color)
        }
        return renderInlineMessage(raw, font: font, color: color)
    }

    /// The pre-v2.25 body of renderMessage: math substitutions + inline-only
    /// markdown + mono styling for inline code spans.
    static let superMap: [Character: String] = [
        "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶",
        "7": "⁷", "8": "⁸", "9": "⁹", "+": "⁺", "-": "⁻", "=": "⁼", "(": "⁽", ")": "⁾",
        "i": "ⁱ", "n": "ⁿ", "a": "ᵃ", "b": "ᵇ", "c": "ᶜ", "d": "ᵈ", "e": "ᵉ", "f": "ᶠ",
        "g": "ᵍ", "h": "ʰ", "j": "ʲ", "k": "ᵏ", "l": "ˡ", "m": "ᵐ", "o": "ᵒ", "p": "ᵖ",
        "r": "ʳ", "s": "ˢ", "t": "ᵗ", "u": "ᵘ", "v": "ᵛ", "w": "ʷ", "x": "ˣ", "y": "ʸ", "z": "ᶻ",
    ]
    static let subMap: [Character: String] = [
        "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄", "5": "₅", "6": "₆",
        "7": "₇", "8": "₈", "9": "₉", "+": "₊", "-": "₋", "=": "₌", "(": "₍", ")": "₎",
        "a": "ₐ", "e": "ₑ", "h": "ₕ", "i": "ᵢ", "j": "ⱼ", "k": "ₖ", "l": "ₗ", "m": "ₘ",
        "n": "ₙ", "o": "ₒ", "p": "ₚ", "r": "ᵣ", "s": "ₛ", "t": "ₜ", "u": "ᵤ", "v": "ᵥ", "x": "ₓ",
    ]

    func applySuperSubScripts(_ s: String) -> String {
        guard let re = try? NSRegularExpression(pattern: "\\^\\{([^}]+)\\}|_\\{([^}]+)\\}")
        else { return s }
        let ns = s as NSString
        let ms = NSMutableString(string: s)
        for m in re.matches(in: s, options: [],
                            range: NSRange(location: 0, length: ns.length)).reversed() {
            var map = Self.superMap
            var inner = ""
            if m.range(at: 1).location != NSNotFound {
                inner = ns.substring(with: m.range(at: 1))
            } else {
                inner = ns.substring(with: m.range(at: 2))
                map = Self.subMap
            }
            var out = ""
            for ch in inner { out += map[ch] ?? String(ch) }
            ms.replaceCharacters(in: m.range, with: out)
        }
        return ms as String
    }

    func renderInlineMessage(_ raw: String, font: NSFont, color: NSColor) -> NSAttributedString {
        var s = raw
        let math: [(String, String)] = [
            ("\\sqrt", "√"), ("\\times", "×"), ("\\div", "÷"),
            ("\\pm", "±"), ("\\cdot", "·"), ("\\infty", "∞"), ("\\pi", "π"),
            ("\\alpha", "α"), ("\\beta", "β"), ("\\theta", "θ"), ("\\Delta", "Δ"),
            ("\\neq", "≠"), ("\\approx", "≈"), ("\\leq", "≤"), ("\\geq", "≥"),
            ("\\sum", "∑"), ("\\int", "∫"), ("\\rightarrow", "→"), ("\\to", "→"),
            ("^{2}", "²"), ("^{3}", "³"), ("^2", "²"), ("^3", "³"),
            ("_{2}", "₂"), ("_{3}", "₃"),
        ]
        for (tex, uni) in math { s = s.replacingOccurrences(of: tex, with: uni) }
        // v2.28: generic ^{...}/_{...} → Unicode super/subscripts where glyphs
        // exist; unmappable chars fall back to themselves (braces always go).
        s = applySuperSubScripts(s)
        s = s.replacingOccurrences(of: "\\{", with: "{").replacingOccurrences(of: "\\}", with: "}")
        s = s.replacingOccurrences(of: "$", with: "")
        // v2.28: task-list checkboxes render as real glyphs.
        s = s.replacingOccurrences(of: "- [x] ", with: "☑ ")
            .replacingOccurrences(of: "- [X] ", with: "☑ ")
            .replacingOccurrences(of: "- [ ] ", with: "☐ ")
        do {
            let md = try NSAttributedString(markdown: s,
                                            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace),
                                            baseURL: nil)
            let out = NSMutableAttributedString(attributedString: md)
            let mono = NSFont.monospacedSystemFont(ofSize: font.pointSize - 0.5, weight: .regular)
            let codeBg = NSColor(srgbRed: 0.90, green: 0.92, blue: 0.965, alpha: 1)
            let full = NSRange(location: 0, length: out.length)
            out.enumerateAttribute(.font, in: full) { v, r, _ in
                if let f = v as? NSFont, f.fontName.contains("Courier") || f.fontName.contains("Mono") {
                    out.addAttributes([.font: mono, .backgroundColor: codeBg], range: r)
                }
            }
            out.addAttribute(.foregroundColor, value: color, range: full)
            return out
        } catch {
            return NSAttributedString(string: raw, attributes: [.font: font, .foregroundColor: color])
        }
    }

    /// v2.25: split the raw text on fenced code blocks; prose goes through the
    /// inline pipeline, each code fence becomes a padded monospace block with
    /// its own tinted background so copy-paste sections stand out at a glance.
    func renderWithCodeBlocks(_ raw: String, font: NSFont, color: NSColor) -> NSAttributedString {
        let out = NSMutableAttributedString()
        // The fence line itself is dropped, so each appended segment must start
        // on a fresh line — otherwise the block's pad rows fuse into the prose
        // line above/below (verified broken in the v2.25 headless test).
        func push(_ segment: NSAttributedString) {
            if out.length > 0 {
                out.append(NSAttributedString(string: "\n", attributes: [.font: font]))
            }
            out.append(segment)
        }
        var prose: [String] = []
        var code: [String]? = nil
        var fence = ""
        for line in raw.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if code == nil, t.hasPrefix("```") || t.hasPrefix("~~~") {
                let joined = prose.joined(separator: "\n")
                if !joined.trimmingCharacters(in: .whitespaces).isEmpty {
                    push(renderInlineMessage(joined, font: font, color: color))
                }
                prose = []
                code = []
                fence = String(t.prefix(3))
            } else if code != nil, t.hasPrefix(fence) {
                push(attributedCodeBlock(code!.joined(separator: "\n"), color: color))
                code = nil
            } else if code != nil {
                code!.append(line)
            } else {
                prose.append(line)
            }
        }
        if let c = code {
            // Unterminated fence (mid-stream): show the partial code as a block already.
            push(attributedCodeBlock(c.joined(separator: "\n"), color: color))
        } else if !prose.isEmpty {
            let joined = prose.joined(separator: "\n")
            if !joined.trimmingCharacters(in: .whitespaces).isEmpty {
                push(renderInlineMessage(joined, font: font, color: color))
            }
        }
        return out
    }

    // MARK: v2.27 — message segments (prose views + bordered code boxes)

    enum MessageSegment {
        case prose(String)
        case code(String)
        case table([[String]])
        case callout(String)
    }

    /// A standalone line that is really a filesystem path (`~/…`, `/abs/…`).
    /// Not URLs (`://`), not relative prose — at least one separator after the prefix.
    func isPathLine(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.count >= 5, !t.contains("://"), !t.contains("http") else { return false }
        let slashes = t.filter { $0 == "/" }.count
        if t.hasPrefix("/") { return slashes >= 2 && !t.hasPrefix("//") }
        if t.hasPrefix("~/") || t.hasPrefix("$HOME/") { return slashes >= 2 }
        return false
    }

    /// A standalone line that is a bare math expression/equation, not prose:
    /// needs an operator (or a LaTeX backslash) AND a digit (or LaTeX), and no
    /// ordinary English word of 4+ letters (math words allow-listed).
    func isMathLine(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, t.count >= 3 else { return false }
        let s = t.trimmingCharacters(in: CharacterSet(charactersIn: "$ \t"))
        let ops = "+×÷=^*√∫∑≤≥≠±"
        guard s.contains(where: { ops.contains($0) }) || s.contains("\\") else { return false }
        guard s.contains(where: { $0.isNumber }) || s.contains("\\") else { return false }
        let mathWords: Set<String> = [
            "sqrt", "frac", "times", "plus", "minus", "div", "sum", "prod", "log", "ln",
            "sin", "cos", "tan", "abs", "mod", "pi", "int", "left", "right", "cdot",
            "neq", "leq", "geq", "approx", "rightarrow", "to", "infty", "alpha", "beta",
            "theta", "delta", "gamma", "pm", "text", "bar", "vec", "hat", "max", "min",
        ]
        for w in s.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
            let lw = String(w).lowercased()
                .trimmingCharacters(in: CharacterSet(charactersIn: "(){}[]|,.:;=+-*/^_\\$"))
            // LaTeX args come inside braces/parens — judge the command head only
            // (\frac{1}{2} → frac, \sqrt(x) → sqrt).
            let head = String(lw.split(whereSeparator: { "{([-|_".contains($0) }).first ?? "")
            if head.count >= 4 && !mathWords.contains(head) && head.rangeOfCharacter(from: .letters) != nil {
                return false
            }
        }
        return true
    }

    func isCodeishLine(_ line: String) -> Bool { isPathLine(line) || isMathLine(line) }

    /// A line like "**5. Path line:** `~/…`" or "Math: $6 \\times 7 = 42$" —
    /// markdown bold markers may straddle the colon. Splits into the label
    /// (kept as prose) and the value (given the code-box treatment) when the
    /// value itself is a path/math expression. `$…$ … $…$` segments in the
    /// value split into one box line each; every part must be codeish.
    func labeledCodeishSplit(_ line: String) -> (String, String)? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard let idx = t.lastIndex(of: ":"), idx > t.startIndex else { return nil }
        let label = String(t[t.startIndex..<idx])
        var value = String(t[t.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
        guard label.count <= 60, label.rangeOfCharacter(from: .letters) != nil else { return nil }
        // "**Label:** value" — the closing ** sits after the colon; drop it
        while value.hasPrefix("*") || value.hasPrefix("_") { value.removeFirst() }
        value = value.trimmingCharacters(in: .whitespaces)
        // unwrap one pair of `…` or $…$
        for pair in [("`", "`"), ("$", "$")] {
            if value.hasPrefix(pair.0), value.hasSuffix(pair.1), value.count >= 3 {
                value = String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        // $e^{i\pi} + 1 = 0$, and $6 \times 7 = 42$ → one line per $…$ segment;
        // plain connector words ("and") between segments are dropped
        if value.contains("$") {
            let parts = value.components(separatedBy: "$")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !parts.isEmpty else { return nil }
            var kept: [String] = []
            for p in parts {
                if isCodeishLine(p) { kept.append(p); continue }
                let conn = p.trimmingCharacters(
                    in: CharacterSet(charactersIn: ",.;:·— \t")).lowercased()
                if conn.isEmpty || conn == "and" || conn == "or" { continue }
                return nil   // real prose in the value — it's not a math line
            }
            guard !kept.isEmpty else { return nil }
            return (label + ":", kept.joined(separator: "\n"))
        }
        guard isCodeishLine(value) else { return nil }
        return (label + ":", value)
    }

    func isTableLine(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.hasPrefix("|") && t.count >= 2
    }

    func tableCells(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.components(separatedBy: "|").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
    }

    func isTableSeparatorRow(_ cells: [String]) -> Bool {
        !cells.isEmpty && cells.allSatisfy { cell in
            !cell.isEmpty && cell.range(of: "^:?-+:?$", options: .regularExpression) != nil
        }
    }

    /// Markdown table rows → aligned monospace plain text (mono font makes the
    /// space padding exact); the separator row is dropped.
    func tablePlainText(_ rows: [[String]]) -> String {
        let data = rows.filter { !isTableSeparatorRow($0) }
        guard !data.isEmpty else { return "" }
        let cols = data.map { $0.count }.max() ?? 0
        let padded: [[String]] = data.map { row in
            var r = row
            while r.count < cols { r.append("") }
            return r
        }
        var widths = Array(repeating: 0, count: cols)
        for r in padded {
            for i in 0..<cols { widths[i] = max(widths[i], r[i].count) }
        }
        return padded.map { r in
            "  " + (0..<cols).map { i in
                r[i] + String(repeating: " ", count: max(0, widths[i] - r[i].count))
            }.joined(separator: "   ") + " "
        }.joined(separator: "\n")
    }

    /// Split a raw message into prose and code segments: fenced blocks stay code
    /// (the v2.25 rules), standalone path/math lines become code segments too,
    /// markdown tables and "> " callout blocks get their own segments (v2.28).
    /// Adjacent code segments merge so consecutive paths share one box.
    func messageSegments(_ raw: String) -> [MessageSegment] {
        var segs: [MessageSegment] = []
        var prose: [String] = []
        var code: [String]? = nil
        var fence = ""
        var tableRows: [[String]] = []
        var calloutLines: [String] = []
        func flushProse() {
            let j = prose.joined(separator: "\n")
            if !j.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { segs.append(.prose(j)) }
            prose = []
        }
        func flushTable() {
            if !tableRows.isEmpty { segs.append(.table(tableRows)) }
            tableRows = []
        }
        func flushCallout() {
            if !calloutLines.isEmpty { segs.append(.callout(calloutLines.joined(separator: "\n"))) }
            calloutLines = []
        }
        func pushCode(_ text: String) {
            flushTable()
            flushCallout()
            if case .code(let prev)? = segs.last {
                segs[segs.count - 1] = .code(prev + "\n" + text)
            } else {
                segs.append(.code(text))
            }
        }
        for line in raw.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if code == nil, t.hasPrefix("```") || t.hasPrefix("~~~") {
                flushProse(); flushTable(); flushCallout()
                code = []
                fence = String(t.prefix(3))
            } else if code != nil, t.hasPrefix(fence) {
                pushCode(code!.joined(separator: "\n"))
                code = nil
            } else if code != nil {
                code!.append(line)
            } else if !t.isEmpty, t.hasPrefix(">") {
                flushProse(); flushTable()
                var body = t
                body.removeFirst()
                if body.hasPrefix(" ") { body.removeFirst() }
                calloutLines.append(body)
            } else if !t.isEmpty, isTableLine(t) {
                flushProse(); flushCallout()
                tableRows.append(tableCells(t))
            } else if !t.isEmpty, let split = labeledCodeishSplit(t) {
                // "**Label:** path/math" — label as prose, value as a code box
                flushProse(); flushTable(); flushCallout()
                prose.append(split.0)
                flushProse()
                pushCode(split.1)
            } else if !t.isEmpty, isCodeishLine(t) {
                flushProse(); flushTable(); flushCallout()
                pushCode(t)
            } else {
                flushTable(); flushCallout()
                prose.append(line)
            }
        }
        if let c = code {
            pushCode(c.joined(separator: "\n"))   // unterminated fence mid-stream
        } else {
            flushProse(); flushTable(); flushCallout()
        }
        return segs
    }

    /// One message as views: a single SelectableTextView when there is no code
    /// segment (the common case — identical to the pre-v2.27 bubble), else a
    /// vertical stack of prose text views and bordered code boxes.
    /// A stack plays the SelectableTextView's role in the bubble layout, so it gets
    /// the same low compression/hugging priorities (the v2.2 window-growth lesson).
    func messageTextView(_ raw: String, font: NSFont, color: NSColor) -> NSView {
        let segs = messageSegments(raw)
        let hasBlocks = segs.contains { if case .prose = $0 { return false }; return true }
        guard hasBlocks else {
            return SelectableTextView(attributed: renderMessage(raw, font: font, color: color))
        }
        let stack = NSStackView(views: [])
        stack.orientation = .vertical
        stack.spacing = 6
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        stack.setContentHuggingPriority(.init(250), for: .horizontal)
        for seg in segs {
            switch seg {
            case .prose(let text):
                // v2.27 crash lesson: never activate a constraint while the view
                // is outside the hierarchy — the stack (alignment .leading) pins
                // the view; no explicit leading constraint needed.
                let v = SelectableTextView(attributed: renderInlineMessage(text, font: font, color: color))
                v.translatesAutoresizingMaskIntoConstraints = false
                stack.addArrangedSubview(v)
            case .code(let text):
                stack.addArrangedSubview(codeBoxView(text, color: color))
            case .table(let rows):
                let txt = tablePlainText(rows)
                if !txt.isEmpty {
                    stack.addArrangedSubview(blockBox(
                        attributed: codeBlockAttributedString(txt, color: color),
                        bg: NSColor(srgbRed: 0.925, green: 0.935, blue: 0.972, alpha: 1),
                        border: blue.withAlphaComponent(0.45)))
                }
            case .callout(let body):
                stack.addArrangedSubview(calloutView(body, font: font, color: color))
            }
        }
        return stack
    }

    /// One bordered block (code / table / callout): soft fill, 1.25pt border,
    /// a SelectableTextView inside (so block text is selectable + copyable).
    func blockBox(attributed: NSAttributedString, bg: NSColor, border: NSColor) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.translatesAutoresizingMaskIntoConstraints = false
        let l = box.layer!
        l.backgroundColor = bg.cgColor
        l.cornerRadius = 8
        l.cornerCurve = .continuous
        l.borderWidth = 1.25
        l.borderColor = border.cgColor
        let tv = SelectableTextView(attributed: attributed)
        tv.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(tv)
        NSLayoutConstraint.activate([
            tv.topAnchor.constraint(equalTo: box.topAnchor, constant: 5),
            tv.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
            box.trailingAnchor.constraint(equalTo: tv.trailingAnchor, constant: 8),
            box.bottomAnchor.constraint(equalTo: tv.bottomAnchor, constant: 5),
        ])
        return box
    }

    /// One code box: monospace, soft blue-gray fill, a real 1.25pt blue border
    /// (the "outline it more" ask — attributed strings cannot draw borders).
    func codeBoxView(_ text: String, color: NSColor) -> NSView {
        return blockBox(
            attributed: codeBlockAttributedString(text, color: color),
            bg: NSColor(srgbRed: 0.925, green: 0.935, blue: 0.972, alpha: 1),
            border: blue.withAlphaComponent(0.45))
    }

    /// A markdown callout block: `> [!TIP]`-style label line (icon + name, bold)
    /// over the body; light blue fill so it reads apart from code boxes.
    func calloutView(_ body: String, font: NSFont, color: NSColor) -> NSView {
        let icons = ["TIP": "💡", "NOTE": "📝", "IMPORTANT": "❗️",
                     "WARNING": "⚠️", "CAUTION": "⚠️"]
        var label = "ℹ️ NOTE"
        var rest = body
        if let re = try? NSRegularExpression(pattern: "^\\s*\\[!([A-Za-z]+)\\][ \\t]*") {
            let ns = body as NSString
            if let m = re.firstMatch(in: body, options: [],
                                     range: NSRange(location: 0, length: ns.length)) {
                let name = ns.substring(with: m.range(at: 1)).uppercased()
                if let icon = icons[name] { label = icon + " " + name }
                rest = ns.substring(from: m.range.upperBound)
            }
        }
        let out = NSMutableAttributedString()
        out.append(NSAttributedString(string: label + "\n", attributes: [
            .font: NSFont.boldSystemFont(ofSize: font.pointSize),
            .foregroundColor: color]))
        out.append(renderInlineMessage(rest, font: font, color: color))
        return blockBox(attributed: out,
                        bg: NSColor(srgbRed: 0.90, green: 0.94, blue: 1.0, alpha: 1),
                        border: blue.withAlphaComponent(0.5))
    }

    func codeBlockAttributedString(_ code: String, color: NSColor) -> NSAttributedString {
        let mono = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        let ps = NSMutableParagraphStyle()
        ps.lineSpacing = 1
        return NSAttributedString(string: code, attributes: [
            .font: mono,
            .paragraphStyle: ps,
            .foregroundColor: color,
        ])
    }

    /// One fenced code block, styled for easy reading + copying: monospace,
    /// soft blue-gray background, 2-space text inset, breathing room above and
    /// below. Lines are space-padded to the block width (monospace ⇒ exact) so
    /// the background paints a clean rectangle; padding is skipped when a line
    /// is too long to fit un-wrapped anyway.
    func attributedCodeBlock(_ code: String, color: NSColor) -> NSAttributedString {
        let mono = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        let bg = NSColor(srgbRed: 0.925, green: 0.935, blue: 0.972, alpha: 1)
        let lines = code.components(separatedBy: "\n")
        let maxLen = lines.map { $0.count }.max() ?? 0
        var rows: [String]
        if maxLen + 2 <= 42 {
            rows = lines.map { line in
                let l = "  " + line
                return l.count < maxLen + 2 ? l + String(repeating: " ", count: maxLen + 2 - l.count) : l
            }
            let pad = String(repeating: " ", count: maxLen + 2)
            rows.insert(pad, at: 0)
            rows.append(pad)
        } else {
            rows = lines.map { "  " + $0 }
            rows.insert("  ", at: 0)
            rows.append("  ")
        }
        let ps = NSMutableParagraphStyle()
        ps.lineSpacing = 1
        return NSAttributedString(string: rows.joined(separator: "\n"), attributes: [
            .font: mono,
            .backgroundColor: bg,
            .paragraphStyle: ps,
            .foregroundColor: color,
        ])
    }

    func extractImagePaths(_ text: String) -> (String, [String]) {
        guard let re = try? NSRegularExpression(
            pattern: "(?:MEDIA:)?(/(?:Users|private|tmp)/[^\\s\\)\\]\\\"']+\\.(?:png|jpe?g|gif|webp|heic|tiff))",
            options: [.caseInsensitive]) else { return (text, []) }
        let ns = text as NSString
        var paths: [String] = []
        var ranges: [NSRange] = []
        re.enumerateMatches(in: text, options: [], range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let m else { return }
            var p = ns.substring(with: m.range)
            if p.lowercased().hasPrefix("media:") { p = String(p.dropFirst(6)) }
            if FileManager.default.fileExists(atPath: p) {
                paths.append(p)
                ranges.append(m.range)
            }
        }
        let ms = NSMutableString(string: text)
        for r in ranges.reversed() {
            ms.replaceCharacters(in: r, with: "")
        }
        let cleaned = (ms as String).trimmingCharacters(in: .whitespacesAndNewlines)
        return (cleaned, paths)
    }

    func addBubble(_ text: String, role: String, muted: Bool = false, imagePaths extraImages: [String] = [], animated: Bool = false) {
        let baseFont = NSFont.systemFont(ofSize: 12.5)
        let textColor = muted ? subText : ink
        let (displayText, textImages) = extractImagePaths(text)
        // merge: explicit staged paths + any MEDIA: tokens found in the text (deduped)
        var imagePaths = extraImages
        for p in textImages where !imagePaths.contains(p) { imagePaths.append(p) }
        let hasText = !displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let bubble = NSView()
        bubble.wantsLayer = true
        bubble.translatesAutoresizingMaskIntoConstraints = false
        let l = bubble.layer!
        l.cornerRadius = 14
        l.cornerCurve = .continuous
        l.masksToBounds = true
        if muted {
            l.backgroundColor = NSColor(srgbRed: 0.93, green: 0.94, blue: 0.97, alpha: 0.6).cgColor
        } else if role == "user" {
            l.backgroundColor = blueLight.cgColor
            l.borderWidth = 1
            l.borderColor = blue.withAlphaComponent(0.28).cgColor
        } else {
            l.backgroundColor = bubbleGray.cgColor
            l.borderWidth = 1
            l.borderColor = hairline.cgColor
        }

        var tf: NSView?
        if hasText {
            // v2.27: prose + code are separate views so code boxes get a real border,
            // and standalone math/path lines render as code boxes too.
            let t: NSView = messageTextView(displayText, font: baseFont, color: textColor)
            t.translatesAutoresizingMaskIntoConstraints = false
            bubble.addSubview(t)
            NSLayoutConstraint.activate([
                t.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 9),
                t.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 13),
                t.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -13),
            ])
            tf = t
        }

        var images: [NSImageView] = []
        for p in imagePaths {
            guard let img = NSImage(contentsOfFile: p) else { continue }
            let iv = NSImageView()
            iv.image = img
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.wantsLayer = true
            iv.layer!.cornerRadius = 8
            iv.layer!.cornerCurve = .continuous
            iv.layer!.masksToBounds = true
            bubble.addSubview(iv)
            let k = min(1, 308 / max(1, img.size.width), 240 / max(1, img.size.height))
            iv.widthAnchor.constraint(equalToConstant: img.size.width * k).isActive = true
            iv.heightAnchor.constraint(equalToConstant: img.size.height * k).isActive = true
            iv.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 13).isActive = true
            images.append(iv)
        }
        if !images.isEmpty {
            bubble.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        }
        var prevAnchor = hasText ? tf!.bottomAnchor : bubble.topAnchor
        var gap: CGFloat = 9
        for iv in images {
            iv.topAnchor.constraint(equalTo: prevAnchor, constant: gap).isActive = true
            prevAnchor = iv.bottomAnchor
            gap = 8
        }
        prevAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -9).isActive = true

        let wrap = NSStackView(views: [])
        wrap.orientation = .horizontal
        wrap.alignment = .lastBaseline
        let leftSpacer = NSView(); leftSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let rightSpacer = NSView(); rightSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        if role == "user" {
            wrap.addArrangedSubview(leftSpacer)
            wrap.addArrangedSubview(bubble)
            bubble.trailingAnchor.constraint(equalTo: wrap.trailingAnchor).isActive = true
        } else {
            wrap.addArrangedSubview(bubble)
            wrap.addArrangedSubview(rightSpacer)
            bubble.leadingAnchor.constraint(equalTo: wrap.leadingAnchor).isActive = true
        }
        wrap.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(wrap)
        wrap.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        // v2.23: bubbles wrap inside the rounded corners (PR #1): cap at wrap width
        // and 460pt so long text hugs the card edge without overflowing the radius.
        bubble.widthAnchor.constraint(lessThanOrEqualTo: wrap.widthAnchor, constant: -4).isActive = true
        bubble.widthAnchor.constraint(lessThanOrEqualToConstant: 460).isActive = true
        ensureTypingBubbleAtBottom()   // v2.16: dots stay below any new row
        if animated { animateBubbleIn(wrap, fromSender: role == "user") }   // v2.19: springs up from the input bar
        scrollToDate(animated: animated)
    }

    // MARK: Streaming bubble (live deltas)

    /// Freeze the live streaming bubble in place as a sealed segment: repaint it
    /// with the authoritative interim text and detach it from the streaming slots
    /// (the next message.start / delta stream builds a fresh bubble). The bubble
    /// view stays in the stack — prior segments are never dropped.
    func sealStreamingBubble(with text: String) {
        guard let field = streamingField, let wrap = streamingWrap else { return }
        field.updateText(renderMessage(text, font: NSFont.systemFont(ofSize: 12.5), color: ink))
        // Detach from the streaming slots WITHOUT removing the wrap: the sealed
        // segment stays; a later removeStreamingBubble() call only touches the
        // view it created (nil here), so the sealed row is safe.
        streamingWrap = nil
        streamingField = nil
        _ = wrap // keep the sealed row; it is a normal transcript row now
        inflightText = ""
        deltaCount = 0
        stopStreamPaintTimer()   // v2.25: sealed — the steady stream timer ends here
        ensureTypingBubbleAtBottom()   // v2.16: dots drop below the sealed segment
    }

    func removeStreamingBubble() {
        stopStreamPaintTimer()   // v2.25: no live stream anymore
        if let w = streamingWrap {
            stack.removeArrangedSubview(w)
            w.removeFromSuperview()
        }
        streamingWrap = nil
        streamingField = nil
    }

    func updateStreamingBubble() {
        guard !refreshingTranscript else { return }
        if streamingWrap == nil {
            clearPlaceholderIfPresent()
            let baseFont = NSFont.systemFont(ofSize: 12.5)
            let freshBubble = true   // v2.17: animate only on creation
            let bubble = NSView()
            bubble.wantsLayer = true
            bubble.translatesAutoresizingMaskIntoConstraints = false
            let l = bubble.layer!
            l.cornerRadius = 14
            l.cornerCurve = .continuous
            l.masksToBounds = true
            l.backgroundColor = bubbleGray.cgColor
            l.borderWidth = 1
            l.borderColor = NSColor.black.withAlphaComponent(0.55).cgColor
            let t = SelectableTextView(attributed: renderMessage("", font: baseFont, color: ink))
            t.translatesAutoresizingMaskIntoConstraints = false
            bubble.addSubview(t)
            NSLayoutConstraint.activate([
                t.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 9),
                t.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 13),
                t.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -13),
                t.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -9),
            ])
            let wrap = NSStackView(views: [bubble])
            wrap.orientation = .horizontal
            wrap.alignment = .lastBaseline
            wrap.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(wrap)
            wrap.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            bubble.leadingAnchor.constraint(equalTo: wrap.leadingAnchor).isActive = true
            bubble.widthAnchor.constraint(lessThanOrEqualTo: wrap.widthAnchor, constant: -4).isActive = true
            bubble.widthAnchor.constraint(lessThanOrEqualToConstant: 460).isActive = true
            streamingWrap = wrap
            streamingField = t
            if freshBubble { animateBubbleIn(wrap, fromSender: false) }   // v2.19: AI reply springs up from the input
            ensureTypingBubbleAtBottom()   // v2.16: the streaming bubble was just
            // appended AFTER the dots — move the dots below it so text never
            // generates underneath the typing animation.
        }
        // v2.25: deltas only mark dirty; a steady ~30Hz paint timer renders the
        // accumulated text, so typing advances at an EVEN rhythm instead of
        // burst → pause → burst (the old event-driven throttle made the text
        // visibly stutter). The very first fragment paints immediately so the
        // reply appears the moment it starts.
        if inflightText.count < 64 {
            streamDirty = false
            paintStreamingBubble()
        } else {
            streamDirty = true
            startStreamPaintTimer()
        }
    }

    /// Repaint the live streaming bubble from `inflightText` and pin the view to
    /// the bottom. Called by the steady stream timer and the first-fragment fast
    /// path in `updateStreamingBubble`.
    func paintStreamingBubble() {
        let txt = inflightText.isEmpty ? "…" : inflightText
        streamingField?.updateText(renderMessage(txt, font: NSFont.systemFont(ofSize: 12.5), color: ink))
        // v2.29: follow-scroll at ≤~8Hz instead of every paint tick. scrollToDate
        // forces a FULL-tree layoutSubtreeIfNeeded (window + every bubble), and
        // running that 30×/sec while an answer streamed was the main "thinking
        // jank". The bubble still repaints at full cadence; only the scroll
        // follow is throttled (interim seals and the final rerender both scroll).
        let now = Date()
        if now.timeIntervalSince(lastStreamFollow) >= 0.12 {
            lastStreamFollow = now
            scrollToDate()
        }
    }

    func startStreamPaintTimer() {
        if streamPaintTimer != nil { return }
        // Very long replies: slow to 12fps so full-text markdown re-parses stay
        // cheap — still reads as continuous typing.
        let interval: TimeInterval = inflightText.count > 12_000 ? 0.08 : 1.0 / 30.0
        streamPaintTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            if !self.running { self.stopStreamPaintTimer(); return }
            if self.streamDirty {
                self.streamDirty = false
                self.paintStreamingBubble()
            }
        }
    }

    func stopStreamPaintTimer() {
        streamPaintTimer?.invalidate()
        streamPaintTimer = nil
        streamDirty = false
    }
    private var lastStreamPaint: Double = 0   // v2.20: streaming repaint throttle
    private var streamTailPending = false    // v2.20: trailing-edge paint scheduled

    // MARK: Status row (thinking / running tool / waiting)

    var flashGeneration = 0

    func flashStatus(_ t: String) {
        statusFlashText = t
        statusFlashUntil = Date().addingTimeInterval(2.5)
        updateStatusRow()
        // BUG (v2.10): nothing re-evaluated the status after the flash window,
        // so "Image attached ✓" stayed on screen forever. Schedule the re-check.
        flashGeneration += 1
        let gen = flashGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { [weak self] in
            guard let self, self.flashGeneration == gen else { return }
            self.updateStatusRow()
        }
    }

    /// WhatsApp-style typing indicator: a small assistant-style bubble pinned
    /// to the END of the chat (bottom of the scroll area, above the input bar),
    /// containing three bouncing dots — exactly like WhatsApp's "typing…"
    /// bubble. Tool/approval/flash states still use the text pill.
    /// v2.13: while the model works, ALWAYS the WhatsApp dots bubble — no more
    /// swapping to plain "Running a command…" text. The only text state left is
    /// the transient flash chip (image attached, errors), styled as a blue chip.
    func updateStatusRow() {
        if running {
            showTypingBubble()
            hideTextPill()
        } else if Date() < statusFlashUntil {
            hideTypingBubble()
            showTextPill(statusFlashText ?? "")
        } else {
            hideTypingBubble()
            hideTextPill()
        }
        updateSendButton()
    }

    // MARK: typing bubble (dots only, WhatsApp-style)

    private var typingBubbleWrap: NSView? = nil
    private var typingDots: TypingDotsView? = nil

    func showTypingBubble() {
        hideTextPill()
        if typingBubbleWrap == nil {
            let dots = TypingDotsView(frame: NSRect(x: 0, y: 0, width: 34, height: 12))
            dots.translatesAutoresizingMaskIntoConstraints = false   // BUG FIX (v2.14): without this
            // the autoresizing mask conflicts with the centerX/centerY constraints
            // and the dots rendered OFF-CENTER inside the bubble ("shaking dots
            // not centered" report).
            let bubble = NSView()
            bubble.wantsLayer = true
            bubble.translatesAutoresizingMaskIntoConstraints = false
            let bl = bubble.layer!
            bl.backgroundColor = bubbleGray.cgColor
            bl.cornerRadius = 13
            bl.cornerCurve = .continuous
            bl.borderWidth = 1
            bl.borderColor = hairline.cgColor
            bubble.addSubview(dots)
            NSLayoutConstraint.activate([
                dots.centerXAnchor.constraint(equalTo: bubble.centerXAnchor),
                dots.centerYAnchor.constraint(equalTo: bubble.centerYAnchor),
            ])
            let wrap = NSStackView(views: [bubble])
            wrap.orientation = .horizontal
            wrap.alignment = .leading
            wrap.translatesAutoresizingMaskIntoConstraints = false
            // WhatsApp-style typing bubble: small, at the end of the chat.
            stack.addArrangedSubview(wrap)
            wrap.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            bubble.leadingAnchor.constraint(equalTo: wrap.leadingAnchor).isActive = true
            NSLayoutConstraint.activate([
                bubble.widthAnchor.constraint(equalToConstant: 54),
                bubble.heightAnchor.constraint(equalToConstant: 26),
            ])
            typingBubbleWrap = wrap
            typingDots = dots
            animateRowIn(wrap, duration: 0.2)   // v2.17: dots bubble appears softly
            scrollToDate()
        }
        if typingDots?.animating != true {
            typingDots?.animating = true
        }
    }

    func hideTypingBubble() {
        typingDots?.animating = false
        if let w = typingBubbleWrap {
            stack.removeArrangedSubview(w)
            animateRowOut(w)   // v2.17: dots fade out instead of vanishing
        }
        typingBubbleWrap = nil
        typingDots = nil
    }

    /// v2.16: the typing-dots bubble must ALWAYS be the LAST row in the chat.
    /// While the agent works, rows get appended below it (streaming segments,
    /// sealed interims, approval cards, optimistic user bubbles) — without
    /// reordering, streaming text rendered BELOW the dots and the animation
    /// stranded mid-chat ("typing animation not at the bottom" on long
    /// answers). Move the dots wrap back to the end whenever that happens.
    func ensureTypingBubbleAtBottom() {
        guard let wrap = typingBubbleWrap else { return }
        guard stack.arrangedSubviews.last !== wrap else { return }
        wrap.wantsLayer = true   // v2.17: layer needed for the position glide
        let oldPos = wrap.layer?.position
        debugLog("typing dots moved to bottom (row \(stack.arrangedSubviews.firstIndex(of: wrap) ?? -1) of \(stack.arrangedSubviews.count))")
        // NSStackView has no move API: un-manage (view stays in the hierarchy),
        // then re-manage at the end. Its own constraints keep their anchors.
        stack.removeArrangedSubview(wrap)
        stack.addArrangedSubview(wrap)
        stack.layoutSubtreeIfNeeded()
        // v2.17: glide the dots from their old spot instead of teleporting —
        // a mid-transcript jump read as glitchy during streaming.
        if let l = wrap.layer, let from = oldPos, l.position != from {
            let glide = CABasicAnimation(keyPath: "position")
            glide.fromValue = NSValue(point: from)
            glide.duration = 0.22
            glide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            l.add(glide, forKey: "glide")
        }
    }

    // MARK: text pill (tools / approvals / flashes)

    func showTextPill(_ t: String) {
        if statusOverlay == nil {
            buildStatusOverlay()
        }
        statusLabel?.stringValue = t
        // v2.17: unified fade+scale in — also fixes the FIRST show, which
        // previously popped in unanimated (the host was born visible). Only
        // the hidden→shown transition animates: updateStatusRow re-invokes
        // this on every event, and re-triggering mid-fade would restart the
        // animation every delta (flicker).
        if let ov = statusOverlay, ov.isHidden {
            ov.isHidden = false
            animateRowIn(ov, duration: 0.24)
        }
        // v2.16: the pill grows the bottom zone → re-pin the transcript bottom
        // so the newest lines aren't left hidden behind the chip.
        scrollToDate()
    }

    func hideTextPill() {
        guard let ov = statusOverlay, !ov.isHidden else { return }
        // v2.17: fade the chip out (no teleport); model hidden when the fade lands.
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            ctx.allowsImplicitAnimation = true
            ov.animator().alphaValue = 0
        }, completionHandler: { [weak ov] in
            guard let ov, ov.alphaValue < 0.05 else { return }   // re-shown mid-fade → leave it
            ov.isHidden = true
            ov.alphaValue = 1
        })
    }

    func buildStatusOverlay() {
        let lbl = NSTextField(labelWithString: "")
        lbl.font = NSFont.systemFont(ofSize: 11)
        lbl.textColor = subText
        lbl.translatesAutoresizingMaskIntoConstraints = false

        // Original palette restored (v2.14): gray bubble, subtle border, muted
        // text — but now the chip lives in the bottom ZONE (a real layout row
        // above the input bar), so it never floats over the transcript/images.
        let pill = NSStackView(views: [lbl])
        pill.orientation = .horizontal
        pill.spacing = 7
        pill.alignment = .centerY
        pill.wantsLayer = true
        pill.layer!.backgroundColor = bubbleGray.cgColor
        pill.layer!.cornerRadius = 12
        pill.layer!.cornerCurve = .continuous
        pill.layer!.borderWidth = 1
        pill.layer!.borderColor = hairline.cgColor
        pill.layer!.masksToBounds = true
        pill.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
        pill.translatesAutoresizingMaskIntoConstraints = false

        // Host view so the chip is bottom-left aligned within the zone row.
        let host = NSView()
        host.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(pill)
        NSLayoutConstraint.activate([
            pill.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            pill.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])

        if let zone = bottomZone {
            zone.addArrangedSubview(host)
            host.widthAnchor.constraint(equalTo: zone.widthAnchor).isActive = true
        }
        host.isHidden = true   // v2.17: born hidden so the first show fades in
        statusOverlay = host
        statusLabel = lbl
    }

    func friendlyTool(_ name: String) -> String {
        switch name {
        case "terminal": return "a command"
        case "execute_code": return "code"
        case "web_search": return "a web search"
        case "web_extract": return "a web page"
        case "read_file": return "a file"
        case "write_file": return "a file"
        case "patch": return "an edit"
        case "browser_exec": return "the browser"
        case "delegate_task": return "a subagent"
        case "vision_analyze": return "image analysis"
        default: return name
        }
    }

    // MARK: Send button appearance (arrow ↔ stop)

    static func symbol(_ name: String) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .bold)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
    }

    func updateSendButton() {
        guard let b = sendButton else { return }
        if running {
            if b.identifier?.rawValue != "stop" {
                b.title = "■"
                b.font = NSFont.systemFont(ofSize: 11, weight: .bold)
                b.identifier = NSUserInterfaceItemIdentifier("stop")
            }
            b.isEnabled = true
            b.layer?.backgroundColor = blue.cgColor
        } else {
            if b.identifier?.rawValue != "send" {
                b.title = "↑"
                b.font = NSFont.systemFont(ofSize: 14, weight: .bold)
                b.identifier = NSUserInterfaceItemIdentifier("send")
            }
            b.isEnabled = connected
            b.layer?.backgroundColor = (connected ? blue : NSColor(srgbRed: 0.72, green: 0.75, blue: 0.80, alpha: 1)).cgColor
        }
        let dot = connected ? NSColor(srgbRed: 0.18, green: 0.72, blue: 0.42, alpha: 1) : NSColor(srgbRed: 0.72, green: 0.75, blue: 0.80, alpha: 1)
        connectionDot?.layer?.backgroundColor = dot.cgColor
        connectionDot?.toolTip = connected ? "Connected to Hermes" : "Hermes is not connected — open the Hermes app"
    }

    // MARK: Permission card

    func removeApprovalCard() {
        if let c = approvalCard {
            stack.removeArrangedSubview(c)
            animateRowOut(c)   // v2.17: card fades out instead of vanishing
        }
        approvalCard = nil
        approvalButtons = []
    }

    /// Keep prompt_id, execution_generation, and session_id on the card. The gateway
    /// rejects any approval.respond that is not exactly those three plus `choice`.
    func presentApproval(_ raw: [String: Any], sessionID: String) {
        var p = raw
        if jsonString(p["prompt_id"]) == nil, let rid = jsonString(p["request_id"]) {
            p["prompt_id"] = rid
        }
        if jsonInt(p["execution_generation"]) == nil, let g = executionGeneration {
            p["execution_generation"] = g
        }
        if jsonString(p["session_id"]) == nil, !sessionID.isEmpty {
            p["session_id"] = sessionID
        } else if jsonString(p["session_id"]) == nil, let sid = runtimeSid {
            p["session_id"] = sid
        }
        if let g = jsonInt(p["execution_generation"]) { executionGeneration = g }
        waitingForApproval = true
        showApprovalCard(p)
    }

    func showApprovalCard(_ p: [String: Any]) {
        pendingApproval = p
        removeApprovalCard()
        clearPlaceholderIfPresent()

        let card = NSView()
        card.wantsLayer = true
        card.translatesAutoresizingMaskIntoConstraints = false
        let cl = card.layer!
        cl.backgroundColor = NSColor.white.cgColor
        cl.cornerRadius = 12
        cl.cornerCurve = .continuous
        cl.borderWidth = 1
        cl.borderColor = NSColor(srgbRed: 0.85, green: 0.62, blue: 0.16, alpha: 1).cgColor

        let title = NSTextField(labelWithString: "⚠️ Permission needed")
        title.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        title.textColor = ink
        title.translatesAutoresizingMaskIntoConstraints = false

        var inner: [NSView] = [title]

        if let cmd = p["command"] as? String, !cmd.isEmpty {
            let cmdBox = NSView()
            cmdBox.wantsLayer = true
            cmdBox.translatesAutoresizingMaskIntoConstraints = false
            cmdBox.layer!.backgroundColor = fieldBg.cgColor
            cmdBox.layer!.cornerRadius = 8
            cmdBox.layer!.cornerCurve = .continuous
            let cmdLabel = WrappingField(wrappingLabelWithString: cmd)
            cmdLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
            cmdLabel.textColor = ink
            cmdLabel.translatesAutoresizingMaskIntoConstraints = false
            cmdLabel.lineBreakMode = .byCharWrapping
            cmdLabel.cell?.truncatesLastVisibleLine = false
            cmdLabel.cell?.usesSingleLineMode = false
            cmdLabel.drawsBackground = false
            cmdLabel.isBordered = false
            cmdLabel.isSelectable = true
            cmdBox.addSubview(cmdLabel)
            NSLayoutConstraint.activate([
                cmdLabel.topAnchor.constraint(equalTo: cmdBox.topAnchor, constant: 6),
                cmdLabel.leadingAnchor.constraint(equalTo: cmdBox.leadingAnchor, constant: 8),
                cmdLabel.trailingAnchor.constraint(equalTo: cmdBox.trailingAnchor, constant: -8),
                cmdLabel.bottomAnchor.constraint(equalTo: cmdBox.bottomAnchor, constant: -6),
            ])
            inner.append(cmdBox)
        }
        if let desc = p["description"] as? String, !desc.isEmpty {
            let d = NSTextField(wrappingLabelWithString: desc)
            d.font = NSFont.systemFont(ofSize: 11)
            d.textColor = subText
            d.translatesAutoresizingMaskIntoConstraints = false
            inner.append(d)
        }

        // `once` and `deny` are always legal. Session / always only when the prompt offers them —
        // the gateway refuses a choice that is not in this list.
        let choices = (p["choices"] as? [String]) ?? ["once", "deny"]
        let titles = ["once": "Allow", "session": "Allow this session", "always": "Always allow", "deny": "Deny"]
        let btns: [NSButton] = ["once", "session", "always", "deny"].compactMap { choice -> NSButton? in
            guard choices.contains(choice), let t = titles[choice] else { return nil }
            return self.approvalButton(t, choice: choice, primary: choice == "once")
        }
        approvalButtons = btns
        if !btns.isEmpty {
            let row = NSStackView(views: btns)
            row.orientation = .horizontal
            row.spacing = 8
            row.alignment = .centerY
            row.translatesAutoresizingMaskIntoConstraints = false
            inner.append(row)
        }

        let col = NSStackView(views: inner)
        col.orientation = .vertical
        col.spacing = 8
        col.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(col)
        NSLayoutConstraint.activate([
            col.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            col.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            col.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            col.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
        ])

        stack.addArrangedSubview(card)
        card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        approvalCard = card
        animateRowIn(card, duration: 0.24)   // v2.17: card slides softly into view
        ensureTypingBubbleAtBottom()   // v2.16: dots stay below the card too
        scrollToDate()
        debugLog("approval card shown: prompt=\(p["prompt_id"] ?? "?") gen=\(p["execution_generation"] ?? "?")")
    }

    // MARK: Clarify card (v2.27) — answer the agent's questions from the notch

    /// Wire contract (probed E2E against the live gateway): the gateway pushes a
    /// `clarify.request` event {payload: {kind:"clarify", prompt_id,
    /// execution_generation, question, choices?, multi_select?, timeout_s}};
    /// the answer is the canonical `clarify.respond` RPC with EXACTLY
    /// {session_id, execution_generation, prompt_id, answer} (answer "" = skip);
    /// `clarify.settled` withdraws the prompt (answered / timed out / cancelled).
    func removeClarifyCard() {
        if let c = clarifyCard {
            stack.removeArrangedSubview(c)
            animateRowOut(c)   // fade out like the approval card
        }
        clarifyCard = nil
        clarifyButtons = []
        clarifyTextField = nil
    }

    func presentClarify(_ raw: [String: Any], sessionID: String) {
        var p = raw
        if jsonString(p["prompt_id"]) == nil, let rid = jsonString(p["request_id"]) {
            p["prompt_id"] = rid
        }
        if jsonInt(p["execution_generation"]) == nil, let g = executionGeneration {
            p["execution_generation"] = g
        }
        if jsonString(p["session_id"]) == nil, !sessionID.isEmpty {
            p["session_id"] = sessionID
        } else if jsonString(p["session_id"]) == nil, let sid = runtimeSid {
            p["session_id"] = sid
        }
        if let g = jsonInt(p["execution_generation"]) { executionGeneration = g }
        waitingForInput = true
        pendingClarify = p
        showClarifyCard(p)
    }

    /// `(Recommended)` is presentation only — the backend strips it from the answer;
    /// show the clean label and send the RAW choice back.
    static let clarifyRecommendedSuffix = " (Recommended)"

    func showClarifyCard(_ p: [String: Any], otherMode: Bool = false) {
        pendingClarify = p
        removeClarifyCard()
        clearPlaceholderIfPresent()

        let card = NSView()
        card.wantsLayer = true
        card.translatesAutoresizingMaskIntoConstraints = false
        let cl = card.layer!
        cl.backgroundColor = NSColor.white.cgColor
        cl.cornerRadius = 12
        cl.cornerCurve = .continuous
        cl.borderWidth = 1.25
        cl.borderColor = blue.withAlphaComponent(0.55).cgColor

        let title = NSTextField(labelWithString: "❓ Hermes needs an answer")
        title.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        title.textColor = ink
        title.translatesAutoresizingMaskIntoConstraints = false

        var inner: [NSView] = [title]

        if let q = p["question"] as? String, !q.isEmpty {
            let ql = NSTextField(wrappingLabelWithString: q)
            ql.font = NSFont.systemFont(ofSize: 11.5)
            ql.textColor = ink
            ql.translatesAutoresizingMaskIntoConstraints = false
            inner.append(ql)
        }

        let rawChoices = (p["choices"] as? [String]) ?? []
        let multi = (p["multi_select"] as? Bool) ?? false
        var btns: [NSButton] = []

        if !rawChoices.isEmpty {
            let clean = rawChoices.map { c in
                c.lowercased().hasSuffix(Self.clarifyRecommendedSuffix.lowercased())
                    ? String(c.dropLast(Self.clarifyRecommendedSuffix.count)) : c
            }
            if otherMode {
                btns.append(contentsOf: clarifyTextRow(&inner))
            } else if multi {
                // checkboxes: identifier "chk:<raw>" so the answer can carry the raw labels
                for (i, c) in clean.enumerated() {
                    let cb = NSButton(title: c, target: self, action: #selector(clarifyClicked(_:)))
                    cb.setButtonType(.switch)
                    cb.font = NSFont.systemFont(ofSize: 11.5)
                    cb.contentTintColor = ink
                    cb.identifier = NSUserInterfaceItemIdentifier("chk:" + rawChoices[i])
                    cb.translatesAutoresizingMaskIntoConstraints = false
                    btns.append(cb)
                }
                let send = clarifyPillButton("Answer", identifier: "multi-answer", primary: true)
                btns.append(send)
            } else {
                for (i, c) in clean.enumerated() {
                    btns.append(clarifyPillButton(c, identifier: rawChoices[i], primary: i == 0))
                }
                btns.append(clarifyPillButton("✏️ Other…", identifier: "other", primary: false))
            }
        } else {
            btns.append(contentsOf: clarifyTextRow(&inner))
        }
        btns.append(clarifyPillButton("Skip", identifier: "skip", primary: false))

        var btnRow: [NSView] = []
        for b in btns { b.translatesAutoresizingMaskIntoConstraints = false; btnRow.append(b) }
        let row = NSStackView(views: btnRow)
        row.orientation = .horizontal
        row.spacing = 8
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        inner.append(row)
        clarifyButtons = btns

        let col = NSStackView(views: inner)
        col.orientation = .vertical
        col.spacing = 8
        col.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(col)
        NSLayoutConstraint.activate([
            col.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            col.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            col.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            col.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
        ])

        stack.addArrangedSubview(card)
        card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        clarifyCard = card
        animateRowIn(card, duration: 0.24)
        ensureTypingBubbleAtBottom()
        scrollToDate()
        debugLog("clarify card shown: prompt=\(p["prompt_id"] ?? "?") gen=\(p["execution_generation"] ?? "?") multi=\(multi) choices=\(rawChoices.count) other=\(otherMode)")
    }

    /// The "Other…"/open-ended input: a small text field + a Send button.
    /// Returns the button(s) to add to the answer row; the field goes into `inner`.
    func clarifyTextRow(_ inner: inout [NSView]) -> [NSButton] {
        let field = NSTextField()
        field.font = NSFont.systemFont(ofSize: 11.5)
        field.placeholderString = "Type your answer…"
        field.target = self
        field.action = #selector(clarifyClicked(_:))
        field.identifier = NSUserInterfaceItemIdentifier("text-answer")
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setContentHuggingPriority(.init(250), for: .horizontal)
        field.widthAnchor.constraint(equalToConstant: 200).isActive = true
        inner.append(field)
        clarifyTextField = field
        return [clarifyPillButton("Send", identifier: "text-answer", primary: true)]
    }

    func clarifyPillButton(_ title: String, identifier: String, primary: Bool) -> NSButton {
        let font = NSFont.systemFont(ofSize: 12, weight: primary ? .semibold : .medium)
        let b = NSButton(title: title, target: self, action: #selector(clarifyClicked(_:)))
        let cell = PadCell(textCell: title)
        cell.font = font
        b.cell = cell
        b.setButtonType(.momentaryPushIn)
        b.isBordered = false
        b.font = font
        b.title = title
        b.target = self
        b.action = #selector(clarifyClicked(_:))
        b.contentTintColor = primary ? .white : ink
        b.wantsLayer = true
        b.layer!.backgroundColor = (primary ? blue : fieldBg).cgColor
        b.layer!.cornerRadius = 8
        b.layer!.cornerCurve = .continuous
        if !primary {
            b.layer!.borderWidth = 1
            b.layer!.borderColor = hairline.cgColor
        }
        b.identifier = NSUserInterfaceItemIdentifier(identifier)
        b.translatesAutoresizingMaskIntoConstraints = false
        let titleWidth = (title as NSString).size(withAttributes: [.font: font]).width
        b.widthAnchor.constraint(equalToConstant: max(64, ceil(titleWidth) + 28)).isActive = true
        b.heightAnchor.constraint(equalToConstant: 28).isActive = true
        return b
    }

    @objc func clarifyClicked(_ sender: Any?) {
        guard let p = pendingClarify, let pid = jsonString(p["prompt_id"]) else { return }
        let btn = sender as? NSButton
        let field = sender as? NSTextField
        // Enter in the "Other" text field fires its action with the FIELD as sender —
        // treat that as "send the text"; toggling a checkbox only flips its state.
        var ident = btn?.identifier?.rawValue ?? ""
        if field != nil { ident = "text-answer" }
        if ident.hasPrefix("chk:") { return }   // a checkbox toggle, not an answer
        switch ident {
        case "skip":
            sendClarifyAnswer("", pid: pid, p: p)
        case "other":
            showClarifyCard(p, otherMode: true)
        case "multi-answer":
            let sel = clarifyButtons
                .filter { $0.identifier?.rawValue.hasPrefix("chk:") ?? false && $0.state == .on }
                .compactMap { String($0.identifier!.rawValue.dropFirst(4)) }
            guard !sel.isEmpty else { return }
            if let data = try? JSONSerialization.data(withJSONObject: sel),
               let json = String(data: data, encoding: .utf8) {
                // multi-select answers travel as a JSON array string (the tool's
                // _clean_answer parses it back into a list)
                sendClarifyAnswer(json, pid: pid, p: p)
            } else {
                sendClarifyAnswer(sel.joined(separator: ", "), pid: pid, p: p)
            }
        case "text-answer":
            let txt = clarifyTextField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !txt.isEmpty else { return }
            sendClarifyAnswer(txt, pid: pid, p: p)
        default:
            // a single-select choice button — its identifier is the RAW choice
            sendClarifyAnswer(ident, pid: pid, p: p)
        }
    }

    /// Send clarify.respond and verify the backend resolved it. A nil frame (socket
    /// down) or an error (stale runtime sid — the backend detaches on every WS drop)
    /// is NOT success: re-attach for a fresh runtime sid and retry once, like
    /// respondApproval. The card stays until Hermes accepts the answer.
    func sendClarifyAnswer(_ answer: String, pid: String, p: [String: Any], retriesLeft: Int = 1) {
        let sid = jsonString(p["session_id"]) ?? runtimeSid ?? ""
        let gen = jsonInt(p["execution_generation"]) ?? executionGeneration ?? 0
        debugLog("clarify respond send: answer=\(answer.prefix(60)) pid=\(pid) gen=\(gen) retries=\(retriesLeft)")
        for b in clarifyButtons { b.isEnabled = false }
        gw.request("clarify.respond", [
            "session_id": sid,
            "execution_generation": gen,
            "prompt_id": pid,
            "answer": answer,
        ]) { [weak self] frame in
            guard let self else { return }
            let result = frame?["result"] as? [String: Any]
            if frame?["error"] == nil, result != nil {
                debugLog("clarify respond OK: pid=\(pid)")
                self.pendingClarify = nil
                self.waitingForInput = false
                self.removeClarifyCard()
                self.flashStatus("✓ Answered — Hermes is thinking")
                self.updateStatusRow()
            } else if retriesLeft > 0 {
                let errDesc = frame.flatMap { ($0["error"] as? [String: Any]).map { String(describing: $0) } } ?? "nil frame"
                debugLog("clarify respond failed (\(errDesc)); re-attaching and retrying once")
                if let stored = self.currentStoredId, !stored.isEmpty {
                    self.resumeStored(stored) {
                        var p2 = p
                        p2["session_id"] = self.runtimeSid ?? sid
                        self.sendClarifyAnswer(answer, pid: pid, p: p2, retriesLeft: 0)
                    }
                } else {
                    self.clarifyDeliveryFailed()
                }
            } else {
                self.clarifyDeliveryFailed()
            }
        }
    }

    func clarifyDeliveryFailed() {
        debugLog("clarify respond gave up — re-enabling buttons")
        flashStatus("Couldn't deliver the answer — answer in the Hermes app")
        for b in clarifyButtons { b.isEnabled = true }
        updateStatusRow()
    }

    func approvalButton(_ title: String, choice: String, primary: Bool) -> NSButton {
        let font = NSFont.systemFont(ofSize: 12, weight: primary ? .semibold : .medium)
        let deny = choice == "deny"
        let tint: NSColor = primary ? .white : (deny
            ? NSColor(srgbRed: 0.62, green: 0.22, blue: 0.18, alpha: 1)
            : ink)
        let b = NSButton(title: title, target: self, action: #selector(approveClicked(_:)))
        let cell = PadCell(textCell: title)
        cell.font = font
        b.cell = cell
        b.setButtonType(.momentaryPushIn)
        b.isBordered = false
        b.font = font
        b.title = title
        b.target = self
        b.action = #selector(approveClicked(_:))
        b.contentTintColor = tint
        b.wantsLayer = true
        b.layer!.backgroundColor = (primary ? blue : fieldBg).cgColor
        b.layer!.cornerRadius = 8
        b.layer!.cornerCurve = .continuous
        if !primary {
            b.layer!.borderWidth = 1
            b.layer!.borderColor = hairline.cgColor
        }
        b.identifier = NSUserInterfaceItemIdentifier(choice)
        b.translatesAutoresizingMaskIntoConstraints = false
        let titleWidth = (title as NSString).size(withAttributes: [.font: font]).width
        b.widthAnchor.constraint(equalToConstant: ceil(titleWidth) + 28).isActive = true
        b.heightAnchor.constraint(equalToConstant: 28).isActive = true
        return b
    }

    @objc func approveClicked(_ sender: NSButton) {
        guard let p = pendingApproval,
              let choice = sender.identifier?.rawValue else { return }
        // v2.24: the gateway's approval.respond resolves by request_id (uuid hex
        // string) + choice + session_id (methods_prompt.py). It has no
        // execution_generation / prompt_id — the v2.23 shape was ignored and the
        // card never unblocked the turn.
        guard let requestID = jsonString(p["request_id"]) ?? jsonString(p["prompt_id"]) else {
            flashStatus("Couldn't grant that — the request was missing an id")
            debugLog("approval missing request_id: \\(p.keys.sorted())")
            return
        }
        let sid = jsonString(p["session_id"]) ?? runtimeSid ?? ""
        guard !sid.isEmpty else {
            flashStatus("No live session to approve")
            return
        }
        debugLog("approval respond: \(choice) request=\(requestID) sid=\(sid)")
        // disable further clicks on this card
        for b in approvalButtons { b.isEnabled = false }
        if let card = approvalCard {
            for v in card.subviews {
                for sv in (v as? NSStackView)?.views ?? [] {
                    (sv as? NSButton)?.isEnabled = false
                }
            }
        }
        respondApproval(sid: sid, requestID: requestID,
                        choice: choice, retriesLeft: 1)
    }

    /// Send approval.respond and verify the backend actually resolved it.
    /// A nil frame (socket down) or an error frame (stale runtime sid — the backend
    /// detaches sessions on every WS drop, and our socket drops every few minutes)
    /// is NOT success: the agent thread is still blocked and the Hermes app still
    /// shows the prompt. Re-attach to the stored session for a fresh runtime sid
    /// and retry once before giving up. The card stays up until Hermes accepts
    /// the answer — dismiss only on a real resolution.
    func respondApproval(sid: String, requestID: String,
                         choice: String, retriesLeft: Int) {
        let params: [String: Any] = [
            "session_id": sid,
            "request_id": requestID,
            "choice": choice,
        ]
        debugLog("approval respond send: choice=\(choice) request=\(requestID) sid=\(sid) retriesLeft=\(retriesLeft)")
        gw.request("approval.respond", params) { [weak self] frame in
            guard let self else { return }
            // Accept the gateway's two success shapes: {resolved: N>0} or {status: ...}.
            let result = frame?["result"] as? [String: Any]
            let resolved = jsonInt(result?["resolved"]) ?? 0
            let status = jsonString(result?["status"])
            if resolved > 0 || (frame?["error"] == nil && result != nil && status != "pending") {
                debugLog("approval respond OK: \(choice) for \(requestID) (resolved \(resolved) status \(status ?? "?"))")
                self.pendingApproval = nil
                self.waitingForApproval = false
                let msg: String
                switch choice {
                case "deny": msg = "✕ Denied — agent will not run it"
                case "session": msg = "✓ Approved for this session — running"
                case "always": msg = "✓ Always allowed — running"
                default: msg = "✓ Allowed — running"
                }
                self.flashStatus(msg)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self else { return }
                    self.removeApprovalCard()
                    self.updateStatusRow()
                    // if more approvals are queued, surface the next one
                    self.pollPendingApprovals()
                }
                return
            }
            let errDesc = frame.flatMap { ($0["error"] as? [String: Any]).map { String(describing: $0) } }
                ?? "nil frame (socket down / timeout)"
            debugLog("approval respond FAILED for \(requestID): \(errDesc)")
            if retriesLeft > 0, let stored = self.currentStoredId, stored != "__new__" {
                // Stale sid: re-attach to the stored session, then retry once.
                self.resumeStored(stored) { [weak self] in
                    guard let self else { return }
                    let freshSid = self.runtimeSid ?? sid
                    self.respondApproval(sid: freshSid, requestID: requestID,
                                         choice: choice, retriesLeft: retriesLeft - 1)
                }
                return
            }
            // Honest failure: re-enable the buttons (the approval is still pending)
            // and tell the user where it can actually be answered.
            if let card = self.approvalCard {
                for v in card.subviews {
                    for sv in (v as? NSStackView)?.views ?? [] {
                        (sv as? NSButton)?.isEnabled = true
                    }
                }
            }
            self.flashStatus("Couldn't reach Hermes — approve in the Hermes app")
        }
    }

    /// Query the pending-approval queue and surface the next one (or clear the
    /// waiting state when it drained — e.g. answered from the Hermes app).
    func pollPendingApprovals() {
        let sid = runtimeSid ?? ""
        guard !sid.isEmpty else { return }
        gw.request("approval.pending", ["session_id": sid]) { [weak self] frame in
            guard let self else { return }
            guard let res = frame?["result"] as? [String: Any],
                  let list = res["approvals"] as? [[String: Any]] else { return }
            if let next = list.first {
                self.waitingForApproval = true
                self.showApprovalCard(next)
            } else {
                self.waitingForApproval = false
                self.removeApprovalCard()
            }
            self.updateStatusRow()
        }
    }

    // MARK: Micro-animations (v2.17)
    //
    // One small vocabulary for motion so everything feels like the same app:
    // things that appear fade+scale in ~0.2-0.3s easeOut; things that vanish
    // fade+shrink ~0.18s easeIn; nothing teleports. Transform/opacity only
    // (GPU-cheap, no layout thrash); every model value is left at its final
    // state — animation is purely presentational.

    /// Fade+scale a freshly-added view in. Alpha starts at 0 and the layer
    /// transform at 96% (pivoted at the view's centre — AppKit anchors
    /// layer-backed views bottom-left); both animate to final together.
    func animateRowIn(_ v: NSView, duration: Double = 0.28) {
        v.wantsLayer = true
        v.alphaValue = 0
        v.superview?.layoutSubtreeIfNeeded()   // real bounds for the scale pivot
        var start = CATransform3DIdentity
        let b = v.bounds
        if b.width > 1, b.height > 1 {
            let s: CGFloat = 0.96
            // v2.19: centre pivot done RIGHT — p' = S·p + (I−S)·centre. The old
            // S·T composition pivoted at the bottom-left corner (same bug as
            // the notch fold).
            start = CATransform3DMakeScale(s, s, 1)
            start.m41 = (1 - s) * b.midX
            start.m42 = (1 - s) * b.midY
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        v.layer?.transform = start
        CATransaction.commit()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            v.animator().alphaValue = 1
            v.layer?.transform = CATransform3DIdentity
        })
    }

    /// v2.19: message-send entrance — the bubble springs UP out of the input
    /// bar: scale 0.72 pivoted at its bottom corner on the SEND side (right for
    /// user bubbles where the ↑ button sits, left for assistant), quick alpha
    /// fade-in, then a short spring to full size. Feels like the message is
    /// launched from the composer, not dropped into the list.
    func animateBubbleIn(_ wrap: NSView, fromSender: Bool) {
        wrap.wantsLayer = true
        wrap.alphaValue = 0
        wrap.superview?.layoutSubtreeIfNeeded()   // real bounds before pivoting
        var start = CATransform3DIdentity
        let b = wrap.bounds
        if b.width > 1, b.height > 1 {
            let s: CGFloat = 0.72
            start = CATransform3DMakeScale(s, s, 1)
            start.m41 = (1 - s) * (fromSender ? b.maxX : b.minX)   // bottom corner, send side
            start.m42 = (1 - s) * b.minY
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        wrap.layer?.transform = start
        CATransaction.commit()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            wrap.animator().alphaValue = 1
        })
        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: start)
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        spring.mass = 0.8
        spring.stiffness = 260
        spring.damping = 20
        spring.duration = spring.settlingDuration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        wrap.layer?.add(spring, forKey: "bubbleIn")
        wrap.layer?.transform = CATransform3DIdentity   // model = final state
        CATransaction.commit()
    }

    /// Fade+shrink a view out, removing it when the animation lands. Callers
    /// must first drop the view from its stack's arranged subviews (the view
    /// stays visually in place while it fades).
    func animateRowOut(_ v: NSView, then: (() -> Void)? = nil) {
        v.wantsLayer = true
        let b = v.bounds
        var end = CATransform3DIdentity
        if b.width > 1, b.height > 1 {
            let s: CGFloat = 0.94
            // v2.19: correct centre pivot (see animateRowIn).
            end = CATransform3DMakeScale(s, s, 1)
            end.m41 = (1 - s) * b.midX
            end.m42 = (1 - s) * b.midY
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            ctx.allowsImplicitAnimation = true
            v.animator().alphaValue = 0
            v.layer?.transform = end
        }, completionHandler: {
            v.removeFromSuperview()
            then?()
        })
    }

    /// Tiny tactile pulse for the send/stop button when its state flips.
    func pulseSendButton() {
        guard let b = sendButton, let l = b.layer else { return }
        let bb = b.bounds
        guard bb.width > 1 else { return }
        let s: CGFloat = 0.86
        // v2.19: correct centre pivot (see animateRowIn).
        var squish = CATransform3DMakeScale(s, s, 1)
        squish.m41 = (1 - s) * bb.midX
        squish.m42 = (1 - s) * bb.midY
        let pulse = CAKeyframeAnimation(keyPath: "transform")
        pulse.values = [NSValue(caTransform3D: CATransform3DIdentity),
                        NSValue(caTransform3D: squish),
                        NSValue(caTransform3D: CATransform3DIdentity)]
        pulse.duration = 0.18
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        l.add(pulse, forKey: "pulse")
    }

    /// Fade the "jump to bottom" pill in/out instead of popping it.
    /// Target-state dedupe (v2.17): streaming re-checks at-bottom on every
    /// delta; identical targets must not restart the fade.
    func setScrollButton(hidden: Bool) {
        guard let btn = scrollBottomButton else { return }
        let shown = !hidden
        if scrollBtnTarget == shown { return }
        scrollBtnTarget = shown
        if hidden {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                ctx.allowsImplicitAnimation = true
                btn.animator().alphaValue = 0
            }, completionHandler: { [weak btn] in
                guard let btn, self.scrollBtnTarget == false else { return }   // re-shown mid-fade → keep
                btn.isHidden = true
            })
        } else {
            btn.isHidden = false
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ctx.allowsImplicitAnimation = true
                btn.animator().alphaValue = 1
            })
        }
    }

    // MARK: Scrolling

    @objc func jumpToBottom() {
        userScrolledUp = false
        suppressScrollTracking = true   // ignore the programmatic scroll we're about to animate
        window?.contentView?.layoutSubtreeIfNeeded()
        stack.layoutSubtreeIfNeeded()
        let contentH = scroll.contentView.frame.height
        let target = NSPoint(x: 0, y: max(0, stack.frame.height - contentH + 12))
        setScrollButton(hidden: true)   // v2.17: pill fades out as we fly down
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.34
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            // v2.17: smooth flight to the bottom instead of an instant jump
            scroll.contentView.animator().setBoundsOrigin(target)
        }, completionHandler: { [weak self] in
            guard let self else { return }
            self.scroll.reflectScrolledClipView(self.scroll.contentView)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                self?.suppressScrollTracking = false
                self?.updateScrollButton()
            }
        })
    }

    /// Show the floating ↓ pill when the transcript is scrolled up away from the bottom.
    /// Guarded by an explicit flag, not `isHidden` — `isHidden` only flips in the animation's
    /// completion handler, so checking it left the pill stuck when several updates raced.
    /// Suppress the auto scroll-to-bottom while the user is reading up: only the ↓ pill jumps back.
    var suppressScrollTracking = false
    var programmaticScrollFlight = false   // v2.18: true while OUR animated scroll glides

    func updateScrollButton() {
        guard scrollBottomButton != nil, !suppressScrollTracking else { return }
        // v2.20: no layout pass here — scrollToDate (the caller on every content
        // change) JUST did a full layout; a second one per delta is pure waste.
        // Frames are current whenever this runs on the main queue after layout.
        let contentH = scroll.contentView.frame.height
        let cur = scroll.contentView.bounds.origin.y
        let maxOff = max(0, stack.frame.height - contentH + 12)
        setScrollButton(hidden: maxOff - cur < 40)   // v2.17: animated pill show/hide
    }


    /// Auto-scroll helper: used when new content arrives. Honors `userScrolledUp`
    /// (reading up the transcript during streaming → stay put, pill stays visible).
    func scrollToDate(animated: Bool = false) {
        if buildingTranscript { return }   // v2.20: batch rebuild — one scroll at the end, not per bubble
        DispatchQueue.main.async {
            guard !self.userScrolledUp else { return }
            // v2.16: force a FULL-tree layout (root down) before measuring.
            // Bottom-zone growth (image strip, status pill, taller input)
            // resizes the scroll view via constraints; laying out only the
            // stack left the clip view's frame STALE, so the offset was
            // computed for the old, taller viewport — the newest lines stayed
            // hidden behind the strip until the user scrolled by hand.
            self.window?.contentView?.layoutSubtreeIfNeeded()
            self.stack.layoutSubtreeIfNeeded()
            let contentH = self.scroll.contentView.frame.height
            let pt = NSPoint(x: 0, y: max(0, self.stack.frame.height - contentH + 12))
            if animated {
                // v2.17: glide to the new bottom instead of snapping —
                // streaming follow feels buttery.
                // v2.18 BUG FIX: the animator moves the clip bounds EVERY
                // FRAME, and every frame posts boundsDidChange → userDidScroll
                // saw the FIRST frame still ≥40pt short of the bottom and
                // latched userScrolledUp = true on OUR OWN animation. Auto-
                // follow then died for the rest of the turn — the transcript
                // froze, and pasting an image covered the newest lines. Mark
                // the flight so it is never misread as the user scrolling.
                self.programmaticScrollFlight = true
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.16
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    ctx.allowsImplicitAnimation = true
                    self.scroll.contentView.animator().setBoundsOrigin(pt)
                }, completionHandler: { [weak self] in
                    self?.programmaticScrollFlight = false
                    self?.updateScrollButton()
                })
            } else {
                self.scroll.contentView.scroll(to: pt)
            }
            self.scroll.reflectScrolledClipView(self.scroll.contentView)
            self.updateScrollButton()
        }
    }

    // Live scroll tracking: keep the ↓ pill in sync while the user scrolls manually.
    // Scrolling up during a turn also arms the "reading up" suppression so auto
    // scroll-to-bottom stops yanking the view; clicking the pill clears it.
    var scrollObserver: Any? = nil
    var userScrolledUp = false

    func startScrollObserving() {
        guard scrollObserver == nil else { return }
        scrollContentView = scroll.contentView
        scrollContentView?.postsBoundsChangedNotifications = true
        scrollContentView?.postsFrameChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main
        ) { [weak self] _ in self?.userDidScroll() }
    }

    var scrollContentView: NSClipView? = nil

    func userDidScroll() {
        if programmaticScrollFlight { return }   // v2.18: our own animated scroll, not the user
        guard !suppressScrollTracking else { return }
        let contentH = scroll.contentView.frame.height
        let cur = scroll.contentView.bounds.origin.y
        let maxOff = max(0, stack.frame.height - contentH + 12)
        let atBottom = maxOff - cur < 40
        if !atBottom {
            userScrolledUp = true
        }
        updateScrollButton()
    }

    // MARK: Notch attach + animate

    func notchFrame() -> NSRect {
        guard let screen = NSScreen.main else { return .zero }
        let f = screen.frame
        let visible = screen.visibleFrame
        let panelW = panelSize.width, panelH = panelSize.height
        // v2.18: window = card + side margins + bottom margin, with the window's
        // TOP edge flush at the menu bar's bottom (visible.maxY) so the card
        // tucks right under the notch. (v2.17's extra top margin slid the card
        // under the menu bar, which draws over it — "doesn't reach the top".)
        let x = visible.midX - panelW / 2 - kShadowMargin
        let y = visible.maxY - panelH - kShadowMargin
        return NSRect(x: x, y: y, width: panelW + 2 * kShadowMargin, height: panelH + kShadowMargin)
    }

    @objc func toggle() {
        guard let w = window, !isAnimating else { return }
        if panelVisible { closePanel() } else { openPanel() }
    }

    /// The transform the card rests at while "folded into the notch": a tiny
    /// fold at the card's top-centre — the notch line.
    func cardSliverTransform() -> CATransform3D {
        guard let cw = cardWrap, cw.bounds.width > 1, cw.bounds.height > 1 else { return CATransform3DIdentity }
        let b = cw.bounds
        let sx: CGFloat = 0.06, sy: CGFloat = 0.035
        // v2.19 BUG FIX: scale about the card's TOP-CENTRE (the notch). The
        // old code composed the matrices in the WRONG ORDER —
        // CATransform3DTranslate(S, d) = S·T (translate THEN scale about the
        // layer origin), so the card folded into / grew out of the BOTTOM-LEFT
        // CORNER instead of the notch. The correct affine for pivot P is
        // p' = S·p + (I−S)·P, written directly into the translation
        // components. P = (midX, maxY): top-centre in bottom-left-origin
        // layer coords, so the fold hugs the notch line and the card unfolds
        // downward from it.
        var m = CATransform3DMakeScale(sx, sy, 1)
        m.m41 = (1 - sx) * b.midX
        m.m42 = (1 - sy) * b.maxY
        return m
    }

    func openPanel() {
        guard let w = window else { return }
        isAnimating = true
        let final = notchFrame()
        scheduleSessionsRefresh()
        // v2.17: the card UNFOLDS from the notch. The window is placed at its
        // final rect and only the card layer's transform animates (window FRAME
        // animation + native shadow recomputation was the old flash-artifact
        // source; the native shadow is gone — the card's layer owns the shadow
        // now, so it rides along with the transform).
        w.setFrame(final, display: false)
        w.contentView?.layoutSubtreeIfNeeded()   // card needs real bounds before the sliver math
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cardWrap?.layer?.transform = cardSliverTransform()
        CATransaction.commit()
        w.alphaValue = 1
        w.makeKeyAndOrderFront(nil)   // .nonactivatingPanel: the panel becomes KEY
        // (typing/⌘V reach it) WITHOUT activating the app — the previously-used
        // app stays frontmost, keeps its menu bar and Dock icon, zero focus steal.
        // If AppKit expanded the window (autolayout overflow at key time), snap back.
        if w.frame.size != final.size {
            debugLog("openPanel: size drifted \(w.frame.size), resetting to \(final.size)")
            w.setFrame(final, display: true)
        }
        // v2.18: NO window fade. v2.17 faded alpha in over 0.15s while the
        // spring was already ~80% settled by then — the unfold was masked and
        // it read as a plain fade-in ("no longer opens from the notch"). The
        // sliver itself is the reveal: a small white sliver hugging the notch
        // springs open into the full card.
        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: cardSliverTransform())
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        spring.mass = 1.0
        spring.stiffness = 170
        spring.damping = 20
        spring.duration = spring.settlingDuration
        CATransaction.begin()
        CATransaction.setCompletionBlock {
            self.isAnimating = false
            self.panelVisible = true
            w.makeFirstResponder(self.inputText)
            // v2.13 probe: while the panel is open the app must NOT be active
            // (menu bar + Dock belong to the previously-used app) yet the panel
            // must be the key window (keyboard focus for typing + ⌘V).
            let kwName = NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "none"
            let fm = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
            debugLog("v2.18 openPanel done: appActive=\(NSApp.isActive) keyWindow=\(kwName) frontmost=\(fm)")
            // make sure we're attached so the freshest transcript renders
            if self.runtimeSid == nil && self.pickedStoredId != nil {
                self.resumeStored(self.pickedStoredId!)
            }
        }
        CATransaction.setDisableActions(true)
        cardWrap?.layer?.add(spring, forKey: "notchOpen")
        cardWrap?.layer?.transform = CATransform3DIdentity   // model = final state
        CATransaction.commit()
    }

    func closePanel() {
        guard let w = window else { return }
        isAnimating = true
        // v2.18: the card folds back up into the notch, and the FOLD is the
        // star — a short tail fade only dissolves the leftover sliver at the
        // end. Explicit CABasicAnimation: setting a layer transform inside
        // NSAnimationContext (v2.17) relied on AppKit implicit layer actions,
        // which are unreliable for direct CALayer property sets.
        let fold = CABasicAnimation(keyPath: "transform")
        fold.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        fold.toValue = NSValue(caTransform3D: cardSliverTransform())
        fold.duration = 0.26
        fold.timingFunction = CAMediaTimingFunction(name: .easeIn)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cardWrap?.layer?.add(fold, forKey: "notchClose")
        cardWrap?.layer?.transform = cardSliverTransform()   // model = sliver
        CATransaction.commit()
        // tail fade: dissolve the sliver over the last 0.12s so it never pops
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.12
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                ctx.allowsImplicitAnimation = true
                w.animator().alphaValue = 0
            })
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.27) {
            w.orderOut(nil)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.cardWrap?.layer?.transform = CATransform3DIdentity
            CATransaction.commit()
            w.alphaValue = 1
            self.isAnimating = false
            self.panelVisible = false
            debugLog("v2.18 closePanel done (card folded into the notch)")
        }
    }

    func registerHotkey() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let hotKeyID = EventHotKeyID(signature: OSType(0x4E48524D), id: 1)
        var hk: EventHotKeyRef?
        let mods = UInt32(optionKey | shiftKey)
        RegisterEventHotKey(UInt32(kVK_ANSI_H), mods, hotKeyID, GetApplicationEventTarget(), 0, &hk)
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { (NSApp.delegate as! AppDelegate).toggle() }
            return noErr
        }, 1, &eventType, nil, nil)
    }

    // MARK: Paste funnel

    /// Catch-all for ⌘V (nil-target `paste:` actions walk the responder chain and
    /// terminate at the app delegate). Whatever holds first-responder — a read-only
    /// bubble, the window, the input itself — the paste lands here if unhandled
    /// earlier and is funneled into the composer's image-or-text paste. v2.6.2.
    @objc func paste(_ sender: Any?) {
        debugLog("paste: funneled via AppDelegate responder chain")
        inputText.paste(sender)
    }

    // MARK: Pending image chips (paste/drop staging above the input bar)

    func addPendingImage(_ path: String) {
        guard pendingImages.count < 4 else { return }
        pendingImages.append(path)
        rebuildImageStrip()
        NSSound.beep()   // audible confirmation the paste landed
        debugLog("image staged: \(path)")
    }

    func rebuildImageStrip() {
        let previousStrip = imageStripRow
        imageStripRow = nil
        imageStrip = nil
        if let old = previousStrip {
            // v2.17: fade the old strip out instead of a hard vanish; if a new
            // strip is being built it fades in fresh below (soft crossfade).
            if let zone = bottomZone, zone.arrangedSubviews.contains(old) {
                zone.removeArrangedSubview(old)
            }
            animateRowOut(old)
        }
        guard !pendingImages.isEmpty, let zone = bottomZone else {
            scrollToDate()   // v2.16: strip removed → viewport grew; re-pin bottom
            return
        }
        let strip = NSStackView()
        strip.orientation = .horizontal
        strip.spacing = 6
        strip.alignment = .bottom
        strip.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        for path in pendingImages {
            let cell = NSView()
            cell.translatesAutoresizingMaskIntoConstraints = false
            let iv = NSImageView()
            iv.image = NSImage(contentsOfFile: path)
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.wantsLayer = true
            iv.layer!.backgroundColor = fieldBg.cgColor
            iv.layer!.cornerRadius = 8
            iv.layer!.cornerCurve = .continuous
            iv.layer!.masksToBounds = true
            iv.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(iv)
            let x = NSButton(title: "✕", target: self, action: #selector(removePendingImage(_:)))
            x.isBordered = false
            x.font = NSFont.systemFont(ofSize: 8, weight: .bold)
            x.contentTintColor = .white
            x.wantsLayer = true
            x.layer!.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
            x.layer!.cornerRadius = 7
            x.identifier = NSUserInterfaceItemIdentifier(path)
            x.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(x)
            NSLayoutConstraint.activate([
                iv.topAnchor.constraint(equalTo: cell.topAnchor),
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                iv.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                iv.bottomAnchor.constraint(equalTo: cell.bottomAnchor),
                cell.widthAnchor.constraint(equalToConstant: 44),
                cell.heightAnchor.constraint(equalToConstant: 44),
                x.topAnchor.constraint(equalTo: cell.topAnchor, constant: 1),
                x.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: 1),
                x.widthAnchor.constraint(equalToConstant: 14),
                x.heightAnchor.constraint(equalToConstant: 14),
            ])
            strip.addArrangedSubview(cell)
        }
        strip.translatesAutoresizingMaskIntoConstraints = false
        // Caption lives IN the strip row (v2.15): "🖼 Image attached" sits right
        // beside the thumbnails as part of the layout — it can never overlap the
        // transcript because the strip is a real row in the bottom zone.
        let caption = NSTextField(labelWithString: pendingImages.count == 1
            ? "🖼 1 image attached"
            : "🖼 \(pendingImages.count) images attached")
        caption.font = NSFont.systemFont(ofSize: 11)
        caption.textColor = subText
        caption.translatesAutoresizingMaskIntoConstraints = false
        strip.addArrangedSubview(caption)
        caption.centerYAnchor.constraint(equalTo: strip.centerYAnchor).isActive = true
        // Inside the bottom ZONE (layout row), not floating over the transcript.
        zone.insertArrangedSubview(strip, at: 0)
        strip.widthAnchor.constraint(lessThanOrEqualTo: zone.widthAnchor).isActive = true
        imageStrip = strip
        imageStripRow = strip
        animateRowIn(strip, duration: 0.24)   // v2.17: strip fades in beside the input
        // v2.16: the strip grows the bottom zone → the chat viewport shrinks
        // from the bottom; scrollToDate (now with a full layout pass first)
        // re-pins the transcript so the last lines move UP with the strip
        // instead of hiding behind it.
        scrollToDate()
    }

    @objc func removePendingImage(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let idx = pendingImages.firstIndex(of: id) else { return }
        pendingImages.remove(at: idx)
        rebuildImageStrip()
    }

    // MARK: Input growth

    func growInput() {
        inputText.layoutManager?.ensureLayout(for: inputText.textContainer!)
        let nlines = max(1, Int(ceil(inputText.layoutManager!.usedRect(for: inputText.textContainer!).height / 16.5)))
        let lines = min(8, nlines)
        let H = max(34, 16.5 * CGFloat(lines) + 12)
        scrollInputHeight?.constant = H
        // keep the text vertically centered inside the field
        inputText.textContainerInset = NSSize(width: 2, height: max(2, (H - 16.5 * CGFloat(lines)) / 2))
        // v2.16: a taller input also shrinks the chat viewport from the
        // bottom — keep the newest lines visible while typing.
        // v2.20: throttled to 10Hz — every keystroke was doing a FULL-tree
        // layout + scroll (scrollToDate lays out the whole window); typing a
        // long message visibly stuttered on the delta-echo path.
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastGrowScroll >= 0.1 {
            lastGrowScroll = now
            scrollToDate()
        }
    }
    private var lastGrowScroll: Double = 0   // v2.20: growInput scroll throttle
}

/// v2.21: sidebar row container — the chat button plus hover-revealed action
/// buttons (pin / rename / delete). Plain frame layout inside a fixed 174x24 row.
final class SessionRowView: NSView {
    let sessionID: String
    var actionButtons: [NSButton] = []
    var dotsButton: NSButton? = nil
    var onHover: ((Bool) -> Void)? = nil
    var forceShowActions = false
    private var dwellWork: DispatchWorkItem? = nil

    init(id: String, row: SessionRow, actions: [NSButton], dots: NSButton? = nil) {
        sessionID = id
        super.init(frame: NSRect(x: 0, y: 0, width: 174, height: 24))
        addSubview(row)
        actionButtons = actions
        for a in actions { addSubview(a) }
        dotsButton = dots
        if let d = dots { addSubview(d) }
        wantsLayer = true
        // v2.22: pin the row with Auto Layout and keep its WIDTH in a single
        // constraint we can shrink when icons appear — the title then truncates
        // with … instead of running underneath the icons. (The row had
        // translatesAutoresizingMaskIntoConstraints=false but no constraints at all.)
        row.leadingAnchor.constraint(equalTo: leadingAnchor).isActive = true
        row.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        row.heightAnchor.constraint(equalToConstant: 24).isActive = true
        rowWidthC = row.widthAnchor.constraint(equalTo: widthAnchor, constant: 0)
        rowWidthC!.isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    private var rowWidthC: NSLayoutConstraint? = nil
    /// v2.22: shrink the title area so text never sits under the icons.
    /// 0 = full width; -24 clears the ⋮ dots; -62 clears 📌 ✎ 🗑.
    private func setTitleInset(_ inset: CGFloat) {
        guard let c = rowWidthC else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.allowsImplicitAnimation = true
            c.animator().constant = -inset
        }, completionHandler: nil)
    }

    /// v2.22: show the ⋮ dots after the mouse has dwelled on this row for 3s.
    func startDwell() {
        cancelDwell()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let d = self.dotsButton, d.isHidden else { return }
            self.setDotsVisible(true)
        }
        dwellWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    func cancelDwell() {
        dwellWork?.cancel()
        dwellWork = nil
    }

    func setDotsVisible(_ visible: Bool) {
        dotsButton?.isHidden = !visible
        // v2.22: dots showing → title shrinks to clear them; hidden → full width
        setTitleInset(visible ? 24 : 0)
    }

    func setActionsVisible(_ visible: Bool) {
        for a in actionButtons { a.isHidden = !(visible || forceShowActions) }
        // actions shown ⇒ dots hidden (they occupy the same corner); title
        // shrinks further to clear all three icons
        if visible || forceShowActions {
            dotsButton?.isHidden = true
            setTitleInset(62)
        } else {
            setTitleInset(0)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for ta in trackingAreas { removeTrackingArea(ta) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow],
                                       owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }

}

/// Horizontal padding for borderless buttons. NSButton has no content insets.
final class PadCell: NSButtonCell {
    override func titleRect(forBounds rect: NSRect) -> NSRect {
        let inset = rect.insetBy(dx: 12, dy: 2)
        var title = super.titleRect(forBounds: inset)
        let width = attributedTitle.size().width
        title.origin.x = inset.midX - width / 2
        title.size.width = width
        return title
    }
}

/// Keeps wrapped text inside the bubble instead of letting it run into the rounded corners.
final class WrappingField: NSTextField {
    override func layout() {
        let width = bounds.width
        if width > 8, abs(preferredMaxLayoutWidth - width) > 0.5 {
            preferredMaxLayoutWidth = width
        }
        super.layout()
    }
}

final class SessionRow: NSButton {
    let info: SessionInfo
    private var selected = false
    private let selectedBg = NSColor(srgbRed: 0.88, green: 0.92, blue: 0.99, alpha: 1).cgColor
    private let hoverBg = NSColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1).cgColor
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override var intrinsicContentSize: NSSize {
        get { NSSize(width: 174, height: 26) }
        set {}
    }
    func applySelected(_ on: Bool) {
        selected = on
        layer?.backgroundColor = on ? selectedBg : NSColor.clear.cgColor
    }
    init(info: SessionInfo, target: AnyObject?, action: Selector) {
        self.info = info
        let title = info.title.count > 24 ? String(info.title.prefix(24)) + "…" : info.title
        super.init(frame: .zero)
        let attr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor(srgbRed: 0.18, green: 0.2, blue: 0.24, alpha: 1),
        ]
        self.attributedTitle = NSAttributedString(string: title, attributes: attr)
        self.isBordered = false
        self.target = target
        self.action = action
        self.wantsLayer = true
        self.layer!.cornerRadius = 7
        self.layer!.cornerCurve = .continuous
        self.translatesAutoresizingMaskIntoConstraints = false
        self.heightAnchor.constraint(equalToConstant: 26).isActive = true
        self.imagePosition = .noImage
        self.lineBreakMode = .byTruncatingTail
    }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseEntered(with event: NSEvent) {
        if !selected { layer?.backgroundColor = hoverBg }
    }
    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = selected ? selectedBg : NSColor.clear.cgColor
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for ta in trackingAreas { removeTrackingArea(ta) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self, userInfo: nil))
    }
    override func layout() {
        super.layout()
        layer!.cornerRadius = 7
        layer!.cornerCurve = .continuous
    }
}

// v2.21: rename editor — Enter saves, Esc cancels, blur saves.
extension AppDelegate: NSTextFieldDelegate {
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if renamingSessionId != nil {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                debugLog("rename: insertNewline via doCommandBy → save")
                endRename(save: true)
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                debugLog("rename: cancelOperation via doCommandBy → discard")
                endRename(save: false)
                return true
            }
        }
        return false
    }
    func controlTextDidEndEditing(_ obj: Notification) {
        // v2.22a: identity check — this fires for EVERY control in the window
        // whose editing ends (the chat input, the model popup, ...). Only the
        // rename field's own end-edit commits the rename; others were ending
        // it spuriously (notification from another control = instant save of
        // the unchanged title, editor closed before the user could type).
        guard renamingSessionId != nil, let f = renameField,
              (obj.object as? NSControl) === f else { return }
        debugLog("rename: controlTextDidEndEditing (own field) → save")
        endRename(save: true)
    }
}

extension AppDelegate: NSTextViewDelegate {
    func textDidChange(_ notification: Notification) {
        // v2.22a: the shared field editor sends this for EVERY control it
        // edits — including the rename field. Only the chat input grows.
        guard renamingSessionId == nil else { return }
        growInput()
    }
    func textView(_ view: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        // v2.22a CRITICAL: macOS uses ONE shared field editor for all text
        // fields, and its delegate is this same AppDelegate. Without the guard,
        // Enter pressed in the RENAME field landed here first: send() ran (a
        // silent no-op on an empty chat input) and `return true` consumed the
        // key — so the NSTextFieldDelegate path that calls endRename NEVER
        // ran. Enter did nothing, renamingSessionId stayed wedged set (which
        // blocks sidebar rebuilds AND all future renames), and Esc in the
        // rename field toggled the whole panel closed. Only the chat input
        // owns Enter=send / Esc=close; everything else falls through so the
        // control(_:textView:doCommandBy:) rename handler can see the keys.
        guard view === inputText, renamingSessionId == nil else { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let shift = NSApp.currentEvent.map { $0.modifierFlags.contains(.shift) } ?? false
            if !shift { send(); return true }
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) { toggle(); return true }
        return false
    }
}

extension NSEvent {
    var shiftDown: Bool { modifierFlags.contains(.shift) }
}

// MARK: - Bootstrap
// (moved to main.swift — top-level expressions are only allowed in main.swift
//  once the build has more than one source file)
