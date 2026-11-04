// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

/// One entry in a `Menu`: a title, an optional hot key, and an action.
@MainActor
public final class MenuItem {
    /// Text shown for the item.
    public var title: String

    /// Key that activates the item from anywhere (via the hot-key pass).
    public var keyEquivalent: KeyInput?

    /// Disabled items render dim and cannot be activated.
    public var isEnabled = true

    /// Whether the item is a separator line.
    public let isSeparator: Bool

    /// Called when the item activates.
    public var action: () -> Void

    /// A nested menu this item opens instead of acting.
    ///
    /// An item has one or the other: a submenu item's `action` is never
    /// called, because opening the child IS what activating it does.
    public var submenu: Menu?

    /// A check mark beside the title (ActiveUI's `AUIMenuItem.state`).
    public enum State: Sendable {
        /// Unchecked (`off`), checked (`on`, a check mark) or partly checked (`mixed`, a dash).
        case off, on, mixed
    }

    /// Whether the item is checked. A dropdown makes room for the mark only
    /// when one of its items uses it.
    public var state = State.off

    /// Creates an item.
    ///
    /// - Parameters:
    ///   - title: Text shown for the item.
    ///   - keyEquivalent: Key that activates it from anywhere.
    ///   - action: Called when the item activates.
    public init(_ title: String, keyEquivalent: KeyInput? = nil, action: @escaping () -> Void = {}) {
        self.title = title
        self.keyEquivalent = keyEquivalent
        self.isSeparator = false
        self.action = action
    }

    private init(separator: Bool) {
        self.title = ""
        self.isSeparator = separator
        self.action = {}
    }

    /// Creates a separator line.
    ///
    /// - Returns: A separator item; it has no title and does nothing.
    public static func separator() -> MenuItem {
        MenuItem(separator: true)
    }
}

/// A titled list of `MenuItem`s owned by a `MenuBar`.
@MainActor
public final class Menu {
    /// Title shown in the menu bar.
    public var title: String

    /// Items in display order.
    public private(set) var items: [MenuItem] = []

    /// Creates a menu.
    ///
    /// - Parameter title: Title shown in the menu bar.
    public init(_ title: String) {
        self.title = title
    }

    /// Appends an item.
    ///
    /// - Parameters:
    ///   - title: Item text.
    ///   - keyEquivalent: Key that activates it from anywhere.
    ///   - action: Called when the item activates.
    /// - Returns: The created item.
    @discardableResult
    public func addItem(
        _ title: String,
        keyEquivalent: KeyInput? = nil,
        action: @escaping () -> Void = {}
    ) -> MenuItem {
        let item = MenuItem(title, keyEquivalent: keyEquivalent, action: action)
        items.append(item)
        return item
    }

    /// Appends an item built elsewhere — one carrying a submenu, a disabled
    /// state, or anything else the title-and-action form cannot say.
    ///
    /// This is the seam a declarative menu builder needs: it assembles real
    /// `MenuItem`s (and whole submenus) first and hands them over.
    ///
    /// - Parameter item: The item to append.
    public func addItem(_ item: MenuItem) {
        items.append(item)
    }

    /// Appends an item that opens a nested menu, and returns the child so it
    /// can be filled in place:
    ///
    /// ```swift
    /// let themes = menu.addSubmenu("&Theme")
    /// for (name, theme) in Theme.builtIn {
    ///     themes.addItem(name) { apply(theme) }
    /// }
    /// ```
    ///
    /// Submenus exist for exactly this: a list that would otherwise bury
    /// the commands around it. A dozen theme names in a View menu means
    /// every other item in that menu is below a fold.
    ///
    /// - Parameter title: The item's text; a `▸` is drawn after it.
    /// - Returns: The new child menu, still empty.
    @discardableResult
    public func addSubmenu(_ title: String) -> Menu {
        let child = Menu(title)
        let item = MenuItem(title)
        item.submenu = child
        items.append(item)
        return child
    }

    /// Appends a separator line.
    public func addSeparator() {
        items.append(.separator())
    }

