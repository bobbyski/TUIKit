// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

/// Single-line text editor.
///
/// The field owns every editing mechanic — cursor movement, insertion,
/// deletion, horizontal scrolling for long text, placeholder display — and
/// surfaces two semantic events:
///
/// ```swift
/// let name = TextField(placeholder: "Name")
/// name.onChanged = { draft in validate(draft) }
/// name.onSubmit = { value in save(value) }
/// ```
///
/// The cursor renders as an inverted cell while the field is focused.
@MainActor
public final class TextField: TUIView {
    /// Current text.
    public private(set) var text: String = ""

    /// Whether the field hides what is typed, as a password field does: each
    /// character draws as a bullet, and copy and cut take nothing out.
    public var isSecure = false {
        didSet {
            if isSecure != oldValue {
                setNeedsDisplay()
            }
        }
    }

    /// Where text shorter than the field sits in it. Text that fills the
    /// field scrolls from the leading edge whatever this says.
    public var alignment: TextAlignment = .leading {
        didSet {
            if alignment != oldValue {
                setNeedsDisplay()
            }
        }
    }

    /// The characters as drawn: the text, or a bullet for each of its
    /// characters when the field is secure. Drawing, scrolling and hit
    /// testing all measure this, so a caret sits after its bullet.
    private var displayed: [Character] {
        isSecure ? Array(repeating: "•", count: text.count) : Array(text)
    }

    /// Columns to the left of the text: zero unless the text fits with room
    /// for the caret and the field is not leading-aligned.
    private func alignmentInset(width: Int, in characters: [Character]) -> Int {
        guard alignment != .leading, scrollOffset == 0 else {
            return 0
        }

        let used = characters.reduce(0) { $0 + DisplayWidth.of($1) }
        let room = width - 1 - used

        guard room > 0 else {
            return 0
        }

        return alignment == .trailing ? room : room / 2
    }

    /// Dimmed text shown while empty.
    public var placeholder: String {
        didSet {
            if placeholder != oldValue {
                setNeedsDisplay()
            }
        }
    }

    /// Called after every text change.
    public var onChanged: (String) -> Void = { _ in }

    /// Called when Return is pressed.
    ///
    /// A field nobody set this on leaves Return alone, so it reaches the
    /// window: a dialog's default button answers it (its cold-key pass),
    /// as `Dialog` promises for a field with focus.
    public var onSubmit: (String) -> Void = { _ in } {
        didSet { handlesSubmit = true }
    }

    // Whether `onSubmit` was ever set: Return is the field's only then.
    private var handlesSubmit = false

    /// Called when Backspace is pressed with the caret at the start and
    /// nothing selected — the one keystroke a field cannot use itself, and
    /// the one a `TokenField` wrapping it needs ("remove the last token").
    public var onDeleteBackwardAtStart: () -> Void = {}

    /// Called when the field takes keyboard focus.
    public var onBeginEditing: () -> Void = {}

    /// Called with the final text when the field loses keyboard focus.
    ///
    /// **The hook validation needs, and the one this control did not have.**
    /// `onChanged` fires per keystroke, which is too early to judge a half-
    /// typed number, and `onSubmit` only fires on Return — so a value typed
    /// and then Tabbed away from was never judged at all. Downstream that
    /// meant a mistyped filter value in ActiveUI's query designer was
    /// silently dropped on this backend, which is precisely what its AppKit
    /// arm exists to prevent.
    public var onEndEditing: (String) -> Void = { _ in }

    /// Calls `onBeginEditing` when the field takes focus.
    public override func didBecomeFirstResponder() {
        onBeginEditing()
    }

    /// Calls `onEndEditing` with the current text when the field loses focus.
    public override func didResignFirstResponder() {
        onEndEditing(text)
    }

    // Cursor position as a character offset into `text`.
    private var cursorIndex = 0

    /// The caret, as a character offset into `text` — for what reacts to the
    /// text before it, like a completion list asking about the word being
    /// typed.
    public var cursorPosition: Int {
        cursorIndex
    }

    // First visible character offset (horizontal scrolling).
    private var scrollOffset = 0

    /// The selected characters, or nil when there is only a caret.
    ///
    /// A field had a cursor and no selection until the escalating
    /// double-click needed somewhere to put "the word" — so this is the
    /// smallest selection that makes that behavior honest: it draws, it is
    /// what ^C copies, and typing replaces it. It is not a full selection
    /// model — no shift-arrow, no drag — and it should grow into one rather
    /// than be worked around.
    public private(set) var selectedRange: Range<Int>?

