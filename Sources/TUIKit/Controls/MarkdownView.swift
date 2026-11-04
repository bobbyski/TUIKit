// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

/// Scrolling markdown reader.
///
/// Renders markdown through RichSwift `Markdown` (headings, lists, block
/// quotes, inline bold/code/links, pipe tables drawn as RichSwift `Table`s,
/// fenced code blocks with syntax highlighting), then soft-wraps the styled
/// result to the view's width — RichSwift wraps only what it draws a box
/// around, so paragraph wrapping is this view's job. The render width is the
/// pane's, so a table sizes its columns to fit. Long documents scroll
/// vertically: arrows, PageUp/PageDown,
/// Home/End while focused, the wheel anytime, with a proportional ░/█
/// indicator in the last column when the document overflows.
///
/// ```swift
/// let readme = MarkdownView(markdown: try String(contentsOfFile: path))
/// ```
///
/// Read-only by design; for editable text see `SyntaxTextView`.
@MainActor
public final class MarkdownView: TUIView {
    /// The markdown source.
    public private(set) var markdown: String

    /// First visible wrapped row.
    public private(set) var scrollOffset = 0

    /// Whether Tab stops on the view to scroll it with the keys. Off for a
    /// short passage laid out at its full height inside something else —
    /// documentation in a form — where a stop would only be in the way.
    public var isFocusable = true

    /// Whether the pane shows the source in an editor instead of the
    /// rendering. Not WYSIWYG by decision (Phase 16.24): over SSH, flipping
    /// between a highlighted source and the RichSwift rendering is the
    /// honest editor — set it, type, set it back.
    public var isEditing = false {
        didSet {
            guard isEditing != oldValue else {
                return
            }

            if isEditing {
                let editor = ensureEditor()
                editor.setText(markdown)
                editor.isHidden = false
                owningWindow?.makeFirstResponder(editor)
            } else if let editor {
                setMarkdown(editor.text)
                editor.isHidden = true
                owningWindow?.makeFirstResponder(self)
            }

            setNeedsLayout()
            setNeedsDisplay()
        }
    }

    /// The source editor, once editing has been entered.
    public private(set) var editor: SyntaxTextView?

    /// Called with the new source as it is edited.
    public var onSourceChanged: (String) -> Void = { _ in }

    /// Creates a markdown view.
    ///
    /// - Parameter markdown: Markdown source text.
    public init(markdown: String = "") {
        self.markdown = markdown
        super.init(frame: .zero)
    }

    /// Flips between rendering and editing.
    public func toggleEditing() {
        isEditing.toggle()
    }

    // The editor is built on first use, hidden while rendering.
    private func ensureEditor() -> SyntaxTextView {
        if let editor {
            return editor
        }

        let editor = SyntaxTextView(text: markdown, language: "markdown")
        editor.onChanged = { [weak self] text in
            self?.markdown = text
            self?.onSourceChanged(text)
        }
        addSubview(editor)
        self.editor = editor
        return editor
    }

    /// The editor fills the pane while editing.
    public override func layoutSubviews() {
        editor?.frame = bounds
    }

    /// Replaces the document and scrolls back to the top.
    ///
    /// - Parameter markdown: New markdown source.
    public func setMarkdown(_ markdown: String) {
        self.markdown = markdown
        scrollOffset = 0
        cachedWidth = nil
        cachedLines = []
        setNeedsDisplay()
    }

    /// Markdown views take keyboard focus to own the scroll keys (the
    /// editor takes it instead while editing).
    public override var acceptsFirstResponder: Bool {
        !isEditing && isFocusable
    }

    /// How many rows the rendering takes at a width — the height that shows
    /// all of it, for a view sized to its content rather than scrolled.
    ///
    /// - Parameter width: The view width in columns; one column is kept back, as the view keeps it
    ///   when drawing.
    /// - Returns: The number of rows the wrapped rendering takes.
    public func renderedLineCount(width: Int) -> Int {
        let rendered = Markdown(markdown)
            .render(in: RenderContext(width: max(1, width - 1), colorMode: .standard, markup: true))
        return SGRDecoder.lines(from: rendered).flatMap { Self.wrap($0, width: max(1, width - 1)) }.count
    }

    /// Draws the visible wrapped slice and the overflow indicator.
    ///
    /// - Parameter painter: Clipped, translated surface for this view.
    public override func draw(_ painter: Painter) {
        let height = bounds.size.height
        let width = bounds.size.width

        guard height > 0, width > 0, !isEditing else {
            return   // editing: the editor subview draws
        }

        let lines = wrappedLines()
        scrollOffset = clampedOffset(scrollOffset)

        for row in 0..<height {
            let index = scrollOffset + row

            guard index < lines.count else {
                break
            }

            var x = 0

            for run in lines[index] {
                painter.write(run.text, at: Point(x: x, y: row), style: run.style)
                x += DisplayWidth.of(run.text)
            }
        }

        // The shared bar, like everything else that scrolls. This used to be
        // its own inline thumb maths with a two-cell minimum — the last of
        // six separate implementations.
        if lines.count > height {
            let (track, thumb) = ScrollView.indicatorStyles(for: effectiveTheme, focused: isFirstResponder)

            ScrollbarRun(
                start: 0,
                length: height,
                span: ScrollSpan(offset: scrollOffset, viewport: height, content: lines.count)
            )
            .draw(in: painter, vertical: true, at: width - 1, track: track, thumb: thumb)
        }
    }

