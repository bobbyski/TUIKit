// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

/// Selection and scrolling state shared by row-oriented controls.
///
/// This is the navigation core that `ListView` uses today and `TableView`
/// and `TreeView` reuse later (see the List/TableView design note in
/// PLAN.md): one place owns the arithmetic for moving a selection, paging,
/// and keeping the selected row visible in a viewport. It is a pure value
/// type, so it is testable without any view.
struct RowNavigationState: Equatable {
    /// Number of rows.
    var count = 0

    /// Selected row, when any.
    var selectedIndex: Int?

    /// First visible row (vertical scroll position).
    var scrollOffset = 0

    /// Selects a row, clamping into range; empty content clears selection.
    ///
    /// - Parameter index: Row to select.
    /// - Returns: `true` when the selection changed.
    @discardableResult
    mutating func select(_ index: Int?) -> Bool {
        let clamped: Int?

        if let index, count > 0 {
            clamped = min(max(0, index), count - 1)
        } else {
            clamped = nil
        }

        guard clamped != selectedIndex else {
            return false
        }

        selectedIndex = clamped
        return true
    }

    /// Moves the selection, starting from the nearest edge when empty.
    ///
    /// - Parameter offset: Rows to move by (negative is up).
    /// - Returns: `true` when the selection changed.
    @discardableResult
    mutating func move(by offset: Int) -> Bool {
        guard count > 0 else {
            return select(nil)
        }

        let current = selectedIndex ?? (offset >= 0 ? -1 : count)
        return select(current + offset)
    }

    /// Scrolls so the selected row is inside a viewport.
    ///
    /// - Parameter height: Viewport height in rows.
    mutating func ensureSelectionVisible(height: Int) {
        guard height > 0 else {
            return
        }

        if let selected = selectedIndex {
            if selected < scrollOffset {
                scrollOffset = selected
            }

            if selected > scrollOffset + height - 1 {
                scrollOffset = selected - height + 1
            }
        }

        scrollOffset = max(0, min(scrollOffset, max(0, count - height)))
    }

    /// Scrolls the viewport without moving the selection.
    ///
    /// - Parameters:
    ///   - offset: Rows to scroll by (negative is up).
    ///   - height: Viewport height in rows.
    mutating func scroll(by offset: Int, height: Int) {
        scrollOffset = max(0, min(scrollOffset + offset, max(0, count - height)))
    }
}

/// Scrollable single-column list with keyboard and mouse selection.
///
/// The list owns navigation (arrows, Home/End, PageUp/PageDown), scrolling
/// (selection follows the viewport; the wheel scrolls freely), and selection
/// rendering. Applications receive two semantic events:
///
/// ```swift
/// let files = ListView(items: names)
/// files.onSelectionChanged = { index in preview(index) }
/// files.onActivate = { index in open(index) }   // Return or double-click
/// ```
@MainActor
public final class ListView: TUIView {
    /// Row titles.
    public var items: [String] {
        didSet {
            navigation.count = items.count
            navigation.select(navigation.selectedIndex)
            setNeedsDisplay()
        }
    }

    /// Called when the selected row changes.
    public var onSelectionChanged: (Int?) -> Void = { _ in }

    /// Called when a row is activated — Return, or a double-click on the row.
    public var onActivate: (Int) -> Void = { _ in }

    // Shared navigation core.
    private var navigation = RowNavigationState()

    // In-flight scrollbar-thumb drag: the grab offset within the thumb.
    private var scrollbarGrab: Int?

    /// Creates a list.
    ///
    /// - Parameter items: Row titles.
    public init(items: [String] = []) {
        self.items = items
        super.init(frame: .zero)
        navigation.count = items.count
    }

    /// Index of the selected row, when any.
    public var selectedIndex: Int? {
        navigation.selectedIndex
    }

    /// First visible row.
    public var scrollOffset: Int {
        navigation.scrollOffset
    }

    /// Lists take keyboard focus.
    public override var acceptsFirstResponder: Bool {
        true
    }

    /// Selects the first row on focus when nothing is selected yet, so a
    /// focused list always shows a highlighted row.
    public override func didBecomeFirstResponder() {
        if navigation.selectedIndex == nil, !items.isEmpty {
            select(0, notify: true)
        }
    }

    /// Selects a row programmatically.
    ///
    /// - Parameters:
    ///   - index: Row to select, or `nil` to clear.
    ///   - notify: Whether `onSelectionChanged` fires. Defaults to silent.
    public func select(_ index: Int?, notify: Bool = false) {
        guard navigation.select(index) else {
            return
        }

        navigation.ensureSelectionVisible(height: bounds.size.height)
        setNeedsDisplay()

        if notify {
            onSelectionChanged(navigation.selectedIndex)
        }
    }

    /// Draws the visible rows (selected row inverts) and, when the content
    /// overflows, a proportional scroll indicator in the reserved last column.
    ///
    /// - Parameter painter: Clipped, translated surface for this view.
    public override func draw(_ painter: Painter) {
        let height = bounds.size.height
        let width = bounds.size.width

        guard height > 0, width > 0 else {
            return
        }

        let showsScrollbar = items.count > height && width > 1
        let rowWidth = showsScrollbar ? width - 1 : width

        for row in 0..<height {
            let index = navigation.scrollOffset + row

            guard index < items.count else {
                break
            }

            let isSelected = index == navigation.selectedIndex
            var style = CellStyle()

            if isSelected {
                style = effectiveTheme.selection

                if isFirstResponder {
                    style.flags.insert(.bold)
                }
            }

            let title = Label.truncated(items[index], width: rowWidth)
            let padded = title + String(repeating: " ", count: max(0, rowWidth - DisplayWidth.of(title)))
            painter.write(padded, at: Point(x: 0, y: row), style: style)
        }

        if showsScrollbar {
            drawScrollbar(painter, at: width - 1, height: height)
        }
    }

