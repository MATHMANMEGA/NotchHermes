import AppKit
import Carbon.HIToolbox
import SQLite3

// MARK: - Keyable borderless window

final class InputTextView: NSTextView {
    var onMouseDown: (() -> Void)?
    var onImageDrop: ((String) -> Void)?
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        onMouseDown?()   // fired the instant the field is clicked, before typing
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

final class KeyableWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - Manual resize handles (borderless window can't use .resizable without square-corner artifacts)

final class ResizeHandle: NSView {
    enum Edge { case left, right, bottom, bottomLeft, bottomRight }
    let edge: Edge
    init(edge: Edge) { self.edge = edge; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseDown(with event: NSEvent) {
        (window as? KeyableWindow)?.beginResize(edge, startMouse: NSEvent.mouseLocation)
    }
    override func resetCursorRects() {
        switch edge {
        case .left, .right: addCursorRect(bounds, cursor: .resizeLeftRight)
        case .bottom: addCursorRect(bounds, cursor: .resizeUpDown)
        case .bottomLeft, .bottomRight: addCursorRect(bounds, cursor: .resizeLeftRight)
        }
    }
}

extension KeyableWindow {
    func beginResize(_ edge: ResizeHandle.Edge, startMouse: NSPoint) {
        let startFrame = frame
        var last = startFrame
        var tracking = true
        while tracking {
            guard let e = NSApp.currentEvent, e.type == .leftMouseDragged || e.type == .leftMouseUp else { break }
            if e.type == .leftMouseUp { tracking = false }
            let now = NSEvent.mouseLocation
            var f = startFrame
            let minW: CGFloat = 460, minH: CGFloat = 500
            let dx = now.x - startMouse.x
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
            if f != last { setFrame(f, display: true); last = f }
            if !tracking {
                DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.persistSize() }
            }
            if tracking { usleep(8000) }
        }
    }
}

// MARK: - Data helpers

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
        sql: "SELECT id, COALESCE(display_name,''), COALESCE(model,''), started_at FROM sessions ORDER BY started_at DESC LIMIT 20",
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
        sql: "SELECT role, content FROM messages WHERE session_id = ? AND role IN ('user','assistant') ORDER BY rowid",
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

func runCLI(_ q: String, session: String?, model: String?, image: String? = nil) -> (String, Int32) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/Users/simonjouanique/.hermes/hermes-agent/venv/bin/hermes")
    p.arguments = ["chat", "-q", q]
    if let s = session { p.arguments! += ["--resume", s] }
    if let img = image { p.arguments! += ["--image", img] }
    if let m = model, m != "Default" { p.arguments! += ["-m", m] }
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return ("Could not launch hermes CLI: \(error.localizedDescription)", 1) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    var s = String(data: data, encoding: .utf8) ?? "(no output)"
    if let r = try? NSRegularExpression(pattern: "\u{1B}\\[[0-9;]*m") {
        s = r.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
    }
    if let boxStart = s.range(of: "╭─") {
        let core = String(s[boxStart.lowerBound...])
        var answer: [String] = []
        for line in core.components(separatedBy: "\n").dropFirst() {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("╰") { break }
            if t.hasPrefix("─") { continue }
            answer.append(t)
        }
        s = answer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    // Strip reasoning / progress noise: "preparing <tool>" lines, inline "desc  cmd  timing" rows
    // and anything else that is not part of the final answer inside the ╭─╮ box.
    var cleaned: [String] = []
    for raw in s.components(separatedBy: "\n") {
        var t = raw.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { continue }
        // spinner/progress glyphs (⏳, ⚙, ▐ etc.) + "preparing …"
        if let first = t.first, "⏳⚙◐◓◑◒▖▗▘▝▙▟▛▜⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏✳✢⚯".contains(first) {
            continue
        }
        if t.hasPrefix("preparing ") { continue }
        // inline tool rows: "$ echo hi 0.2s" — a $ command line with a trailing bare timing
        if t.hasPrefix("$") || t.hasPrefix("▸ $") || t.hasPrefix("• $") { continue }
        cleaned.append(t)
    }
    s = cleaned.joined(separator: "\n")
    return (s, p.terminationStatus)
}

// MARK: - App

@inline(__always) func debugLog(_ s: String) {
    let line = "\(Date()) \(s)\n"
    let path = "/tmp/notchhermes/debug.txt"
    if let fh = FileHandle(forWritingAtPath: path) { fh.seekToEndOfFile(); fh.write(line.data(using: .utf8)!); fh.closeFile() }
    else { try? line.write(toFile: path, atomically: true, encoding: .utf8) }
}

final class CatcherView: NSView {
    override func mouseDown(with event: NSEvent) {
        NSLog("[catcher] mouseDown")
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
    var window: KeyableWindow?
    var notchWindow: NotchCatcher?
    var panelVisible = false
    var isAnimating = false

    var scroll = NSScrollView()
    var stack = NSStackView()
    var inputText = InputTextView()
    var placeholder = NSTextField()
    var scrollInputHeight: NSLayoutConstraint?
    var sessionList = NSStackView()
    var scrollSessions = NSScrollView()
    var modelPopup = NSPopUpButton()
    var busy = false
    var currentSession: String? = nil
    var sessions: [SessionInfo] = []
    var sidebarView: NSView?
    var sidebarWidth: NSLayoutConstraint?
    var sidebarToggle: NSButton?
    var sidebarHidden = false
    var panelSize = NSSize(width: 580, height: 660)
    var outlineLayer: CALayer?
    var cardFillLayer: CALayer?

    // Palette — Hermes white/blue
    let blue = NSColor(srgbRed: 0.10, green: 0.35, blue: 0.95, alpha: 1)
    let blueLight = NSColor(srgbRed: 0.925, green: 0.945, blue: 1.0, alpha: 1)
    let ink = NSColor(srgbRed: 0.12, green: 0.13, blue: 0.16, alpha: 1)
    let subText = NSColor(srgbRed: 0.42, green: 0.45, blue: 0.50, alpha: 1)
    let hairline = NSColor(srgbRed: 0.88, green: 0.89, blue: 0.92, alpha: 1)
    let fieldBg = NSColor(srgbRed: 0.955, green: 0.96, blue: 0.975, alpha: 1)
    let bubbleGray = NSColor(srgbRed: 0.945, green: 0.95, blue: 0.965, alpha: 1)

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem.button?.title = "▲"
        statusItem.button?.font = NSFont.systemFont(ofSize: 11)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(toggle)
        statusItem.menu = nil
        NSApp.setActivationPolicy(.accessory)
        DispatchQueue.main.async { [weak self] in
            self?.buildWindow()
            self?.registerHotkey()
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
        let w = KeyableWindow(
            contentRect: NSRect(x: 0, y: 0, width: panelW, height: panelH),
            styleMask: [.borderless],
            backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.level = .floating
        w.backgroundColor = .clear
        w.isMovableByWindowBackground = true
        w.hasShadow = false
        w.appearance = NSAppearance(named: .aqua)
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.isOpaque = false   // allow true transparency outside the rounded card
        w.minSize = NSSize(width: 460, height: 500)
        w.delegate = self

        // Root: drop-shadow carrier (NOT masked) — transparent background
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor
        w.contentView = root
        root.translatesAutoresizingMaskIntoConstraints = true   // track window frame for resize
        let rl = root.layer!
        rl.backgroundColor = NSColor.clear.cgColor

        // Outline: drawn directly on the clip card layer as a 1pt black border.
        // CALayer strokes borderWidth uniformly along rounded corners, and being ON the
        // visible card layer it can't be hidden by other layers (the previous sublayer
        // approach sat under the opaque card and vanished).
        outlineLayer = nil
        cardFillLayer = nil

        // Clip: everything inside is clipped to the rounded card
        let clip = NSView()
        clip.wantsLayer = true
        clip.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(clip)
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

        // Invisible resize handles along the edges (1px border won't give us resize)
        for (edge, w, h, x, y) in [
            (ResizeHandle.Edge.left, 6.0, 9999.0, 0.0, 0.0),
            (ResizeHandle.Edge.right, 6.0, 9999.0, -6.0, 0.0),
            (ResizeHandle.Edge.bottom, 9999.0, 6.0, 0.0, 0.0),
            (ResizeHandle.Edge.bottomLeft, 22.0, 22.0, 0.0, 0.0),
            (ResizeHandle.Edge.bottomRight, 22.0, 22.0, -22.0, 0.0),
        ] as [(ResizeHandle.Edge, CGFloat, CGFloat, CGFloat, CGFloat)] {
            let handle = ResizeHandle(edge: edge)
            handle.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(handle)
            NSLayoutConstraint.activate([
                handle.widthAnchor.constraint(equalToConstant: w),
                handle.heightAnchor.constraint(equalToConstant: h),
                handle.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: x),
                handle.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: y),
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
        stack = NSStackView()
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

        // Input bar: rounded field container with a multiline text view
        let send = NSButton(title: "↑", target: self, action: #selector(sendClicked))
        send.isBordered = false
        send.font = NSFont.systemFont(ofSize: 15, weight: .bold)
        send.contentTintColor = .white
        send.wantsLayer = true
        send.layer!.backgroundColor = blue.cgColor
        send.layer!.cornerRadius = 14
        send.layer!.cornerCurve = .continuous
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
        tv.onMouseDown = { [weak self] in self?.placeholder.isHidden = true }
        // dropped image file → insert a MEDIA: token the send path understands
        tv.onImageDrop = { [weak self] path in
            guard let self else { return }
            var s = self.inputText.string
            if !s.isEmpty && !s.hasSuffix(" ") { s += " " }
            s += "MEDIA:\(path) "
            self.inputText.string = s
            self.placeholder.isHidden = true
            self.growInput()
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
        tv.autoresizingMask = [.width, .height]   // track scroll-view size BOTH ways: never left at 0×0
        tv.textContainer?.widthTracksTextView = true
        tv.textContainerInset = NSSize(width: 2, height: 6)
        tv.delegate = self
        tv.string = ""
        tv.frame = NSRect(x: 0, y: 0, width: 280, height: 50)   // sane starting frame; autoresize keeps it in sync
        scrollInput.documentView = tv
        let ph = NSTextField(labelWithString: "What are we building?")
        ph.font = NSFont.systemFont(ofSize: 13)
        ph.textColor = NSColor.placeholderTextColor
        ph.isEditable = false
        ph.isSelectable = false
        ph.translatesAutoresizingMaskIntoConstraints = false
        field.addSubview(ph)
        field.addSubview(scrollInput)   // text view on top: label behind is only a placeholder
        scrollInput.topAnchor.constraint(equalTo: field.topAnchor, constant: 2).isActive = true
        scrollInput.leadingAnchor.constraint(equalTo: field.leadingAnchor, constant: 10).isActive = true
        scrollInput.trailingAnchor.constraint(equalTo: field.trailingAnchor, constant: -10).isActive = true
        scrollInput.bottomAnchor.constraint(equalTo: field.bottomAnchor, constant: -2).isActive = true
        ph.topAnchor.constraint(equalTo: field.topAnchor, constant: 9).isActive = true
        ph.leadingAnchor.constraint(equalTo: field.leadingAnchor, constant: 13).isActive = true
        inputText = tv
        placeholder = ph
        scrollInputHeight = scrollInput.heightAnchor.constraint(equalToConstant: 54)
        scrollInputHeight!.isActive = true

        let bar = NSStackView(views: [field, send])
        bar.spacing = 8
        bar.translatesAutoresizingMaskIntoConstraints = false
        clip.addSubview(bar)
        field.widthAnchor.constraint(equalTo: bar.widthAnchor, constant: -50).isActive = true
        send.widthAnchor.constraint(equalToConstant: 42).isActive = true
        send.heightAnchor.constraint(equalToConstant: 42).isActive = true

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
            sep2.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -10),

            bar.bottomAnchor.constraint(equalTo: clip.bottomAnchor, constant: -14),
            bar.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 16),
            bar.trailingAnchor.constraint(equalTo: clip.trailingAnchor, constant: -16),
        ])

        w.initialFirstResponder = inputText
        window = w
        refreshSessions()
        showEmptyPlaceholder()
        buildNotchCatcher()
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
        // insert as first (only) item of the chat stack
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
        // Notch geometry: centered on screen top, roughly 185x32 pt (13" MacBook Pro/Air)
        let f = screen.frame
        let notchW: CGFloat = 200, notchH: CGFloat = 34
        let notchRect = NSRect(x: f.midX - notchW/2, y: f.maxY - notchH, width: notchW, height: notchH)
        let nw = NotchCatcher(
            contentRect: notchRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        nw.isReleasedWhenClosed = false
        nw.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))  // above menu bar, below screen saver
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

    func refreshSessions() {
        for v in sessionList.arrangedSubviews { sessionList.removeArrangedSubview(v); v.removeFromSuperview() }
        sessions = loadSessions()
        debugLog("refreshSessions: \(sessions.count) sessions, list frame=\(sessionList.frame) scrollFrame=\(scrollSessions.frame)")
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

    @objc func sessionPicked(_ sender: SessionRow) {
        currentSession = sender.info.id
        for v in stack.arrangedSubviews { stack.removeArrangedSubview(v); v.removeFromSuperview() }
        emptyPlaceholder = nil
        let msgs = loadMessages(sessionID: sender.info.id)
        if msgs.isEmpty {
            showEmptyPlaceholder()   // empty stored chat → show logo instead of text
        }
        for m in msgs { addBubble(m.text, role: m.role) }
        scrollToDate()
        window?.makeFirstResponder(inputText)
    }

    @objc func newSession() {
        currentSession = nil
        for v in stack.arrangedSubviews { stack.removeArrangedSubview(v); v.removeFromSuperview() }
        emptyPlaceholder = nil
        showEmptyPlaceholder()
        window?.makeFirstResponder(inputText)
    }

    var selectedModel: String? {
        let t = modelPopup.titleOfSelectedItem
        return (t == nil || t == "Default") ? nil : t
    }

    // MARK: Bubbles

    // Render markdown-ish assistant output: bold/italic/code/links via
    // NSAttributedString(markdown:) plus a small LaTeX-macro → unicode pass so
    // math like \sqrt{2} or x^2 shows as √2, x² instead of raw TeX.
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
        // strip leftover TeX braces: \sqrt{x} → √x handled above leaves "√{x}"
        s = s.replacingOccurrences(of: "\\{", with: "{").replacingOccurrences(of: "\\}", with: "}")
        // drop inline math delimiters so content between $…$ is parsed as markdown
        s = s.replacingOccurrences(of: "$", with: "")
        do {
            let md = try NSAttributedString(markdown: s,
                                            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace),
                                            baseURL: nil)
            let out = NSMutableAttributedString(attributedString: md)
            let mono = NSFont.monospacedSystemFont(ofSize: font.pointSize - 0.5, weight: .regular)
            let codeBg = NSColor.black.withAlphaComponent(0.07)
            // keep code spans distinct: markdown parser emits NSTextView's code attr as .markdownInlineCode? —
            // on this OS the attr key is unavailable, so detect code runs via the source-representation-adjacent
            // heuristic: runs with monospace already, otherwise leave default
            let full = NSRange(location: 0, length: out.length)
            out.enumerateAttribute(.font, in: full) { v, r, _ in
                if let f = v as? NSFont, f.fontName.contains("Courier") || f.fontName.contains("Mono") {
                    out.addAttributes([.font: mono, .backgroundColor: codeBg], range: r)
                }
            }
            return out
        } catch {
            let out = NSMutableAttributedString(string: raw, attributes: [.font: font, .foregroundColor: color])
            return out
        }
    }

    // Extract embedded image paths from a message: "MEDIA:/abs/path.png" or bare
    // absolute paths ending in an image extension that exist on disk.
    // Returns the text with those tokens removed plus the valid paths.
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

    func addBubble(_ text: String, role: String, muted: Bool = false) {
        let baseFont = NSFont.systemFont(ofSize: 12.5)
        let textColor = muted ? subText : ink
        // Pull embedded images out first; render only the remaining prose.
        let (displayText, imagePaths) = extractImagePaths(text)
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

        // Text (if any prose survives image extraction)
        var tf: NSTextField?
        if hasText {
            let t = NSTextField(wrappingLabelWithString: "")
            t.attributedStringValue = renderMessage(displayText, font: baseFont, color: textColor)
            t.font = baseFont
            t.textColor = textColor
            t.translatesAutoresizingMaskIntoConstraints = false
            t.isEditable = false
            t.isSelectable = false   // clicking must not re-layout the label (selection strips attributed formatting)
            t.lineBreakMode = .byWordWrapping
            t.cell?.truncatesLastVisibleLine = false
            t.cell?.usesSingleLineMode = false
            t.drawsBackground = false
            t.isBordered = false
            bubble.addSubview(t)
            NSLayoutConstraint.activate([
                t.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 9),
                t.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 13),
                t.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -13),
            ])
            tf = t
        }

