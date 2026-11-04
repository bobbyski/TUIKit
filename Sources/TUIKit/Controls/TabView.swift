// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

/// Folder-tab container: a tab bar that selects which content view is shown
/// below it.
///
/// ```text
///   ┌ Files ┐ Edit    TUIView        + ← tab bar (row 0); "Files" selected
///   ─────────────────────────         ← separator (row 1)
///   │ the selected tab's content      ← content area (rows 2+)
///   │ view fills this region          │
/// ```
///
/// Each tab owns a content view. Only the selected tab's content is visible
/// and laid out; the others are hidden (so their focusable controls drop out
/// of the Tab order automatically). Left/Right arrows switch tabs when the
/// tab bar has focus, and clicking a tab title selects it.
///
/// ```swift
/// let tabs = TabView()
/// tabs.addTab("Files", content: fileList)
/// tabs.addTab("Edit", content: editor)
/// tabs.onSelectionChanged = { index in print("showing tab \(index)") }
/// ```
@MainActor
public final class TabView: TUIView {
    /// One tab: a title and the content shown when it is selected.
    private struct Tab {
        let title: String
        let content: TUIView
    }

    private var tabs: [Tab] = []

    /// Index of the selected tab.
    public private(set) var selectedIndex = 0

    /// Called when the selected tab changes.
    public var onSelectionChanged: (Int) -> Void = { _ in }

    /// When `true`, each tab shows a `✕` close affordance; clicking it removes
    /// the tab and fires `onTabClosed`.
    public var tabsClosable = false {
        didSet {
            if tabsClosable != oldValue {
                setNeedsLayout()
                setNeedsDisplay()
            }
        }
    }

    /// Called with a tab's index just after it is closed via its `✕`.
    public var onTabClosed: (Int) -> Void = { _ in }

    /// When `true`, a `+` sits at the right end of the bar; clicking it fires
    /// `onNewTab`.
    public var showsNewTabButton = false {
        didSet {
            if showsNewTabButton != oldValue {
                setNeedsDisplay()
            }
        }
    }

    /// Called when the `+` is clicked. The tab bar adds nothing itself: what a
    /// new tab *contains* is the owner's to decide.
    public var onNewTab: () -> Void = {}

    /// Columns the `+` occupies: one space either side of the glyph.
    private static let newTabWidth = 3

    /// Rows reserved for the tab bar (titles + separator).
    public let tabBarHeight = 2

    // The separator under the titles is a real connected Divider, so an
    // enclosing Panel welds it into its border with ├ ┤ tees.
    private let separator = Divider(axis: .horizontal)

    /// Creates an empty tab view.
    public init() {
        super.init(frame: .zero)
        addSubview(separator)
    }

    /// Number of tabs.
    public var tabCount: Int {
        tabs.count
    }

    /// Adds a tab.
    ///
    /// - Parameters:
    ///   - title: Tab title shown in the bar.
    ///   - content: TUIView shown in the content area when the tab is selected.
    public func addTab(_ title: String, content: TUIView) {
        tabs.append(Tab(title: title, content: content))
        addSubview(content)
        updateVisibility()
        setNeedsLayout()
    }

    /// Replaces a tab's title and content in place, keeping its position and
    /// (when it is the selected tab) its selection.
    ///
    /// Handy for a "reuse the current tab" flow — e.g. a file browser where a
    /// single click retitles and refills the open tab, and only a new-tab
    /// gesture calls `addTab`.
    ///
    /// - Parameters:
    ///   - index: Tab to replace. Out-of-range indices are ignored.
    ///   - title: New tab title.
    ///   - content: New content view.
    public func setTab(at index: Int, title: String, content: TUIView) {
        guard tabs.indices.contains(index) else {
            return
        }

        tabs[index].content.removeFromSuperview()
        tabs[index] = Tab(title: title, content: content)
        addSubview(content)
        updateVisibility()
        setNeedsLayout()
        setNeedsDisplay()
    }

    /// Removes a tab, detaching its content. The selection shifts to stay on
    /// the same tab where possible (or the nearest one).
    ///
    /// - Parameter index: Tab to remove. Out-of-range indices are ignored.
    public func removeTab(at index: Int) {
        guard tabs.indices.contains(index) else {
            return
        }

        tabs[index].content.removeFromSuperview()
        tabs.remove(at: index)

        if tabs.isEmpty {
            selectedIndex = 0
        } else if index < selectedIndex {
            selectedIndex -= 1
        } else if index == selectedIndex {
            selectedIndex = min(selectedIndex, tabs.count - 1)
        }

        updateVisibility()
        setNeedsLayout()
        setNeedsDisplay()
    }

    /// Title of a tab.
    ///
    /// - Parameter index: Tab index.
    /// - Returns: The title, or `nil` when out of range.
    public func title(at index: Int) -> String? {
        tabs.indices.contains(index) ? tabs[index].title : nil
    }