    /// Scroll keys; consumed even at the edges.
    ///
    /// - Parameter key: Decoded key input.
    /// - Returns: `true` when the view consumed the key.
    public override func keyDown(_ key: KeyInput) -> Bool {
        guard key.modifiers.isEmpty else {
            return false
        }

        let page = max(1, bounds.size.height - 1)

        switch key.key {
        case .up:
            scroll(by: -1)
            return true

        case .down:
            scroll(by: 1)
            return true

        case .pageUp:
            scroll(by: -page)
            return true

        case .pageDown:
            scroll(by: page)
            return true

        case .home:
            scroll(to: 0)
            return true

        case .end:
            scroll(to: wrappedLines().count)
            return true

        default:
            return false
        }
    }

    /// The wheel scrolls without focus.
    ///
    /// - Parameter mouse: Decoded mouse event, position in local coordinates.
    /// - Returns: `true` when the view consumed the event.
    public override func mouseEvent(_ mouse: MouseInput) -> Bool {
        switch mouse.action {
        case .scrollUp:
            scroll(by: -1)
            return true

        case .scrollDown:
            scroll(by: 1)
            return true

        default:
            return false
        }
    }

    // MARK: - Wrapping & scrolling

    // Wrapped lines for the current bounds (cached by width).
    private var cachedLines: [[StyledRun]] = []
    private var cachedWidth: Int?

    private func wrappedLines() -> [[StyledRun]] {
        let width = contentWidth

        if cachedWidth == width {
            return cachedLines
        }

        let rendered = Markdown(markdown)
            .render(in: RenderContext(width: max(1, width), colorMode: .standard, markup: true))

        cachedLines = SGRDecoder.lines(from: rendered)
            .flatMap { Self.wrap($0, width: width) }
        cachedWidth = width
        return cachedLines
    }

    // Text width, leaving the last column to the indicator. Reserving it
    // unconditionally keeps wrapping independent of overflow (no feedback
    // loop between wrap width and indicator visibility).
    private var contentWidth: Int {
        max(1, bounds.size.width - 1)
    }

    private func scroll(by delta: Int) {
        scroll(to: scrollOffset + delta)
    }

    private func scroll(to target: Int) {
        let clamped = clampedOffset(target)

        if clamped != scrollOffset {
            scrollOffset = clamped
            setNeedsDisplay()
        }
    }

    private func clampedOffset(_ offset: Int) -> Int {
        max(0, min(offset, max(0, wrappedLines().count - bounds.size.height)))
    }

    /// Word-wraps styled runs to a width, breaking at spaces where
    /// possible (framework-internal, unit-tested directly).
    static func wrap(_ runs: [StyledRun], width: Int) -> [[StyledRun]] {
        guard width > 0 else {
            return [runs]
        }

        // Flatten to styled characters.
        var cells: [(character: Character, style: CellStyle)] = runs.flatMap { run in
            run.text.map { ($0, run.style) }
        }

        guard !cells.isEmpty else {
            return [[]]
        }

        var lines: [[StyledRun]] = []

        while !cells.isEmpty {
            if cells.count <= width {
                lines.append(Self.runs(from: cells))
                break
            }

            // A space right on the boundary lets the full window fit.
            if cells[width].character == " " {
                lines.append(Self.runs(from: Array(cells[0..<width])))
                cells.removeFirst(width + 1)
                continue
            }

            // Otherwise break at the last space inside the window.
            let window = cells[0..<width]

            if let breakIndex = window.lastIndex(where: { $0.character == " " }), breakIndex > 0 {
                lines.append(Self.runs(from: Array(cells[0..<breakIndex])))
                cells.removeFirst(breakIndex + 1)   // the space itself is consumed
            } else {
                lines.append(Self.runs(from: Array(window)))
                cells.removeFirst(width)
            }
        }

        return lines.isEmpty ? [[]] : lines
    }

    // Groups consecutive same-style characters back into runs.
    private static func runs(from cells: [(character: Character, style: CellStyle)]) -> [StyledRun] {
        var result: [StyledRun] = []

        for cell in cells {
            if var last = result.last, last.style == cell.style {
                last.text.append(cell.character)
                result[result.count - 1] = last
            } else {
                result.append(StyledRun(text: String(cell.character), style: cell.style))
            }
        }

        return result
    }
}
