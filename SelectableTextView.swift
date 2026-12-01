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
        // 2) wrap at min(natural, maxWrapWidth) and take the height
        let w = min(Self.maxWrapWidth, natural)
        c.size = NSSize(width: w, height: CGFloat.greatestFiniteMagnitude)
        lm.ensureLayout(for: c)
        let h = ceil(lm.usedRect(for: c).height)
        c.size = saved
        return NSSize(width: w, height: h)
    }

    override func layout() {
        super.layout()
        // keep the container in sync with the autolayout-assigned frame so
        // on-screen wrapping matches the measured size
        if let c = textContainer, bounds.width > 0, c.widthTracksTextView == false,
           c.size.width != bounds.width {
            c.size = NSSize(width: bounds.width, height: CGFloat.greatestFiniteMagnitude)
            layoutManager?.ensureLayout(for: c)
        }
    }

    // stay read-only
    override var isEditable: Bool { get { false } set {} }
    override func changeAttributes(_ sender: Any?) {}
    override func changeColor(_ sender: Any?) {}
    override func changeFont(_ sender: Any?) {}
}