    /// The selected text, when any.
    public var selectedText: String? {
        selectedRange.map { String(Array(text)[$0]) }
    }

    /// Selects everything (the top rung of the double-click ladder).
    public func selectAll() {
        selectedRange = text.isEmpty ? nil : 0..<text.count
        setNeedsDisplay()
    }

    /// Drops the selection, leaving the caret where it is.
    public func clearSelection() {
        guard selectedRange != nil else {
            return
        }

        selectedRange = nil
        setNeedsDisplay()
    }

    /// Creates a text field.
    ///
    /// - Parameters:
    ///   - text: Initial text.
    ///   - placeholder: Dimmed text shown while empty.
    public init(text: String = "", placeholder: String = "") {
        self.placeholder = placeholder
        super.init(frame: .zero)
        setText(text)
    }

    /// Text fields take keyboard focus.
    public override var acceptsFirstResponder: Bool {
        true
    }

    /// Replaces the text programmatically.
    ///
    /// The cursor moves to the end. `onChanged` is not called for
    /// programmatic changes.
    ///
    /// - Parameter newText: Replacement text.
    public func setText(_ newText: String) {
        text = newText
        cursorIndex = text.count
        setNeedsDisplay()
    }

    /// Draws the visible slice, placeholder, and cursor.
    ///
    /// - Parameter painter: Clipped, translated surface for this view.
    public override func draw(_ painter: Painter) {
        let width = bounds.size.width

        guard width > 0, bounds.size.height > 0 else {
            return
        }

        // The editable "well" comes from the theme's field slot: an underline in
        // `standard`, a solid colored background in themes like Turbo.
        let field = effectiveTheme.field

        if text.isEmpty, !placeholder.isEmpty, !isFirstResponder {
            // Placeholder state: de-emphasized text on the field well.
            var dim = field
            dim.foreground = effectiveTheme.placeholder.foreground
            dim.flags.insert(.dim)
            painter.write(String(repeating: " ", count: width), at: .zero, style: dim)
            painter.write(Label.truncated(placeholder, width: width), at: .zero, style: dim)
            return
        }

        painter.write(String(repeating: " ", count: width), at: .zero, style: field)

        adjustScroll(width: width)

        let characters = displayed
        let inset = alignmentInset(width: width, in: characters)
        let visibleEnd = lastIndex(fitting: width, from: scrollOffset, in: characters)

        if scrollOffset < visibleEnd {
            let visible = String(characters[scrollOffset..<visibleEnd])
            painter.write(visible, at: Point(x: inset, y: 0), style: field)
        }

        if let selected = selectedRange {
            var style = effectiveTheme.selection

            // The field's own ground where the theme has nothing to say, so a
            // selection never turns the well a colour the field never wears.
            if style.background == .standard {
                style.background = field.background
                style.flags.insert(.inverse)
            }

            // Written as a run rather than cell by cell: `painter.write`
            // advances by display width, so a wide character covers both of
            // its columns. Setting one cell each left the right half of every
            // CJK glyph unselected.
            let start = max(selected.lowerBound, scrollOffset)
            let end = min(selected.upperBound, visibleEnd)

            if start < end {
                painter.write(
                    String(characters[start..<end]),
                    at: Point(x: inset + column(of: start, in: characters), y: 0),
                    style: style
                )
            }
        }

        if isFirstResponder {
            let underCursor: String

            if cursorIndex < characters.count {
                underCursor = String(characters[cursorIndex])
            } else {
                underCursor = " "
            }

            var cursorStyle = field
            cursorStyle.flags.insert(.inverse)
            painter.write(
                underCursor,
                at: Point(x: inset + column(of: cursorIndex, in: characters), y: 0),
                style: cursorStyle
            )
        }
    }

    // MARK: - Columns and indices

    // Columns between the scroll offset and `index`.
    //
    // **The field indexes characters and the terminal advances columns**, and
    // the two stop agreeing the moment the text is not Latin. Everything the
    // draw and the hit test place on screen goes through here, so `日本` is
    // four columns wide rather than two and a caret after it lands where the
    // eye expects.
    private func column(of index: Int, in characters: [Character]) -> Int {
        guard index > scrollOffset else {
            return 0
        }

        return characters[scrollOffset..<min(index, characters.count)]
            .reduce(0) { $0 + DisplayWidth.of($1) }
    }