    /// Called just before a dropdown reads this menu — opened from the bar,
    /// as a context menu, or as a submenu. The place to rebuild a menu whose
    /// enabled states, check marks or items follow live state, as AppKit's
    /// `menuWillOpen` is.
    public var onWillOpen: (() -> Void)?

    /// Removes every item.
    ///
    /// The dynamic-menu primitive: menus whose contents track live state
    /// (open windows, recent files) clear and rebuild before the next open —
    /// dropdowns read `items` at open time, so a rebuild any time earlier
    /// just works.
    public func removeAllItems() {
        items.removeAll()
    }
}

/// Horizontal menu bar with dropdown menus.
///
/// ```text
///    File  Edit  TUIView          ← the bar (one row)
///   ┌────────────┐
///   │ Open    ^O │             ← dropdown while a menu is open
///   │ Save    ^S │
///   │ ────────── │
///   │ Quit    ^Q │
///   └────────────┘
/// ```
///
/// Interaction: focus the bar and use `←`/`→` to highlight a menu,
/// Return/`↓` to open it; inside a dropdown `↑`/`↓` move (skipping
/// separators and disabled items), `←`/`→` slide to the neighboring menu,
/// Return activates, Esc closes. Clicking a title toggles its menu and
/// clicking an item activates it. Item `keyEquivalent`s fire from anywhere
/// in the window through the hot-key pass — the menu need not be open.
///
/// Place the bar directly in a window (typically anchored to the top row);
/// the dropdown is attached to the bar's superview, so a deeply nested bar
/// would have its dropdown clipped by that container.
@MainActor
public final class MenuBar: TUIView {
    /// Menus in bar order.
    public private(set) var menus: [Menu] = []

    /// Whether a dropdown is currently open.
    public var isMenuOpen: Bool {
        dropdown != nil
    }

    // Highlighted bar title.
    private var selectedMenuIndex = 0

    // Whether the bar is in active menu navigation. A freshly focused bar
    // (Tab, or a programmatic focus at launch) is idle: no title highlights
    // until the user engages it with an arrow, Return/Down, or a click. The
    // first navigation key enters this mode; losing focus or Esc leaves it.
    private var isActive = false

    // Open dropdown, when any.
    private var dropdown: MenuDropdown?

    // The open child dropdown, when a submenu row was activated. One level:
    // a menu that needs two is a menu that needs rethinking, and the depth
    // would cost placement and focus rules nothing has asked for.
    private var childDropdown: MenuDropdown?

    /// Creates an empty menu bar.
    public init() {
        super.init(frame: .zero)
    }

    /// Appends a menu.
    ///
    /// - Parameter menu: Menu to append.
    public func addMenu(_ menu: Menu) {
        menus.append(menu)
        superview?.setNeedsLayout()
        setNeedsDisplay()
    }

    /// One row at the width of all titles (mnemonic `&` markers don't count).
    public override var intrinsicContentSize: Size? {
        Size(width: menus.reduce(0) { $0 + DisplayWidth.of(Accelerator($1.title).display) + 2 }, height: 1)
    }

    /// Menu bars take keyboard focus.
    public override var acceptsFirstResponder: Bool {
        true
    }

    /// Draws the bar in the theme's `header` (chrome) slot, then the titles;
    /// the highlighted one lights up while focused or open.
    ///
    /// - Parameter painter: Clipped, translated surface for this view.
    public override func draw(_ painter: Painter) {
        let theme = effectiveTheme

        // The whole bar wears the header slot (e.g. the Borland gray menu bar),
        // so it reads as one strip of chrome rather than window content —
        // and under a translucent theme it is drawn MORE opaque than the
        // windows below it, for the same reason.
        painter.fill(bounds, with: TerminalCell(character: " ", style: theme.header))

        var x = 0

        for (index, menu) in menus.enumerated() {
            var style = theme.header

            if index == selectedMenuIndex, (isFirstResponder && isActive) || isMenuOpen {
                style = theme.selection

                if isMenuOpen {
                    style.flags.insert(.bold)
                }
            }

            let accelerator = Accelerator(menu.title)
            painter.write(" \(accelerator.display) ", at: Point(x: x, y: 0), style: style)

            if let mnemonic = accelerator.index {
                painter.set(
                    TerminalCell(character: Array(accelerator.display)[mnemonic], style: theme.accelerator(over: style)),
                    at: Point(x: x + 1 + mnemonic, y: 0)
                )
            }

            x += DisplayWidth.of(accelerator.display) + 2
        }
    }