        // Image views stacked below the text (or alone when the message is image-only)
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
            // deterministic fit: never wider than 308pt or taller than 240pt, no upscale
            let k = min(1, 308 / max(1, img.size.width), 240 / max(1, img.size.height))
            iv.widthAnchor.constraint(equalToConstant: img.size.width * k).isActive = true
            iv.heightAnchor.constraint(equalToConstant: img.size.height * k).isActive = true
            iv.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 13).isActive = true
            images.append(iv)
        }
        if !images.isEmpty {
            // fixed bubble width so images never overflow the rounded corners
            bubble.widthAnchor.constraint(equalToConstant: 334).isActive = true
        }
        // vertical chain: text → images → bubble bottom
        var prevAnchor = hasText ? tf!.bottomAnchor : bubble.topAnchor
        var gap: CGFloat = hasText ? 9 : 9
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
        // messaging-app layout: user messages hug the RIGHT edge, assistant on the LEFT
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
        // cap bubble width
        bubble.widthAnchor.constraint(lessThanOrEqualToConstant: 360).isActive = true
        scrollToDate()
    }

    func scrollToDate() {
        DispatchQueue.main.async {
            self.stack.layoutSubtreeIfNeeded()
            let contentH = self.scroll.contentView.frame.height
            self.scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, self.stack.frame.height - contentH + 12)))
            self.scroll.reflectScrolledClipView(self.scroll.contentView)
        }
    }

    // MARK: Notch attach + animate

    func notchFrame() -> NSRect {
        guard let screen = NSScreen.main else { return .zero }
        let f = screen.frame
        let visible = screen.visibleFrame   // top = bottom of menu bar / notch
        let panelW = panelSize.width, panelH = panelSize.height
        let x = visible.midX - panelW / 2
        let y = visible.maxY - panelH       // panel top flush with notch bottom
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
        refreshSessions()
        // start just above the notch, invisible
        let start = NSRect(origin: NSPoint(x: final.origin.x, y: final.maxY), size: final.size)
        w.setFrame(start, display: false)
        w.alphaValue = 0
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.28
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            w.animator().setFrame(final, display: true)
            w.animator().alphaValue = 1
        }, completionHandler: {
            self.isAnimating = false
            self.panelVisible = true
            w.makeFirstResponder(self.inputText)
        })
    }

    func closePanel() {
        guard let w = window else { return }
        isAnimating = true
        let final = notchFrame()
        let up = NSRect(origin: NSPoint(x: final.origin.x, y: final.maxY), size: final.size)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            w.animator().setFrame(up, display: true)
            w.animator().alphaValue = 0
        }, completionHandler: {
            w.orderOut(nil)
            w.setFrame(final, display: false)
            w.alphaValue = 0
            self.isAnimating = false
            self.panelVisible = false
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

    @objc func sendClicked() { send() }

    func growInput() {
        inputText.layoutManager?.ensureLayout(for: inputText.textContainer!)
        let nlines = max(1, Int(ceil(inputText.layoutManager!.usedRect(for: inputText.textContainer!).height / 16.5)))
        let lines = max(2, min(6, nlines + (inputText.string.isEmpty ? 0 : 0)))
        scrollInputHeight?.constant = CGFloat(21 * lines + 12)
    }

    func send() {
        let raw = inputText.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !busy else { return }
        // Split the message into prose and an attached image path (MEDIA:token or bare path).
        // The image goes to the CLI via --image so the model actually SEES it;
        // the user bubble keeps the raw text so addBubble renders the image inline.
        let (q, imgPaths) = extractImagePaths(raw)
        let image = imgPaths.first
        let proseOnly = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !proseOnly.isEmpty || image != nil else { return }
        clearPlaceholderIfPresent()
        inputText.string = ""
        placeholder.isHidden = !inputText.string.isEmpty
        growInput()
        addBubble(raw, role: "user")
        busy = true
        let spinner = NSTextField(labelWithString: "  thinking…")
        spinner.font = NSFont.systemFont(ofSize: 11)
        spinner.textColor = subText
        stack.addArrangedSubview(spinner)
        scrollToDate()
        let session = currentSession
        let model = selectedModel
        DispatchQueue.global().async { [weak self] in
            let (out, code) = runCLI(proseOnly.isEmpty ? "Describe the attached image."
                                                       : proseOnly,
                                     session: session, model: model, image: image)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                spinner.removeFromSuperview()
                self.addBubble(out.isEmpty && code != 0 ? "CLI error (exit \(code))" : out, role: "assistant")
                // If this was a fresh chat, adopt the newest session so subsequent
                // sends continue the same conversation.
                if self.currentSession == nil {
                    self.currentSession = self.sessions.first?.id
                }
                self.refreshSessions()
                // keep the adopted session accurate after refresh
                if session == nil, let first = self.sessions.first {
                    self.currentSession = first.id
                }
            }
        }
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
        placeholder.isHidden = !inputText.string.isEmpty
        growInput()
    }
    func textViewDidBeginEditing(_ notification: Notification) {
        // clicked into / focused the input → hide the placeholder immediately
        placeholder.isHidden = true
    }
    func textViewDidEndEditing(_ notification: Notification) {
        placeholder.isHidden = !inputText.string.isEmpty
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

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