    // The first index past what fits in `columns` starting at `from`.
    //
    // A character that would half-fit is left out: half of a `日` is not a
    // character, it is a corrupted cell.
    private func lastIndex(fitting columns: Int, from start: Int, in characters: [Character]) -> Int {
        var used = 0
        var index = start

        while index < characters.count {
            let next = DisplayWidth.of(characters[index])

            if used + next > columns {
                break
            }

            used += next
            index += 1
        }

        return index
    }

    // A click's column within the text, past any alignment inset.
    private func clickColumn(_ x: Int) -> Int {
        max(0, x - alignmentInset(width: bounds.size.width, in: displayed))
    }

    // The index a column lands on, for a click.
    private func index(atColumn column: Int, in characters: [Character]) -> Int {
        var used = 0
        var index = scrollOffset

        while index < characters.count {
            let next = DisplayWidth.of(characters[index])

            if used + next > column {
                break
            }

            used += next
            index += 1
        }

        return index
    }

    /// Editing keys, cursor movement, and submit.
    ///
    /// - Parameter key: Decoded key input.
    /// - Returns: `true` when the view consumed the key.
    public override func keyDown(_ key: KeyInput) -> Bool {
        // Plain and shifted characters insert; anything with control or alt
        // is not ours.
        if case .character(let character) = key.key,
           key.modifiers.subtracting(.shift).isEmpty {
            insert(character)
            return true
        }

        // Clipboard, before the plain-key switch below rejects modifiers.
        if key.modifiers == .control, case .character(let letter) = key.key {
            switch Character(letter.lowercased()) {
            case "v":
                paste()
                return true

            case "c":
                copyAll()
                return true

            case "x":
                clipboardCut()
                return true

            default:
                break
            }
        }

        guard key.modifiers.isEmpty else {
            return false
        }

        switch key.key {
        case .enter:
            guard handlesSubmit else {
                return false
            }

            onSubmit(text)
            return true

        case .backspace:
            deleteBackward()
            return true

        case .delete:
            deleteForward()
            return true

        case .left:
            moveCursorClearingSelection(to: cursorIndex - 1)
            return true

        case .right:
            moveCursorClearingSelection(to: cursorIndex + 1)
            return true

        case .home:
            moveCursorClearingSelection(to: 0)
            return true

        case .end:
            moveCursorClearingSelection(to: text.count)
            return true

        default:
            return false
        }
    }

    // MARK: - Clipboard

    /// The clipboard cut/copy/paste use — the app's, via the window.
    ///
    /// A text field had NO clipboard at all before this: `^V` fell through
    /// the modifier guard below and did nothing, so the Find field was a box
    /// you could only type into. Assign to override.
    public var pasteboard: Pasteboard?

    // The injected one, or the app's.
    private var resolvedPasteboard: Pasteboard? {
        pasteboard ?? owningWindow?.app?.pasteboard
    }

    /// Inserts the clipboard at the cursor.
    ///
    /// Newlines become spaces: a field is one line, and a pasted path or
    /// query with a stray newline should land as text rather than silently
    /// losing everything after it.
    public func paste() {
        guard let clipboard = resolvedPasteboard?.string, !clipboard.isEmpty else {
            return
        }

        let flattened = clipboard
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")

        // One change for the paste, not one per character.
        for character in flattened {
            insert(character, notify: false)
        }

        changed()
    }

    /// Copies the selection, or the whole field when there is none.
    ///
    /// Everything, still, for a field with only a caret in it: that is what
    /// ^C means in a one-line box, and it is what this did before there was
    /// any selection to speak of.
    public func copyAll() {
        let copied = selectedText ?? text

        // A secure field never gives its text away, as AppKit's does not.
        guard !isSecure, !copied.isEmpty else {
            return
        }

        resolvedPasteboard?.copy(copied)
    }

    /// Click places the cursor; double-click walks word → everything → none.
    ///
    /// - Parameter mouse: Decoded mouse event, position in local coordinates.
    /// - Returns: `true` when the view consumed the event.
    public override func mouseEvent(_ mouse: MouseInput) -> Bool {
        guard mouse.button == .left else {
            return false
        }

        switch mouse.action {
        case .press:
            // Stashed before the caret clears it: the press of a double-click
            // lands first, and the ladder has to know which rung it was on.
            selectionBeforeClick = selectedRange
            clearSelection()
            moveCursor(to: index(atColumn: clickColumn(mouse.position.x), in: displayed))
            return true

        case .click where mouse.clickCount >= 2:
            escalateSelection(at: index(atColumn: clickColumn(mouse.position.x), in: displayed))
            return true

        default:
            return false
        }
    }