    /// Content view of a tab.
    ///
    /// - Parameter index: Tab index.
    /// - Returns: The content view, or `nil` when out of range.
    public func content(at index: Int) -> TUIView? {
        tabs.indices.contains(index) ? tabs[index].content : nil
    }

    /// Selects a tab, showing its content and hiding the others.
    ///
    /// - Parameters:
    ///   - index: Tab to select.
    ///   - notify: Whether `onSelectionChanged` fires. Defaults to silent.
    public func select(_ index: Int, notify: Bool = false) {
        guard tabs.indices.contains(index), index != selectedIndex else {
            return
        }

        selectedIndex = index
        // Visibility is part of selection state, so update it now (a focus
        // query right after select must be correct); the frame is positioned
        // in the deferred layout pass.
        updateVisibility()
        setNeedsLayout()
        setNeedsDisplay()

        if notify {
            onSelectionChanged(index)
        }
    }

    /// Tab views take keyboard focus for tab switching.
    public override var acceptsFirstResponder: Bool {
        !tabs.isEmpty
    }

    /// Positions the separator and the selected content.
    public override func layoutSubviews() {
        updateVisibility()

        separator.frame = Rect(x: 0, y: 1, width: bounds.size.width, height: 1)

        let contentRect = Rect(
            x: 0,
            y: tabBarHeight,
            width: bounds.size.width,
            height: max(0, bounds.size.height - tabBarHeight)
        )

        for (index, tab) in tabs.enumerated() where index == selectedIndex {
            tab.content.frame = contentRect
        }
    }

    // Shows only the selected tab's content. Called eagerly on selection so
    // visibility (and therefore focus order) is always current.
    private func updateVisibility() {
        for (index, tab) in tabs.enumerated() {
            tab.content.isHidden = index != selectedIndex
        }
    }

    /// Draws the tab bar and separator.
    ///
    /// - Parameter painter: Clipped, translated surface for this view.
    public override func draw(_ painter: Painter) {
        let theme = effectiveTheme
        var x = 0

        for (index, tab) in tabs.enumerated() {
            let label = self.label(for: tab)
            let isSelected = index == selectedIndex
            var style: CellStyle

            if isSelected {
                style = theme.selection

                if isFirstResponder {
                    style.flags.insert(.bold)
                }
            } else {
                style = theme.placeholder
            }

            painter.write(label, at: Point(x: x, y: 0), style: style)
            x += DisplayWidth.of(label) + 1
        }

        guard showsNewTabButton else {
            return
        }

        // Pinned to the right end rather than trailing the last tab, so it
        // stops moving as tabs open and close — a control that walks around
        // under the pointer is a control you miss.
        painter.write(
            " + ",
            at: Point(x: max(x, bounds.size.width - Self.newTabWidth), y: 0),
            style: theme.placeholder
        )
    }

    // A tab's bar label: ` title ` plus a `×` close affordance when closable.
    // The glyph is `×` (U+00D7), which is single-width — the cell model is one
    // column per character, so a double-width glyph (e.g. `✕` U+2715) would
    // render two columns and drift every tab after it out of hit-test range.
    private func label(for tab: Tab) -> String {
        tabsClosable ? " \(tab.title) × " : " \(tab.title) "
    }

    /// Left/Right switch tabs.
    ///
    /// - Parameter key: Decoded key input.
    /// - Returns: `true` when the view consumed the key.
    public override func keyDown(_ key: KeyInput) -> Bool {
        guard key.modifiers.isEmpty, !tabs.isEmpty else {
            return false
        }

        switch key.key {
        case .left:
            switchTab(by: -1)
            return true

        case .right:
            switchTab(by: 1)
            return true

        default:
            return false
        }
    }

    /// Click on a tab title selects it; click its `×` closes it.
    ///
    /// - Parameter mouse: Decoded mouse event, position in local coordinates.
    /// - Returns: `true` when the view consumed the event.
    public override func mouseEvent(_ mouse: MouseInput) -> Bool {
        guard mouse.action == .press, mouse.button == .left, mouse.position.y == 0 else {
            return false
        }

        if showsNewTabButton, mouse.position.x >= bounds.size.width - Self.newTabWidth {
            onNewTab()
            return true
        }

        var start = 0

        for (index, tab) in tabs.enumerated() {
            let width = label(for: tab).count

            if mouse.position.x >= start, mouse.position.x < start + width {
                // The `×` is the second-to-last cell; accept it and the
                // trailing space so the whole right end of the tab closes.
                if tabsClosable, mouse.position.x >= start + width - 2 {
                    removeTab(at: index)
                    onTabClosed(index)
                } else {
                    select(index, notify: true)
                }

                return true
            }

            start += width + 1
        }

        return false
    }

    // MARK: - Geometry

    private func switchTab(by offset: Int) {
        let next = min(max(0, selectedIndex + offset), tabs.count - 1)
        select(next, notify: true)
    }
}