    /// `←`/`→` highlight, Return/`↓` open, Esc leaves menu navigation.
    ///
    /// The first navigation key on a freshly focused bar only enters menu
    /// mode (lighting up the current title); the next one moves.
    ///
    /// - Parameter key: Decoded key input.
    /// - Returns: `true` when the view consumed the key.
    public override func keyDown(_ key: KeyInput) -> Bool {
        guard key.modifiers.isEmpty, !menus.isEmpty else {
            return false
        }

        switch key.key {
        case .left:
            if enterMenuModeIfNeeded() {
                return true
            }

            selectMenu(selectedMenuIndex - 1)
            return true

        case .right:
            if enterMenuModeIfNeeded() {
                return true
            }

            selectMenu(selectedMenuIndex + 1)
            return true

        case .enter, .down:
            isActive = true
            openMenu(at: selectedMenuIndex)
            return true

        case .escape where isActive:
            isActive = false
            setNeedsDisplay()
            return true

        default:
            return false
        }
    }

    /// Leaving focus ends menu navigation, so the bar goes idle.
    public override func didResignFirstResponder() {
        if isActive {
            isActive = false
            setNeedsDisplay()
        }
    }

    // Enters menu navigation on the first key; returns whether it just did
    // (so the caller stops rather than also moving the highlight).
    private func enterMenuModeIfNeeded() -> Bool {
        guard !isActive else {
            return false
        }

        isActive = true
        setNeedsDisplay()
        return true
    }

    /// Item key equivalents — and menu-title mnemonics (Alt+letter) — fire from
    /// anywhere in the window.
    ///
    /// - Parameter key: Decoded key input.
    /// - Returns: `true` when the view consumed the key.
    public override func handleHotKey(_ key: KeyInput) -> Bool {
        // Alt+letter opens the matching menu (Alt+F → File).
        for (index, menu) in menus.enumerated() where Accelerator(menu.title).matches(key) {
            isActive = true
            openMenu(at: index)
            return true
        }

        for menu in menus {
            for item in menu.items where item.keyEquivalent == key {
                guard item.isEnabled, !item.isSeparator else {
                    continue
                }

                item.action()
                return true
            }
        }

        return false
    }

    /// Clicking a title toggles its menu.
    ///
    /// - Parameter mouse: Decoded mouse event, position in local coordinates.
    /// - Returns: `true` when the view consumed the event.
    public override func mouseEvent(_ mouse: MouseInput) -> Bool {
        guard mouse.action == .press, mouse.button == .left else {
            return false
        }

        guard let index = menuIndex(at: mouse.position.x) else {
            return false
        }

        if isMenuOpen, index == selectedMenuIndex {
            closeMenu()
        } else {
            openMenu(at: index)
        }

        return true
    }

    // MARK: - Dropdown management

    /// Opens one menu's dropdown (closing any other).
    ///
    /// - Parameter index: Menu to open.
    public func openMenu(at index: Int) {
        guard menus.indices.contains(index), let superview else {
            return
        }

        closeMenu()
        selectedMenuIndex = index

        let view = MenuDropdown(menu: menus[index])

        view.onActivate = { [weak self] item in
            self?.isActive = false   // activating an item exits menu mode
            self?.closeMenu()
            item.action()
        }

        view.onClose = { [weak self] in
            self?.closeMenu()
        }

        view.onSwitchMenu = { [weak self] direction in
            guard let self else {
                return
            }

            let count = self.menus.count
            self.openMenu(at: ((self.selectedMenuIndex + direction) % count + count) % count)
        }

        view.onOpenSubmenu = { [weak self, weak view] item, row in
            guard let self, let view, let submenu = item.submenu else {
                return
            }

            self.openSubmenu(submenu, besideRow: row, of: view)
        }

        let size = view.intrinsicContentSize ?? Size(width: 10, height: 4)
        view.frame = Rect(
            origin: frame.origin + Point(x: titleStart(of: index), y: 1),
            size: size
        )

        superview.addSubview(view)
        dropdown = view
        owningWindow?.makeFirstResponder(view)
        setNeedsDisplay()
    }