    // One shared painter and one shared geometry, so this bar is the same
    // control as the editor's and the window border's — the Find results list
    // used to be visibly a different one, with no arrows and its own thumb
    // maths.
    private func drawScrollbar(_ painter: Painter, at column: Int, height: Int) {
        let (track, thumb) = ScrollView.indicatorStyles(for: effectiveTheme, focused: isFirstResponder)
        scrollbarRun(height: height).draw(in: painter, vertical: true, at: column, track: track, thumb: thumb)
    }

    // The run for the current scroll — shared by drawing, pressing and
    // dragging, so the thumb the user grabs is exactly the one drawn.
    private func scrollbarRun(height: Int) -> ScrollbarRun {
        ScrollbarRun(
            start: 0,
            length: height,
            span: ScrollSpan(offset: navigation.scrollOffset, viewport: height, content: max(1, items.count))
        )
    }


    /// Navigation and activation keys.
    ///
    /// - Parameter key: Decoded key input.
    /// - Returns: `true` when the view consumed the key.
    public override func keyDown(_ key: KeyInput) -> Bool {
        guard key.modifiers.isEmpty else {
            return false
        }

        let height = bounds.size.height

        switch key.key {
        case .up:
            moveSelection(by: -1)
            return true

        case .down:
            moveSelection(by: 1)
            return true

        case .pageUp:
            moveSelection(by: -max(1, height - 1))
            return true

        case .pageDown:
            moveSelection(by: max(1, height - 1))
            return true

        case .home:
            moveSelection(to: 0)
            return true

        case .end:
            moveSelection(to: items.count - 1)
            return true

        case .enter:
            if let selected = navigation.selectedIndex {
                onActivate(selected)
            }

            return true

        default:
            return false
        }
    }

    /// A settled click selects (and activates on a double); the wheel scrolls
    /// without moving the selection.
    ///
    /// - Parameter mouse: Decoded mouse event, position in local coordinates.
    /// - Returns: `true` when the view consumed the event.
    public override func mouseEvent(_ mouse: MouseInput) -> Bool {
        let height = bounds.size.height
        let overflow = items.count > height && bounds.size.width > 1

        switch mouse.action {
        case .press where mouse.button == .left:
            // Only the scrollbar acts on the raw press: drag the thumb, or click
            // the track to page toward the click. A row's select/activate waits
            // for the debounced `.click`, so a double-click never runs the
            // single-click (selection) action ahead of the open.
            if overflow, mouse.position.x == bounds.size.width - 1 {
                return pressScrollbar(atRow: mouse.position.y, height: height)
            }

            return true   // consume; the settled click does the work

        case .click:
            // The scrollbar column never selects.
            if overflow, mouse.position.x == bounds.size.width - 1 {
                return false
            }

            let index = navigation.scrollOffset + mouse.position.y

            guard index < items.count else {
                return false
            }

            if mouse.clickCount >= 2 {
                // A double is ONLY the double action: the highlight moves
                // silently, so the single-click callback never fires alongside
                // the activation.
                select(index)
                onActivate(index)
            } else {
                moveSelection(to: index)
            }

            return true

        case .drag where scrollbarGrab != nil:
            dragScrollbar(toRow: mouse.position.y, height: height)
            return true

        case .release where scrollbarGrab != nil:
            scrollbarGrab = nil
            return true

        case .scrollUp:
            navigation.scroll(by: -1, height: height)
            setNeedsDisplay()
            return true

        case .scrollDown:
            navigation.scroll(by: 1, height: height)
            setNeedsDisplay()
            return true

        default:
            return false
        }
    }

    // Press on the scrollbar: an arrow steps, the track pages, the thumb
    // starts a drag. All three come from the shared run.
    private func pressScrollbar(atRow row: Int, height: Int) -> Bool {
        let run = scrollbarRun(height: height)
        navigation.scrollOffset = clampedOffset(run.offset(forPress: row, grab: &scrollbarGrab), height: height)
        setNeedsDisplay()
        return true
    }

    // Drag maps the thumb's top row to a proportional scroll offset.
    private func dragScrollbar(toRow row: Int, height: Int) {
        let run = scrollbarRun(height: height)
        let target = run.offset(forThumbStart: row - (scrollbarGrab ?? 0))

        navigation.scrollOffset = clampedOffset(target, height: height)
        setNeedsDisplay()
    }

    private func clampedOffset(_ offset: Int, height: Int) -> Int {
        min(max(0, offset), max(0, items.count - height))
    }

    private func moveSelection(by offset: Int) {
        guard navigation.move(by: offset) else {
            return
        }

        selectionDidChange()
    }

    private func moveSelection(to index: Int) {
        guard navigation.select(index) else {
            return
        }

        selectionDidChange()
    }

    private func selectionDidChange() {
        navigation.ensureSelectionVisible(height: bounds.size.height)
        setNeedsDisplay()
        onSelectionChanged(navigation.selectedIndex)
    }
}