    // A one-line field: its line IS everything, so the ladder is word, then
    // all, then nothing — one rung shorter than an editor's, which falls out
    // of passing the same range for both.
    private func escalateSelection(at index: Int) {
        let characters = Array(text)

        guard !characters.isEmpty else {
            return
        }

        let word = wordRange(around: min(index, characters.count - 1), in: characters)
        let all = 0..<characters.count
        let current = selectionBeforeClick

        switch SelectionEscalation.nextScope(
            isWord: current == word,
            isLine: current == all,
            isAll: current == all
        ) {
        case .word:
            selectedRange = word
            moveCursor(to: word.upperBound)

        case .line, .all:
            selectedRange = all
            moveCursor(to: all.upperBound)

        case .none:
            clearSelection()
        }

        setNeedsDisplay()
    }

    // The run of word characters around an index, or the run of non-word
    // characters when the click landed on punctuation or spaces — the same
    // rule the source editor uses, so a double-click means one thing.
    private func wordRange(around index: Int, in characters: [Character]) -> Range<Int> {
        func isWord(_ character: Character) -> Bool {
            character.isLetter || character.isNumber || character == "_"
        }

        let inWord = isWord(characters[index])
        var start = index
        var end = index

        while start > 0, isWord(characters[start - 1]) == inWord {
            start -= 1
        }

        while end < characters.count, isWord(characters[end]) == inWord {
            end += 1
        }

        return start..<end
    }

    // MARK: - Editing

    // Typing over a selection is one edit: the selection goes without a
    // report of its own, and the keystroke reports once.
    private func insert(_ character: Character, notify: Bool = true) {
        deleteSelection(notify: false)
        var characters = Array(text)
        characters.insert(character, at: cursorIndex)
        text = String(characters)
        cursorIndex += 1

        if notify {
            changed()
        } else {
            setNeedsDisplay()
        }
    }

    private func deleteBackward() {
        if deleteSelection() {
            return   // Backspace over a selection removes the selection
        }

        guard cursorIndex > 0 else {
            onDeleteBackwardAtStart()   // a token field removes its last token
            return
        }

        var characters = Array(text)
        characters.remove(at: cursorIndex - 1)
        text = String(characters)
        cursorIndex -= 1
        changed()
    }

    /// Removes the selected text, if any.
    ///
    /// - Returns: Whether anything was removed.
    @discardableResult
    private func deleteSelection(notify: Bool = true) -> Bool {
        guard let selected = selectedRange, !selected.isEmpty else {
            clearSelection()
            return false
        }

        var characters = Array(text)
        characters.removeSubrange(selected)
        text = String(characters)
        cursorIndex = selected.lowerBound
        clearSelection()

        if notify {
            changed()
        } else {
            setNeedsDisplay()
        }

        return true
    }

    private func deleteForward() {
        var characters = Array(text)

        guard cursorIndex < characters.count else {
            return
        }

        characters.remove(at: cursorIndex)
        text = String(characters)
        changed()
    }

    // What was selected when this click sequence began.
    private var selectionBeforeClick: Range<Int>?

    private func moveCursorClearingSelection(to index: Int) {
        clearSelection()
        moveCursor(to: index)
    }

    private func moveCursor(to index: Int) {
        cursorIndex = min(max(0, index), text.count)
        setNeedsDisplay()
    }

    private func changed() {
        setNeedsDisplay()
        onChanged(text)
    }

    // Keeps the cursor inside the visible window.
    private func adjustScroll(width: Int) {
        let characters = displayed

        if cursorIndex < scrollOffset {
            scrollOffset = cursorIndex
        }

        // **Scroll until the caret fits, in columns.** The old form subtracted
        // a character count from a column budget — two different units — so a
        // field of CJK scrolled roughly half as far as it needed to and the
        // caret sat off the right-hand end. Stepping one character at a time
        // is exact whatever mix of widths the text holds.
        while cursorIndex > scrollOffset,
              column(of: cursorIndex, in: characters) > max(0, width - 1) {
            scrollOffset += 1
        }

        scrollOffset = max(0, min(scrollOffset, characters.count))
    }
}

extension TextField: ClipboardEditing {
    public func clipboardCopy() { copyAll() }

    public func clipboardCut() {
        // Nothing leaves a secure field, so nothing is cut from it either.
        guard !isSecure else {
            return
        }

        copyAll()

        // The selection when there is one, the whole field when there is not
        // — the same rule copy follows, so cut is copy plus delete rather
        // than a second opinion about what "the text" means.
        if !deleteSelection() {
            setText("")
            onChanged(text)
        }
    }

    public func clipboardPaste() { paste() }
}