    // Opens a child dropdown to the RIGHT of the row that owns it, flipping
    // to the left when there is no room — the parent is already at the right
    // edge often enough that a child hanging off the screen is the common
    // case, not the exotic one.
    private func openSubmenu(_ submenu: Menu, besideRow row: Int, of parent: MenuDropdown) {
        guard let superview else {
            return
        }

        closeSubmenu()

        let view = MenuDropdown(menu: submenu)

        view.onActivate = { [weak self] item in
            self?.isActive = false
            self?.closeMenu()
            item.action()
        }

        // Esc or Left in a child closes only the child, leaving the parent
        // open — the whole reason to cascade rather than replace.
        view.onClose = { [weak self] in
            self?.closeSubmenu()
        }

        view.onSwitchMenu = { [weak self] direction in
            if direction < 0 {
                self?.closeSubmenu()
            }
        }

        let size = view.intrinsicContentSize ?? Size(width: 10, height: 4)
        let available = superview.bounds.size.width
        let parentRight = parent.frame.minX + parent.frame.size.width
        let x = parentRight + size.width <= available
            ? parentRight - 1                     // overlap the shared border
            : max(0, parent.frame.minX - size.width + 1)

        view.frame = Rect(
            origin: Point(x: x, y: parent.frame.minY + row),
            size: size
        )

        superview.addSubview(view)
        childDropdown = view

        // The hand-off below is a resign for the parent; without this it
        // would read it as a click elsewhere and close the whole cascade.
        parent.closesOnResign = false
        owningWindow?.makeFirstResponder(view)
        parent.closesOnResign = true
        setNeedsDisplay()
    }

    // Closes the child, handing focus back to its parent so the cascade
    // unwinds one level at a time.
    private func closeSubmenu() {
        guard let child = childDropdown else {
            return
        }

        let window = owningWindow
        let childHadFocus = window?.firstResponder === child

        childDropdown = nil
        child.removeFromSuperview()

        if childHadFocus, let dropdown {
            // Same hand-off in reverse: the CHILD is resigning, and it has
            // already been removed, so nothing should read this as a
            // dismissal either.
            dropdown.closesOnResign = false
            window?.makeFirstResponder(dropdown)
            dropdown.closesOnResign = true
        }

        setNeedsDisplay()
    }

    /// Closes the open dropdown, returning focus to the bar when the
    /// dropdown still held it; an outside click's new focus stands.
    public func closeMenu() {
        guard let dropdown else {
            return
        }

        let window = owningWindow
        let dropdownHadFocus = window?.firstResponder === dropdown

        closeSubmenu()
        self.dropdown = nil
        dropdown.removeFromSuperview()

        if dropdownHadFocus {
            window?.makeFirstResponder(self)
        }

        setNeedsDisplay()
    }

    // Wraps and re-highlights (moving the open menu along when open).
    private func selectMenu(_ index: Int) {
        let count = menus.count
        let wrapped = ((index % count) + count) % count

        if isMenuOpen {
            openMenu(at: wrapped)
        } else {
            selectedMenuIndex = wrapped
            setNeedsDisplay()
        }
    }

    // Leading x of a title run.
    private func titleStart(of index: Int) -> Int {
        menus.prefix(index).reduce(0) { $0 + DisplayWidth.of(Accelerator($1.title).display) + 2 }
    }

    // Menu whose title run contains an x position.
    private func menuIndex(at x: Int) -> Int? {
        var start = 0

        for (index, menu) in menus.enumerated() {
            let width = DisplayWidth.of(Accelerator(menu.title).display) + 2

            if x >= start && x < start + width {
                return index
            }

            start += width
        }

        return nil
    }

}

