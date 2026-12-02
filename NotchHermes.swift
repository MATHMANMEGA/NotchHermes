import AppKit
import Carbon.HIToolbox
import SQLite3

// MARK: - Debug

@inline(__always) func debugLog(_ s: String) {
    let line = "\(Date()) \(s)\n"
    let path = "/tmp/notchhermes/debug.txt"
    if let fh = FileHandle(forWritingAtPath: path) { fh.seekToEndOfFile(); fh.write(line.data(using: .utf8)!); fh.closeFile() }
    else { try? line.write(toFile: path, atomically: true, encoding: .utf8) }
}

// MARK: - Keyable borderless window

final class InputTextView: NSTextView {
    var onMouseDown: (() -> Void)?
    var onImageDrop: ((String) -> Void)?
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

// MARK: - Manual move handles (drag the window by its border strips)

final class MoveHandle: NSView {
    override func mouseDown(with event: NSEvent) {
        (window as? KeyablePanel)?.beginMove(startMouse: NSEvent.mouseLocation)
    }
}

extension KeyablePanel {
    // Replaces the old edge-resize loop: same tracking pattern, but only translates
    // the frame (sides/corners MOVE the window; resizing is gone by design).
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
    let dbPath = NSHomeDirectory() + "/.hermes/state.db"
    let rows = DatabaseHelper.query(dbPath: dbPath,
        sql: "SELECT id, COALESCE(display_name,''), COALESCE(model,''), started_at FROM sessions WHERE COALESCE(source,'') NOT IN ('cron','subagent','kanban','tool') ORDER BY started_at DESC LIMIT 20",
        args: [])
    debugLog("loadSessions: \(rows.count) rows from \(dbPath)")
    return rows.compactMap { row in
        guard let id = row[0] as? String else { return nil }
        var title = row[1] as? String ?? ""
        if title.isEmpty {
            // fall back to the first user message as title
            let t = DatabaseHelper.query(dbPath: dbPath,
                sql: "SELECT content FROM messages WHERE session_id = ? AND role='user' ORDER BY rowid LIMIT 1",
                args: [id])
            title = (t.first?.first as? String) ?? id
        }
        if title.count > 26 { title = String(title.prefix(26)) + "…" }
        let ts = row[3] as? Double ?? 0
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        let when = ts > 0 ? fmt.string(from: Date(timeIntervalSince1970: ts)) : ""
        return SessionInfo(id: id, title: title, preview: "", lastActive: when)
    }
}

func loadMessages(sessionID: String) -> [(role: String, text: String)] {
    let dbPath = NSHomeDirectory() + "/.hermes/state.db"
    let db = DatabaseHelper.query(dbPath: dbPath,
        sql: "SELECT role, content FROM messages WHERE session_id = ? AND role IN ('user','assistant') AND COALESCE(display_kind,'') <> 'hidden' AND (active = 1 OR compacted = 1) ORDER BY rowid",
        args: [sessionID])
    return db.compactMap { row in
        guard let role = row[0] as? String, let text = row[1] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return (role, text)
    }
}

enum DatabaseHelper {
    static func query(dbPath: String, sql: String, args: [Any]) -> [[Any?]] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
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
    struct BackendInfo { let port: Int; let token: String }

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
            debugLog("gateway: connecting to 127.0.0.1:\(found.port)")
            let url = URL(string: "ws://127.0.0.1:\(found.port)/api/ws?token=\(found.token)")!
            let t = session.webSocketTask(with: url)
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
    var followBusy = false
    var lastAutoFollowAt = Date.distantPast
    var lastSessionsRefresh = Date.distantPast
    var sessionsRefreshPending = false
    var running = false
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
    var bar: NSStackView? = nil
    var bottomZone: NSStackView? = nil   // reserved strip+chip area above the input bar
    var pendingImages: [String] = []
    var imageStrip: NSStackView? = nil
    var imageStripRow: NSView? = nil
    var approvalCard: NSView? = nil
    var pendingApproval: [String: Any]? = nil
    var statusFlashText: String? = nil
    var statusFlashUntil = Date.distantPast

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
            contentRect: NSRect(x: 0, y: 0, width: panelW, height: panelH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.level = .floating
        w.backgroundColor = .clear
        // Moving: only via the border strips below — the background itself must
        // NOT drag, or text selection clicks anywhere in the panel would move it.
        w.hasShadow = true   // native macOS soft shadow around the rounded card
        w.appearance = NSAppearance(named: .aqua)
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.isOpaque = false   // allow true transparency outside the rounded card
        w.minSize = NSSize(width: 460, height: 500)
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

        // Clip: everything inside is clipped to the rounded card
        let clip = NSView()
        clip.wantsLayer = true
        clip.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(clip)
        self.clip = clip
        let cl = clip.layer!
        cl.cornerRadius = 18
        cl.cornerCurve = .continuous
        cl.masksToBounds = true
        cl.backgroundColor = NSColor.white.cgColor
        cl.borderWidth = 1
        cl.borderColor = NSColor.black.cgColor
        NSLayoutConstraint.activate([
            clip.topAnchor.constraint(equalTo: root.topAnchor),
            clip.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            clip.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            clip.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        ])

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
                handle.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                handle.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                handle.widthAnchor.constraint(equalToConstant: strip),
                handle.heightAnchor.constraint(equalTo: root.heightAnchor),
            ])
        }
        // Right strip: x W-strip..W
        do {
            let handle = MoveHandle()
            handle.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(handle)
            NSLayoutConstraint.activate([
                handle.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                handle.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                handle.widthAnchor.constraint(equalToConstant: strip),
                handle.heightAnchor.constraint(equalTo: root.heightAnchor),
            ])
        }
        // Top strip: pin TOP to root's top (bottomAnchor+strip would land 10pt
        // above the BOTTOM edge in bottom-left-origin window coords)
        do {
            let handle = MoveHandle()
            handle.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(handle)
            NSLayoutConstraint.activate([
                handle.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                handle.topAnchor.constraint(equalTo: root.topAnchor),
                handle.widthAnchor.constraint(equalTo: root.widthAnchor),
                handle.heightAnchor.constraint(equalToConstant: strip),
            ])
        }
        // Bottom strip: y 0..strip
        do {
            let handle = MoveHandle()
            handle.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(handle)
            NSLayoutConstraint.activate([
                handle.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                handle.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                handle.widthAnchor.constraint(equalTo: root.widthAnchor),
                handle.heightAnchor.constraint(equalToConstant: strip),
            ])
        }

        // Sidebar
        let sidebar = NSView()
        sidebar.wantsLayer = true
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        clip.addSubview(sidebar)
        let sl = sidebar.layer!
        sl.backgroundColor = NSColor(srgbRed: 0.965, green: 0.97, blue: 0.985, alpha: 1).cgColor
        let sidebarW: CGFloat = 190

        // Sidebar header
        let logo = NSTextField(labelWithString: "⌬ Hermes")
        logo.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        logo.textColor = blue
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
        tv.string = ""
        tv.frame = NSRect(x: 0, y: 0, width: 280, height: 50)
        scrollInput.documentView = tv
        field.addSubview(scrollInput)
        scrollInput.topAnchor.constraint(equalTo: field.topAnchor).isActive = true
        scrollInput.leadingAnchor.constraint(equalTo: field.leadingAnchor).isActive = true
        scrollInput.trailingAnchor.constraint(equalTo: field.trailingAnchor).isActive = true
        scrollInput.bottomAnchor.constraint(equalTo: field.bottomAnchor).isActive = true
        inputText = tv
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
            head.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 20),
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

        let logo = NSTextField(labelWithString: "⌬")
        logo.font = NSFont.systemFont(ofSize: 44, weight: .light)
        logo.textColor = blue.withAlphaComponent(0.85)
        logo.alignment = .center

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
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.allowsImplicitAnimation = true
            wConstraint.animator().constant = sidebarHidden ? 0 : 190
            sb.isHidden = sidebarHidden
        }
        sidebarToggle?.contentTintColor = sidebarHidden ? self.blue : self.subText
    }

    func persistSize() {
        if let w = window {
            panelSize = w.frame.size
            UserDefaults.standard.set("\(Int(panelSize.width))x\(Int(panelSize.height))", forKey: "panelSize2")
            updateShadowPath()
        }
    }

    func updateShadowPath() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let shape = outlineLayer as? CAShapeLayer {
            shape.path = CGPath(roundedRect: CGRect(x: 0.5, y: 0.5, width: panelSize.width - 1, height: panelSize.height - 1),
                                cornerWidth: 18, cornerHeight: 18, transform: nil)
        }
        cardFillLayer?.frame = CGRect(x: 1, y: 1, width: panelSize.width - 2, height: panelSize.height - 2)
        CATransaction.commit()
    }

    /// Rebuild the sidebar from whatever the freshest session list is (RPC when connected, SQLite otherwise).
    func refreshSessions() {
        if gw.connected {
            gw.request("session.list", ["limit": 20]) { [weak self] frame in
                guard let self else { return }
                if let res = frame?["result"] as? [String: Any],
                   let rows = res["sessions"] as? [[String: Any]] {
                    let fmt = DateFormatter()
                    fmt.dateFormat = "HH:mm"
                    self.sessions = rows.compactMap { row in
                        guard let id = row["id"] as? String, !id.isEmpty else { return nil }
                        var title = row["title"] as? String ?? ""
                        if title.isEmpty {
                            let pv = row["preview"] as? String ?? ""
                            title = pv.isEmpty ? "Untitled" : String(pv.prefix(24)) + "…"
                        }
                        if title.count > 26 { title = String(title.prefix(26)) + "…" }
                        let ts = row["started_at"] as? Double ?? 0
                        return SessionInfo(id: id, title: title, preview: row["preview"] as? String ?? "",
                                           lastActive: ts > 0 ? fmt.string(from: Date(timeIntervalSince1970: ts)) : "")
                    }
                    self.rebuildSidebar(sqliteSessions: nil)
                    self.autoFollowIfNeeded(rows)
                } else {
                    self.refreshSessionsSQLite()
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
            let row = SessionRow(info: s, target: self, action: #selector(sessionPicked(_:)))
            sessionList.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: sessionList.widthAnchor).isActive = true
        }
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
        removeStreamingBubble()
        if gw.connected {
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
        removeStreamingBubble()
        renderTranscript([])
        window?.makeFirstResponder(inputText)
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
            rerenderTranscript()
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
            lastToolName = nil
            waitingForInput = false
            removeStreamingBubble()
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
            waitingForApproval = true
            showApprovalCard(payload)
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
            // If an approval card is up but was answered elsewhere (Hermes app),
            // no event fires — poll the pending queue and dismiss when it drains.
            if self.waitingForApproval {
                self.gw.request("approval.pending", ["session_id": sid]) { [weak self] frame in
                    guard let self, self.waitingForApproval else { return }
                    let list = (frame?["result"] as? [String: Any])?["approvals"] as? [[String: Any]]
                    if let list, list.isEmpty {
                        debugLog("poll: approval queue drained (answered elsewhere); dismissing card")
                        self.pendingApproval = nil
                        self.waitingForApproval = false
                        self.removeApprovalCard()
                        self.updateStatusRow()
                    } else if let list, let next = list.first {
                        self.showApprovalCard(next)   // queue moved on to the next request
                    }
                }
            }
            if let row = rows.first(where: { $0["id"] as? String == sid }) {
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
                self.running = false
                self.updateStatusRow()
                self.refreshSessions()
            }
        }
    }

    // MARK: Session attach / create

    func resumeStored(_ stored: String, onDone: (() -> Void)? = nil) {
        guard !followBusy else {
            // wait for the in-flight attach, then retry once
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.resumeStored(stored, onDone: onDone)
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
                self.currentStoredId = (res["resumed"] as? String) ?? stored
                let st = res["status"] as? String ?? ""
                self.running = (res["running"] as? Bool) ?? (st == "working" || st == "waiting")
                if let ap = res["pending_approval"] as? [String: Any] {
                    self.waitingForApproval = true
                    self.showApprovalCard(ap)
                } else {
                    self.waitingForApproval = false
                }
                debugLog("resume: \(stored) → sid \(sid), status \(st), running \(self.running)")
                self.rerenderTranscript()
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
        var params: [String: Any] = ["source": "desktop", "cwd": NSHomeDirectory()]
        if let m = selectedModel { params["model"] = m }
        gw.request("session.create", params) { [weak self] frame in
            guard let self else { return }
            if let res = frame?["result"] as? [String: Any], let sid = res["session_id"] as? String {
                self.runtimeSid = sid
                self.currentStoredId = "__new__"
                self.newDraft = false
                self.justCreated = true
                debugLog("create: new session sid \(sid)")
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
                gw.request("session.interrupt", ["session_id": sid])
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
        addBubble(raw, role: "user", imagePaths: images)
        lastSentOptimistic = prose.isEmpty ? "(image)" : prose
        running = true
        lastToolName = nil
        inflightText = ""
        deltaCount = 0
        updateStatusRow()
        let text = prose.isEmpty ? "Describe the attached image." : prose
        ensureRuntime { [weak self] in
            guard let self, let sid = self.runtimeSid else { return }
            let submit: () -> Void = { [weak self] in
                guard let self else { return }
                self.justCreated = false
                self.gw.request("prompt.submit", ["session_id": sid, "text": text, "queued": true]) { [weak self] frame in
                    guard let self else { return }
                    if let err = frame?["error"] as? [String: Any] {
                        debugLog("submit error: \(err)")
                        self.addBubble("⚠️ \(err["message"] ?? "send failed")", role: "assistant", muted: true)
                        self.running = false
                        self.updateStatusRow()
                    }
                    // success: message.start / message.delta events drive the rest
                }
            }
            // Attach every image, then submit once the last one lands.
            func attachNext(_ idx: Int) {
                guard idx < images.count else { submit(); return }
                self.gw.request("image.attach", ["session_id": sid, "path": images[idx]]) { _ in attachNext(idx + 1) }
            }
            attachNext(0)
        }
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
        removeStreamingBubble()
        let stored = currentStoredId
        if let stored = stored, stored != "__new__" {
            var msgs = loadMessages(sessionID: stored)
            // While a turn is running, the just-sent user row may not be committed
            // to the DB yet — keep showing it optimistically so it never vanishes.
            if running, let last = lastSentOptimistic, !last.isEmpty,
               !(msgs.last?.role == "user" && msgs.last?.text == last) {
                // dedupe: drop an earlier duplicate of the same optimistic text
                msgs.removeAll { $0.role == "user" && $0.text == last }
                msgs.append((role: "user", text: last))
            }
            renderTranscript(msgs)
            lastSentOptimistic = nil
        } else if newDraft {
            renderTranscript([])
        } else {
            // created but not yet listed in the DB: keep what we know optimistically
            var msgs: [(role: String, text: String)] = []
            if let last = lastSentOptimistic { msgs.append((role: "user", text: last)) }
            renderTranscript(msgs)
        }
        refreshingTranscript = false
        if running && !inflightText.isEmpty {
            updateStreamingBubble()
        }
    }

    var lastSentOptimistic: String? = nil

    func renderTranscript(_ msgs: [(role: String, text: String)]) {
        userScrolledUp = false   // fresh render: resume auto scroll-to-bottom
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
            for m in msgs.suffix(150) {
                addBubble(m.text, role: m.role)
            }
        }
        if waitingForApproval, let p = pendingApproval {
            showApprovalCard(p)
        }
        updateStatusRow()
        scrollToDate()
    }

    // MARK: Bubbles

    func renderMessage(_ raw: String, font: NSFont, color: NSColor) -> NSAttributedString {
        var s = raw
        let math: [(String, String)] = [
            ("\\sqrt", "√"), ("\\times", "×"), ("\\div", "÷"), ("\\pm", "±"),
            ("\\cdot", "·"), ("\\infty", "∞"), ("\\pi", "π"), ("\\alpha", "α"),
            ("\\beta", "β"), ("\\theta", "θ"), ("\\Delta", "Δ"), ("\\neq", "≠"),
            ("\\approx", "≈"), ("\\leq", "≤"), ("\\geq", "≥"), ("\\sum", "∑"),
            ("\\int", "∫"), ("\\rightarrow", "→"), ("\\to", "→"),
            ("^{2}", "²"), ("^{3}", "³"), ("^2", "²"), ("^3", "³"),
            ("_{2}", "₂"), ("_{3}", "₃"),
        ]
        for (tex, uni) in math { s = s.replacingOccurrences(of: tex, with: uni) }
        s = s.replacingOccurrences(of: "\\{", with: "{").replacingOccurrences(of: "\\}", with: "}")
        s = s.replacingOccurrences(of: "$", with: "")
        do {
            let md = try NSAttributedString(markdown: s,
                                            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace),
                                            baseURL: nil)
            let out = NSMutableAttributedString(attributedString: md)
            let mono = NSFont.monospacedSystemFont(ofSize: font.pointSize - 0.5, weight: .regular)
            let codeBg = NSColor.black.withAlphaComponent(0.07)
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

    func addBubble(_ text: String, role: String, muted: Bool = false, imagePaths extraImages: [String] = []) {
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
            l.borderColor = blue.withAlphaComponent(0.45).cgColor
        } else {
            l.backgroundColor = bubbleGray.cgColor
            l.borderWidth = 1
            l.borderColor = NSColor.black.withAlphaComponent(0.55).cgColor
        }

        var tf: NSView?
        if hasText {
            let t: NSView
            t = SelectableTextView(attributed: renderMessage(displayText, font: baseFont, color: textColor))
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
            bubble.widthAnchor.constraint(equalToConstant: 334).isActive = true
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
        bubble.widthAnchor.constraint(lessThanOrEqualToConstant: 360).isActive = true
        scrollToDate()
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
    }

    func removeStreamingBubble() {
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
            bubble.widthAnchor.constraint(lessThanOrEqualToConstant: 360).isActive = true
            streamingWrap = wrap
            streamingField = t
        }
        // re-render the accumulated stream; throttle markdown re-parsing on very long streams
        let heavy = inflightText.count > 2000 && (deltaCount % 8) != 0
        if !heavy {
            let txt = inflightText.isEmpty ? "…" : inflightText
            streamingField?.updateText(renderMessage(txt, font: NSFont.systemFont(ofSize: 12.5), color: ink))
            scrollToDate()
        }
    }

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
            w.removeFromSuperview()
        }
        typingBubbleWrap = nil
        typingDots = nil
    }

    // MARK: text pill (tools / approvals / flashes)

    func showTextPill(_ t: String) {
        if statusOverlay == nil {
            buildStatusOverlay()
        }
        statusLabel?.stringValue = t
        if let ov = statusOverlay, ov.isHidden {
            ov.isHidden = false
            ov.alphaValue = 0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                ov.animator().alphaValue = 1
            }
        }
    }

    func hideTextPill() {
        if let ov = statusOverlay, !ov.isHidden {
            ov.isHidden = true
            ov.alphaValue = 1
        }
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
    }

    // MARK: Permission card

    func removeApprovalCard() {
        if let c = approvalCard {
            stack.removeArrangedSubview(c)
            c.removeFromSuperview()
        }
        approvalCard = nil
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
            let cmdLabel = NSTextField(wrappingLabelWithString: cmd)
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

        // Buttons from the offered choices
        let choices = (p["choices"] as? [String]) ?? ["once", "session", "always", "deny"]
        let titles = ["once": "Allow", "session": "Allow this session", "always": "Always allow", "deny": "Deny"]
        let btns: [NSButton] = ["once", "session", "always", "deny"].compactMap { (choice: String) -> NSButton? in
            guard choices.contains(choice), let t = titles[choice] else { return nil }
            let b = NSButton(title: t, target: self, action: #selector(approveClicked(_:)))
            b.bezelStyle = choice == "deny" ? .rounded : .push
            b.font = NSFont.systemFont(ofSize: 11, weight: choice == "deny" ? .regular : .medium)
            b.identifier = NSUserInterfaceItemIdentifier(choice)
            b.translatesAutoresizingMaskIntoConstraints = false
            return b
        }
        if !btns.isEmpty {
            let row = NSStackView(views: btns)
            row.orientation = .horizontal
            row.spacing = 8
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
        scrollToDate()
        debugLog("approval card shown: \(p["request_id"] ?? "?")")
    }

    @objc func approveClicked(_ sender: NSButton) {
        guard let p = pendingApproval,
              let rid = p["request_id"] as? String,
              let choice = sender.identifier?.rawValue else { return }
        debugLog("approval respond: \(choice) for \(rid)")
        // disable further clicks on this card
        if let card = approvalCard {
            for v in card.subviews {
                for sv in (v as? NSStackView)?.views ?? [] {
                    (sv as? NSButton)?.isEnabled = false
                }
            }
        }
        respondApproval(rid: rid, choice: choice, retriesLeft: 1)
    }

    /// Send approval.respond and verify the backend actually resolved it.
    /// A nil frame (socket down) or an error frame (stale runtime sid — the backend
    /// detaches sessions on every WS drop, and our socket drops every few minutes)
    /// is NOT success: the agent thread is still blocked and the Hermes app still
    /// shows the prompt. Re-attach to the stored session for a fresh runtime sid
    /// and retry once before giving up — the backend can also resolve by request_id
    /// across live sessions.
    func respondApproval(rid: String, choice: String, retriesLeft: Int) {
        let sid = runtimeSid ?? ""
        debugLog("approval respond send: choice=\(choice) rid=\(rid) sid=\(sid) retriesLeft=\(retriesLeft)")
        gw.request("approval.respond", ["session_id": sid, "request_id": rid, "choice": choice]) { [weak self] frame in
            guard let self else { return }
            let resolved = (frame?["result"] as? [String: Any])?["resolved"] as? Int ?? 0
            if resolved > 0 {
                debugLog("approval respond OK: \(choice) for \(rid) (resolved \(resolved))")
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
            debugLog("approval respond FAILED for \(rid): \(errDesc)")
            if retriesLeft > 0, let stored = self.currentStoredId, stored != "__new__" {
                // Stale sid: re-attach to the stored session, then retry once.
                self.resumeStored(stored) { [weak self] in
                    self?.respondApproval(rid: rid, choice: choice, retriesLeft: retriesLeft - 1)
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

    // MARK: Scrolling

    @objc func jumpToBottom() {
        userScrolledUp = false
        suppressScrollTracking = true   // ignore the programmatic scroll-back we're about to cause
        scrollToDate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.suppressScrollTracking = false
            self?.updateScrollButton()
        }
    }

    /// Show the floating ↓ pill when the transcript is scrolled up away from the bottom.
    /// Guarded by an explicit flag, not `isHidden` — `isHidden` only flips in the animation's
    /// completion handler, so checking it left the pill stuck when several updates raced.
    /// Suppress the auto scroll-to-bottom while the user is reading up: only the ↓ pill jumps back.
    var suppressScrollTracking = false

    func updateScrollButton() {
        guard let btn = scrollBottomButton else { return }
        guard !suppressScrollTracking else { return }
        stack.layoutSubtreeIfNeeded()
        let contentH = scroll.contentView.frame.height
        let cur = scroll.contentView.bounds.origin.y
        let maxOff = max(0, stack.frame.height - contentH + 12)
        let atBottom = maxOff - cur < 40
        let shouldShow = !atBottom
        if btn.isHidden == shouldShow {
            btn.isHidden = !shouldShow
            btn.alphaValue = shouldShow ? 1 : 0
        }
    }


    /// Auto-scroll helper: used when new content arrives. Honors `userScrolledUp`
    /// (reading up the transcript during streaming → stay put, pill stays visible).
    func scrollToDate() {
        DispatchQueue.main.async {
            guard !self.userScrolledUp else { return }
            self.stack.layoutSubtreeIfNeeded()
            let contentH = self.scroll.contentView.frame.height
            self.scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, self.stack.frame.height - contentH + 12)))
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
        let x = visible.midX - panelW / 2
        let y = visible.maxY - panelH
        return NSRect(x: x, y: y, width: panelW, height: panelH)
    }

    @objc func toggle() {
        guard let w = window, !isAnimating else { return }
        if panelVisible { closePanel() } else { openPanel() }
    }

    func openPanel() {
        guard let w = window else { return }
        isAnimating = true
        let final = notchFrame()
        scheduleSessionsRefresh()
        // Pure fade-in (no frame animation): animating the frame of a clear,
        // shadowed, borderless window makes the shadow path recomputation lag
        // the frame mid-flight, which showed up as a right-edge flash/clipping
        // artifact. Placing the window at its final rect and fading alpha only
        // removes that entire class of artifact.
        w.setFrame(final, display: false)
        w.alphaValue = 0
        w.makeKeyAndOrderFront(nil)   // .nonactivatingPanel: the panel becomes KEY
        // (typing/⌘V reach it) WITHOUT activating the app — the previously-used
        // app stays frontmost, keeps its menu bar and Dock icon, zero focus steal.
        // If AppKit expanded the window (autolayout overflow at key time), snap back.
        if w.frame.size != final.size {
            debugLog("openPanel: size drifted \(w.frame.size), resetting to \(final.size)")
            w.setFrame(final, display: true)
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            w.animator().alphaValue = 1
        }, completionHandler: {
            self.isAnimating = false
            self.panelVisible = true
            w.makeFirstResponder(self.inputText)
            // v2.13 probe: while the panel is open the app must NOT be active
            // (menu bar + Dock belong to the previously-used app) yet the panel
            // must be the key window (keyboard focus for typing + ⌘V).
            let kwName = NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "none"
            let fm = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
            debugLog("v2.13 openPanel done: appActive=\(NSApp.isActive) keyWindow=\(kwName) frontmost=\(fm)")
            // make sure we're attached so the freshest transcript renders
            if self.runtimeSid == nil && self.pickedStoredId != nil {
                self.resumeStored(self.pickedStoredId!)
            }
        })
    }

    func closePanel() {
        guard let w = window else { return }
        isAnimating = true
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            w.animator().alphaValue = 0
        }, completionHandler: {
            w.orderOut(nil)
            w.alphaValue = 1
            self.isAnimating = false
            self.panelVisible = false
            debugLog("v2.13 closePanel done (app stays .accessory forever)")
        })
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
        imageStripRow?.removeFromSuperview()
        imageStripRow = nil
        imageStrip = nil
        guard !pendingImages.isEmpty, let zone = bottomZone else { return }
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
    }
}

final class SessionRow: NSButton {
    let info: SessionInfo
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override var intrinsicContentSize: NSSize {
        get { NSSize(width: 174, height: 24) }
        set {}
    }
    init(info: SessionInfo, target: AnyObject?, action: Selector) {
        self.info = info
        let title = info.title.count > 24 ? String(info.title.prefix(24)) + "…" : info.title
        super.init(frame: .zero)
        let attr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5),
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
        self.heightAnchor.constraint(equalToConstant: 24).isActive = true
        self.imagePosition = .noImage
        self.lineBreakMode = .byTruncatingTail
    }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseEntered(with event: NSEvent) { layer!.backgroundColor = NSColor(srgbRed: 0.92, green: 0.93, blue: 0.96, alpha: 1).cgColor }
    override func mouseExited(with event: NSEvent) { layer!.backgroundColor = NSColor.clear.cgColor }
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

extension AppDelegate: NSTextViewDelegate {
    func textDidChange(_ notification: Notification) {
        growInput()
    }
    func textView(_ view: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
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
