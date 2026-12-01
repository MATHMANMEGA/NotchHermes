import AppKit

/// Read-only, selectable text view for chat message bubbles.
///
/// WHY NOT A SELECTABLE NSTextField: a selectable NSTextField cell rebuilds
/// itself from `stringValue` on click, silently discarding the attributed
/// markdown formatting (bold/italic/code). This subclass keeps rich text and
/// supports click-drag selection + Cmd-C.
///
/// CRITICAL (bit me twice, read before touching):
/// 1. `NSTextView(frame:textContainer:)` with a BARE `NSTextContainer` yields a
///    view whose `layoutManager` and `textStorage` are NIL (no crash — just
///    0x0 forever). The container must be wired into a stack:
///    `NSTextStorage` → `addLayoutManager(NSLayoutManager())` →
///    `lm.addTextContainer(container)` → THEN init the text view with it.
/// 2. A bare NSTextView has NO fitting size for autolayout — `intrinsicContentSize`
///    must measure the text: natural (unwrapped) width capped at `maxWrapWidth`,
///    then the wrapped height for that width (same behaviour a wrapping
///    NSTextField gave us). Without it, bubbles collapse to 0x0.
/// Use `updateText(_:)` (never bare textStorage mutation) so the intrinsic-size
/// cache is invalidated.
final class SelectableTextView: NSTextView, NSTextViewDelegate {
    /// Bubble max width 360 − 13pt padding each side.
    static let maxWrapWidth: CGFloat = 334
    /// Wrap the text at a container this wide for height measurement; 1e5 ≈ unwrapped.
    private static let unwrapWidth: CGFloat = 100_000

    init(attributed: NSAttributedString) {
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        storage.addLayoutManager(lm)
        let container = NSTextContainer()
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        container.lineFragmentPadding = 0
        lm.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        isEditable = false
        isSelectable = true
        isRichText = true
        isVerticallyResizable = true
        isHorizontallyResizable = true
        autoresizingMask = []
        allowsUndo = false
        drawsBackground = false
        backgroundColor = .clear
        usesRuler = false
        // Autolayout: our intrinsic width (natural text width capped at maxWrapWidth)
        // must NEVER force the bubble/window wider — make it compressible so the
        // chat-area width wins (this exact priority caused a +16px window growth
        // "right-side flash" on open when left at the default REQUIRED 1000).
        setContentCompressionResistancePriority(.init(250), for: .horizontal)
        setContentHuggingPriority(.init(250), for: .horizontal)
        delegate = self
        updateText(attributed)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Replace the content AND invalidate the autolayout intrinsic-size cache.
    func updateText(_ attributed: NSAttributedString) {
        textStorage?.setAttributedString(attributed)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override var intrinsicContentSize: NSSize {
        guard let lm = layoutManager, let c = textContainer,
              let ts = textStorage, ts.length > 0 else {
            return NSSize(width: 0, height: 0)
        }
        // 1) natural width: lay out with a huge container so nothing wraps
        let saved = c.size
        c.size = NSSize(width: Self.unwrapWidth, height: CGFloat.greatestFiniteMagnitude)
        lm.ensureLayout(for: c)
        let natural = ceil(lm.usedRect(for: c).width)
        // 2) measure the HEIGHT at the width we actually have. Falling back to
        //    maxWrapWidth over-measures the width and UNDER-measures the height
        //    (fewer wrapped lines); the assigned width is narrower (chat width
        //    wins, compression 250) -> real text is taller -> last line clipped
        //    by the bubble's masksToBounds.
        let avail = bounds.width > 0 ? bounds.width : min(Self.maxWrapWidth, natural)
        let w = min(avail, natural)
        c.size = NSSize(width: w, height: CGFloat.greatestFiniteMagnitude)
        lm.ensureLayout(for: c)
        let h = ceil(lm.usedRect(for: c).height)
        c.size = saved
        return NSSize(width: w, height: h)
    }

    override func layout() {
        super.layout()
        // Keep the container in sync with the autolayout-assigned width, and
        // when the assigned width CHANGES, invalidate our intrinsic size so the
        // height is re-measured at the new width (fixes bottom-line clipping).
        if let c = textContainer, bounds.width > 0, c.widthTracksTextView == false,
           abs(c.size.width - bounds.width) > 0.5 {
            c.size = NSSize(width: bounds.width, height: CGFloat.greatestFiniteMagnitude)
            layoutManager?.ensureLayout(for: c)
            invalidateIntrinsicContentSize()
        }
        // CLIP AUDIT: does the laid-out text exceed the view bounds?
        if let c = textContainer, let lm = layoutManager, bounds.width > 0 {
            lm.ensureLayout(for: c)
            let used = lm.usedRect(for: c)
            if used.height > bounds.height + 0.5 || used.width > bounds.width + 0.5 {
                debugLog("CLIP: text \(Int(used.width))x\(Int(used.height)) > view \(Int(bounds.width))x\(Int(bounds.height)) '\(String(string.prefix(40)))'")
            }
        }
    }

    // stay read-only
    override var isEditable: Bool { get { false } set {} }

    // NSTextView's default acceptsFirstResponder is tied to editability; with our
    // isEditable=false override AppKit would never make this view first responder
    // on click — selection still works (internal tracking), but menu actions like
    // copy: are delivered to the FIRST RESPONDER ONLY, so ⌘C went to the input
    // field (empty selection → no-op → clipboard never changes → Edit menu never
    // flashes). Accepting first-responder status fixes the routing.
    override var acceptsFirstResponder: Bool { true }

    // NOTE: there is deliberately NO performKeyEquivalent override here. One that
    // handled Cmd-C "for" the view swallowed the event for the FIRST bubble in
    // the chain (which has no selection) before the bubble holding the user's
    // selection — or the Edit menu — ever saw it. Key equivalents must stay with
    // the menu system, which routes copy:/selectAll: to the first responder.

    override func copy(_ sender: Any?) {
        // Menu-routed copy: write plain + RTF for the current selection.
        let r = selectedRange()
        guard r.length > 0, let ts = textStorage else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(ts.attributedSubstring(from: r).string, forType: .string)
        if let rtf = ts.rtf(from: r) {
            pb.setData(rtf, forType: .rtf)
        }
    }

    override func changeAttributes(_ sender: Any?) {}
    override func changeColor(_ sender: Any?) {}
    override func changeFont(_ sender: Any?) {}
}