/// The open menu's dropdown list (framework-internal).
@MainActor
final class MenuDropdown: TUIView {
    var onActivate: (MenuItem) -> Void = { _ in }
    var onClose: () -> Void = {}
    var onSwitchMenu: (Int) -> Void = { _ in }

    /// Opens a child dropdown for an item's submenu: (item, row within this
    /// dropdown). The bar owns the placement, because only it knows what the
    /// dropdowns are attached to.
    var onOpenSubmenu: (MenuItem, Int) -> Void = { _, _ in }

    private let menu: Menu
    private var highlightedIndex: Int

    init(menu: Menu) {
        // Every way a menu opens builds one of these first, so this is the
        // one place the menu hears it is about to be read.
        menu.onWillOpen?()
        self.menu = menu
        self.highlightedIndex = menu.items.firstIndex { $0.isEnabled && !$0.isSeparator } ?? 0
        super.init(frame: .zero)

        // Floating chrome: a dropdown popped over a blue content window
        // must wear the MENU surface (opaque, single border), not dissolve
        // into whatever it covers.
        themeContext = .menus
    }

    override var acceptsFirstResponder: Bool {
        true
    }

    /// A dropdown is a transient overlay: a press outside it dismisses it,
    /// even one that lands on the desktop or another window.
    override var dismissesOnOutsidePress: Bool {
        true
    }

    /// Whether losing focus should be treated as a dismissal.
    ///
    /// Off while this dropdown has a CHILD open: handing focus to the child
    /// is a resign, and treating it as "the user clicked elsewhere" closed
    /// the whole cascade the instant it opened. That was the first bug the
    /// submenu tests caught, and it is invisible without them — the child
    /// appeared and vanished within one frame.
    var closesOnResign = true

    /// Losing focus closes the menu — so a click anywhere else dismisses
    /// it without the click being lost.
    override func didResignFirstResponder() {
        guard closesOnResign else {
            return
        }

        onClose()
    }

    override var intrinsicContentSize: Size? {
        let widest = menu.items.map {
            // A submenu row shows "▸" where a key hint would go, so it costs
            // the same two cells rather than a special case in the layout.
            DisplayWidth.of(Accelerator($0.title).display) + DisplayWidth.of(Self.hint(for: $0.keyEquivalent))
                + ($0.submenu == nil ? 0 : 2) + 2
        }.max() ?? 4
        return Size(width: widest + markWidth + 4, height: menu.items.count + 2)
    }

    // Two cells for "✓ " when any item is checked, so the titles line up;
    // none when no item is.
    private var markWidth: Int {
        menu.items.contains { $0.state != .off } ? 2 : 0
    }

    override func draw(_ painter: Painter) {
        let theme = effectiveTheme

        painter.fill(bounds, with: .blank)
        painter.drawBox(bounds, style: theme.border, border: theme.borderStyle)

        let innerWidth = max(0, bounds.size.width - 4 - markWidth)

        for (index, item) in menu.items.enumerated() {
            let y = index + 1

            if item.isSeparator {
                // A full-width interior line welded into both side borders with
                // tees (├───┤), so the separator connects to the menu frame.
                let line = theme.dividerStyle.characters?.horizontal ?? "─"
                painter.write(String(repeating: line, count: bounds.size.width), at: Point(x: 0, y: y), style: theme.border)

                if let left = theme.borderStyle.tee(.left, nub: theme.dividerStyle) {
                    painter.set(TerminalCell(character: left, style: theme.border), at: Point(x: 0, y: y))
                }
                if let right = theme.borderStyle.tee(.right, nub: theme.dividerStyle) {
                    painter.set(TerminalCell(character: right, style: theme.border), at: Point(x: bounds.size.width - 1, y: y))
                }
                continue
            }

            var style = CellStyle()

            if !item.isEnabled {
                style = theme.placeholder
            } else if index == highlightedIndex {
                style = theme.selection
            }

            let accelerator = Accelerator(item.title)
            let hint = item.submenu == nil ? Self.hint(for: item.keyEquivalent) : "▸"
            let title = Label.truncated(accelerator.display, width: max(0, innerWidth - DisplayWidth.of(hint)))
            let padding = max(0, innerWidth - DisplayWidth.of(title) - DisplayWidth.of(hint))
            let mark: String
            switch item.state {
            case .on: mark = "✓ "
            case .mixed: mark = "– "
            case .off: mark = markWidth > 0 ? "  " : ""
            }
            let line = " " + mark + title + String(repeating: " ", count: padding) + hint + " "

            painter.write(line, at: Point(x: 1, y: y), style: style)

            // Red mnemonic letter, unless the row is disabled (stays dim). The
            // line is drawn at x=1 with one leading space, so the title starts
            // at column 2.
            if item.isEnabled, let mnemonic = accelerator.index, mnemonic < title.count {
                painter.set(
                    TerminalCell(character: Array(title)[mnemonic], style: theme.accelerator(over: style)),
                    at: Point(x: 2 + markWidth + mnemonic, y: y)
                )
            }
        }
    }

    override func keyDown(_ key: KeyInput) -> Bool {
        // A mnemonic letter activates its item directly (bare in an open menu,
        // the Turbo way — or Alt+letter).
        if key.modifiers.isEmpty || key.modifiers == .alt,
           case .character(let character) = key.key {
            let letter = Character(character.lowercased())

            for (index, item) in menu.items.enumerated()
            where item.isEnabled && !item.isSeparator && Accelerator(item.title).key == letter {
                activate(at: index)
                return true
            }
        }

        guard key.modifiers.isEmpty else {
            return false
        }

        switch key.key {
        case .up:
            moveHighlight(by: -1)
            return true

        case .down:
            moveHighlight(by: 1)
            return true

        case .left:
            onSwitchMenu(-1)
            return true

        case .right:
            // Right opens a child when there is one — the standard cascade —
            // and otherwise walks to the next menu on the bar.
            if menu.items.indices.contains(highlightedIndex),
               menu.items[highlightedIndex].submenu != nil {
                activate(at: highlightedIndex)
            } else {
                onSwitchMenu(1)
            }

            return true

        case .enter:
            activate(at: highlightedIndex)
            return true

        case .escape:
            onClose()
            return true

        default:
            return false
        }
    }

    override func mouseEvent(_ mouse: MouseInput) -> Bool {
        guard mouse.action == .press, mouse.button == .left else {
            return false
        }

        activate(at: mouse.position.y - 1)
        return true
    }

    // MARK: - Internals

    private func activate(at index: Int) {
        guard menu.items.indices.contains(index) else {
            return
        }

        let item = menu.items[index]

        guard item.isEnabled, !item.isSeparator else {
            return
        }

        // A submenu item has no action: opening the child IS what activating
        // it does.
        if item.submenu != nil {
            onOpenSubmenu(item, index)
            return
        }

        onActivate(item)
    }

    // Moves the highlight, skipping separators and disabled items.
    private func moveHighlight(by offset: Int) {
        let count = menu.items.count

        guard count > 0 else {
            return
        }

        var index = highlightedIndex

        for _ in 0..<count {
            index = ((index + offset) % count + count) % count
            let item = menu.items[index]

            if item.isEnabled, !item.isSeparator {
                highlightedIndex = index
                setNeedsDisplay()
                return
            }
        }
    }

    // Compact key-equivalent display: ^S, ⌥X, F5, ⇧Tab, plain characters.
    static func hint(for key: KeyInput?) -> String {
        guard let key else {
            return ""
        }

        var text = ""

        if key.modifiers.contains(.control) {
            text += "^"
        }

        if key.modifiers.contains(.alt) {
            text += "⌥"
        }

        if key.modifiers.contains(.shift) {
            text += "⇧"
        }

        switch key.key {
        case .character(let character):
            text += String(character).uppercased()

        case .function(let number):
            text += "F\(number)"

        case .enter:
            text += "↵"

        case .tab:
            text += "⇥"

        case .escape:
            text += "esc"

        default:
            text += ""
        }

        return text
    }
}
