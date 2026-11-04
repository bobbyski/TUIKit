// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

/// Where a window is drawn among the others (ActiveUI R19).
///
/// Higher levels draw above lower ones whatever has the keys; within a level
/// the most recently raised window is on top. The numbers are AppKit's, so a
/// host mapping `NSWindow.Level` keeps its order.
public struct WindowLevel: RawRepresentable, Comparable, Hashable, Sendable {
    public var rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    /// An ordinary window.
    public static let normal = WindowLevel(rawValue: 0)
    /// Palettes and inspectors that stay above the document being worked on.
    public static let floating = WindowLevel(rawValue: 3)
    /// A dialog: above documents and palettes alike.
    public static let modalPanel = WindowLevel(rawValue: 8)
    /// Bars that belong to the screen rather than to a window.
    public static let statusBar = WindowLevel(rawValue: 25)

    public static func < (lhs: WindowLevel, rhs: WindowLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Top-level view that owns keyboard focus and input routing — a focus scope.
///
/// Windows are the focus scopes of TUIKit: they track the first responder,
/// own the tab order, and route input to their subtree. Views never manage
/// focus themselves; they accept it (`acceptsFirstResponder`) and react to
/// it (`didBecomeFirstResponder` / `didResignFirstResponder`).
///
/// Key routing order, AppKit-flavored:
///
/// ```text
///   1. hot keys      depth-first handleHotKey (accelerators)
///   2. focused chain first responder keyDown, bubbling up superviews
///   3. focus keys    Tab / Shift+Tab traversal (if not consumed above)
///   4. cold keys     depth-first handleColdKey (fallbacks)
/// ```
///
/// Mouse events hit-test to the deepest visible view, arrive in that view's
/// local coordinates, focus it on press when it accepts focus, and bubble up
/// the superview chain until consumed. The view that consumes a left press
/// captures the gesture: the following drags and the release go straight to
/// it (in its local coordinates), wherever the pointer moves.
///
/// Window chrome (title bars, borders, dragging) is a later phase; this
/// class is the focus/routing scope.
@MainActor
open class Window: TUIView {
    /// The application that presented this window, when any.
    ///
    /// Set by `App.present(_:)`. Views reach app services (the pasteboard,
    /// timers) through `owningWindow?.app` instead of globals.
    public internal(set) weak var app: App?

    /// The view holding keyboard focus, when any.
    public private(set) var firstResponder: TUIView?

    /// Whether the window should track the screen size.
    ///
    /// Set automatically when a window is presented with a zero frame.
    public var fillsScreen = false

    /// Whether the window captures all input while it is key.
    ///
    /// While a modal window is key, clicks outside it are swallowed (the
    /// classic dialog rule). Non-modal windows participate in
    /// click-to-activate: pressing another window raises it and makes it
    /// key. `Dialog` is modal by default; plain windows are not.
    public var isModal = false

    /// Makes the window transient, as a popover is: while it is key, a left
    /// press that lands outside it calls this — usually to dismiss it — and
    /// the press then goes on to wherever it points, the way a press outside
    /// an open menu does. `nil` (the default) leaves presses alone.
    public var onPressOutside: (() -> Void)?

    /// Called when this window becomes the key window: presented, raised by
    /// a click or `activate`, or uncovered when the one above it goes. Once
    /// per change, after the stack has settled.
    public var onBecomeKey: (() -> Void)?

    /// Where the window is drawn among the others: a `.floating` palette
    /// stays above a `.normal` document even while the document has the keys.
    /// Which window is key is a separate question — the most recently raised.
    public var level = WindowLevel.normal {
        didSet {
            if level != oldValue {
                app?.restack()
            }
        }
    }

    /// The sheet hanging from this window, if any (PLAN 11.2).
    ///
    /// While it is set, presses aimed at this window are routed to the sheet
    /// instead — which is what "blocks only that window" means. Every other
    /// window in the stack stays live.
    public internal(set) weak var attachedSheet: Sheet?

    /// Edge panels that slide over the content. See ``SlideOut``.
    ///
    /// Storage only — the API and the geometry live in `SlideOut.swift`,
    /// because a stored property has to sit in the class body and none of the
    /// behavior does.
    var slideOuts: [SlideOut] = []

    /// The bar pinned across the top of the window. See ``Window/setToolbar(_:)``.
    ///
    /// Storage only — the API and the geometry live in `WindowToolbar.swift`.
    var windowToolbar: Toolbar?

    /// Where focus was before a slide-out took it, so closing can give it
    /// back. A panel you can open but not leave is a broken window.
    weak var responderBeforeSlideOut: TUIView?

    // The slide-out whose inner edge is being dragged, if any.
    weak var resizingSlideOut: SlideOut?

    /// The area slide-outs may cover.
    ///
    /// The whole window by default; `FloatingWindow` narrows it to the inside
    /// of its chrome, so a slide-out never paints over the border — and
    /// therefore never over the scrollbars embedded in it.
    open var slideOutRegion: Rect {
        bounds
    }

    /// Lays out subviews, then the toolbar, then any open slide-outs.
    ///
    /// Order matters: the toolbar takes its rows off the top first, so the
    /// slide-outs (and the document under them) get what is left. A toolbar
    /// is *above* the panels, not beside them.
    open override func layoutSubviews() {
        super.layoutSubviews()
        layoutWindowToolbar()
        layoutSlideOuts()
    }

    /// Hands the window the area left for its content after PINNED slide-outs
    /// have taken theirs, in window coordinates.
    ///
    /// The default does nothing, which is exactly right for the overlay case:
    /// an overlaid panel is supposed to leave the document alone. Only a
    /// window that can inset its content — `FloatingWindow` — overrides it,
    /// and only pinning ever passes anything smaller than the whole region.
    ///
    /// - Parameter rect: The content area, in window coordinates.
    open func applySlideOutContent(_ rect: Rect) {}

    /// Creates a window.
    ///
    /// - Parameter frame: Position and size in screen coordinates. A zero
    ///   frame means "fill the screen" once presented.
    public override init(frame: Rect = .zero) {
        super.init(frame: frame)
    }

    /// Fills the window with the (theme-resolved) background.
    ///
    /// Subclasses that override `draw(_:)` and want the fill should call
    /// `super.draw(painter)` first.
    ///
    /// - Parameter painter: Clipped, translated surface for the window.
    open override func draw(_ painter: Painter) {
        painter.fill(bounds, with: .blank)
    }

    // MARK: - Focus

    /// Moves keyboard focus to a view in this window's subtree.
    ///
    /// A composite that refuses focus itself (a `DirectoryTree` wrapping a
    /// `TreeView`, a form wrapping its first field) forwards it: focus
    /// descends depth-first to the composite's first visible focusable
    /// descendant. A view that refuses focus *and* has no focusable
    /// descendants still refuses.
    ///
    /// - Parameter view: TUIView to focus, or `nil` to clear focus.
    /// - Returns: `true` when focus changed; `false` when the view (and its
    ///   subtree) refuses focus or is not in this window's subtree.
    @discardableResult
    public func makeFirstResponder(_ view: TUIView?) -> Bool {
        var target = view

        if let view {
            guard view.isDescendant(of: self) else {
                return false
            }

            if !view.acceptsFirstResponder {
                guard let descendant = Self.firstFocusableDescendant(of: view) else {
                    return false
                }

                target = descendant
            }
        }

        guard firstResponder !== target else {
            return true
        }

        let previous = firstResponder
        firstResponder = target

        previous?.isFirstResponder = false
        previous?.didResignFirstResponder()

        target?.isFirstResponder = true
        target?.didBecomeFirstResponder()

        return true
    }

    // Depth-first search for the first visible view accepting focus.
    private static func firstFocusableDescendant(of view: TUIView) -> TUIView? {
        for subview in view.subviews where !subview.isHidden {
            if subview.acceptsFirstResponder {
                return subview
            }

            if let found = firstFocusableDescendant(of: subview) {
                return found
            }
        }

        return nil
    }

    /// Moves focus to the next focusable view in depth-first order, wrapping.
    ///
    /// - Returns: `true` when focus moved.
    @discardableResult
    public func focusNext() -> Bool {
        advanceFocus(by: 1)
    }

    /// Moves focus to the previous focusable view, wrapping.
    ///
    /// - Returns: `true` when focus moved.
    @discardableResult
    public func focusPrevious() -> Bool {
        advanceFocus(by: -1)
    }

    private func advanceFocus(by offset: Int) -> Bool {
        let focusables = collectVisible { $0.acceptsFirstResponder }

        guard !focusables.isEmpty else {
            return false
        }

        let currentIndex = firstResponder.flatMap { responder in
            focusables.firstIndex { $0 === responder }
        }

        let nextIndex: Int

        if let currentIndex {
            nextIndex = (currentIndex + offset + focusables.count) % focusables.count
        } else {
            nextIndex = offset > 0 ? 0 : focusables.count - 1
        }

        return makeFirstResponder(focusables[nextIndex])
    }

    // MARK: - Input Routing

    /// Routes one input event through the window.
    ///
    /// - Parameter input: Event with positions in window-local coordinates.
    /// - Returns: `true` when something in the window consumed the event.
    @discardableResult
    public func route(_ input: TerminalInput) -> Bool {
        switch input {
        case .key(let key):
            return routeKey(key)

        case .mouse(let mouse):
            return routeMouse(mouse)

        case .resize:
            // Size changes are the application's concern.
            return false
        }
    }

    /// Offers a key to this window's accelerators only — stage 1 of
    /// `route(_:)`, without the focused chain, focus traversal, or cold keys.
    ///
    /// This is how a key the *focused* window declined still reaches a menu bar
    /// living on another window. Deliberately hot keys only: running the whole
    /// chain would deliver the keystroke to a background window's focused
    /// control, so typing in one window would also type in another.
    ///
    /// - Parameter key: The key to offer.
    /// - Returns: `true` when an accelerator consumed it.
    @discardableResult
    public func routeHotKey(_ key: KeyInput) -> Bool {
        traverseVisible { $0.handleHotKey(key) }
    }

    private func routeKey(_ key: KeyInput) -> Bool {
        // 1. Hot keys.
        if traverseVisible({ $0.handleHotKey(key) }) {
            return true
        }

        // 2. Focused chain, bubbling from the first responder to the window.
        var responder = firstResponder

        while let view = responder {
            if view.keyDown(key) {
                return true
            }

            responder = view === self ? nil : view.superview
        }

        if firstResponder == nil, keyDown(key) {
            return true
        }

        // 3. Focus traversal.
        if key.key == .tab {
            return key.modifiers.contains(.shift) ? focusPrevious() : focusNext()
        }

        // 4. Cold keys.
        return traverseVisible { $0.handleColdKey(key) }
    }

    // The view that consumed the current left press, when any. While set,
    // drags and the release route straight to it (mouse capture) — this is
    // what lets a scrollbar thumb keep dragging after the pointer leaves the
    // one-cell bar, and a button cancel when released outside itself.
    private weak var mouseGrabView: TUIView?

    private func routeMouse(_ mouse: MouseInput) -> Bool {
        // Right-click: walk the hit chain for a context menu.
        if mouse.action == .press, mouse.button == .right,
           presentNearestContextMenu(at: mouse.position) {
            return true
        }

        // Long-press: the view holding the press gets first refusal (an
        // explicit handler — a toolbar's alternate action, a button's
        // onLongPress); unconsumed, it falls back to the nearest context
        // menu in the hit chain, exactly like a right-click. Either way the
        // gesture is finished: the grab is cancelled so the eventual release
        // cannot ALSO activate the control that was being held.
        if mouse.action == .longPress {
            let grabbed = mouseGrabView

            let consumed: Bool
            if let grabbed {
                var localMouse = mouse
                localMouse.position = mouse.position - windowOrigin(of: grabbed)
                consumed = grabbed.mouseEvent(localMouse)
            } else {
                consumed = false
            }

            if consumed || presentNearestContextMenu(at: mouse.position) {
                grabbed?.mouseGestureCancelled()
                mouseGrabView = nil
                return true
            }

            return false
        }

        // A captured drag or release bypasses hit testing entirely.
        // Slide-out resizing is a PRE-PASS, ahead of hit-test delivery: the
        // edge being dragged is the panel's own border, and the panel would
        // otherwise get first refusal on it. Same reason `handleHotKey` runs
        // before focus routing.
        if resizeSlideOut(with: mouse) {
            return true
        }

        if let grabbed = mouseGrabView, mouse.action == .drag || mouse.action == .release {
            var localMouse = mouse
            localMouse.position = mouse.position - windowOrigin(of: grabbed)

            if mouse.action == .release {
                mouseGrabView = nil
            }

            return grabbed.mouseEvent(localMouse)
        }

        guard let hit = hitTest(mouse.position) else {
            return false
        }

        if mouse.action == .press, hit.view.acceptsFirstResponder {
            makeFirstResponder(hit.view)
        }

        // Deliver in local coordinates, bubbling up toward the window with
        // the position translated at each step.
        var target: TUIView? = hit.view
        var localPosition = hit.local

        while let view = target {
            var localMouse = mouse
            localMouse.position = localPosition

            if view.mouseEvent(localMouse) {
                // The consumer of a left press captures the rest of the
                // gesture (drags and the release) — including the window
                // itself, which is how title-bar moves and corner resizes
                // survive fast pointer motion.
                if mouse.action == .press, mouse.button == .left {
                    mouseGrabView = view
                }

                return true
            }

            guard view !== self, let superview = view.superview else {
                return false
            }

            localPosition = localPosition + view.frame.origin
            target = superview
        }

        return false
    }

    // MARK: - Context Menus

    // Walks the hit chain at a window-local point for the nearest view with
    // a context menu and presents it. Shared by right-click and long-press.
    private func presentNearestContextMenu(at position: Point) -> Bool {
        guard let hit = hitTest(position) else {
            return false
        }

        var current: TUIView? = hit.view

        while let view = current {
            if let menu = view.contextMenu {
                presentContextMenu(menu, at: position)
                return true
            }

            current = view === self ? nil : view.superview
        }

        return false
    }

    // The open context menu, when any (also a subview, which retains it).
    private weak var contextDropdown: MenuDropdown?

    /// Presents a context menu at a window-local point — below it when
    /// there is room, above otherwise. Items behave as menu items always
    /// do; Esc, activation, or focusing anything else dismisses.
    ///
    /// - Parameters:
    ///   - menu: Menu to show.
    ///   - point: Window-local pointer position.
    public func presentContextMenu(_ menu: Menu, at point: Point) {
        dismissContextMenu()

        let dropdown = MenuDropdown(menu: menu)
        let size = dropdown.intrinsicContentSize ?? Size(width: 12, height: 4)
        let spaceBelow = bounds.size.height - (point.y + 1)

        let y = spaceBelow >= size.height || point.y < size.height
            ? point.y + 1
            : point.y - size.height

        dropdown.frame = Rect(
            origin: Point(
                x: max(0, min(point.x, bounds.size.width - size.width)),
                y: max(0, y)
            ),
            size: size
        )

        dropdown.onActivate = { [weak self] item in
            self?.dismissContextMenu()
            item.action()
        }

        dropdown.onClose = { [weak self] in
            self?.dismissContextMenu()
        }

        addSubview(dropdown)
        contextDropdown = dropdown
        makeFirstResponder(dropdown)
    }

    // MARK: - Tooltips (Phase 11.5)

    private weak var tooltipPanel: TooltipPanel?

    /// How long the pointer must rest before help text appears.
    ///
    /// Long enough that crossing a control on the way somewhere else shows
    /// nothing, short enough that stopping to ask reads as an answer.
    public static var tooltipDelay: Duration = .milliseconds(600)

    /// The nearest view at a window-local point that has help text.
    ///
    /// Walks up from the hit view, so a container can label a row of
    /// unlabeled children in one place.
    ///
    /// - Parameter position: A window-local point.
    /// - Returns: The view whose `toolTip` applies there, or nil.
    func viewWithToolTip(at position: Point) -> TUIView? {
        guard let hit = hitTest(position) else {
            return nil
        }

        var current: TUIView? = hit.view

        while let view = current {
            if let text = view.toolTip, !text.isEmpty {
                return view
            }

            current = view === self ? nil : view.superview
        }

        return nil
    }

    /// Whether help text is on screen.
    public var isShowingTooltip: Bool {
        tooltipPanel != nil
    }

    /// Shows help text near a window-local point.
    ///
    /// Placed below the pointer when there is room and above otherwise, and
    /// pushed inside the window's edges — the same rule the context menu
    /// follows, for the same reason: a panel half off the screen is worse
    /// than none.
    ///
    /// - Parameters:
    ///   - text: The help text.
    ///   - point: Where the pointer is, in window coordinates.
    public func showTooltip(_ text: String, at point: Point) {
        dismissTooltip()

        // Help longer than the window is truncated rather than hung off the
        // edge. Clamping the origin alone cannot save it — a panel wider than
        // the screen has no origin that fits — and a sentence cut with an
        // ellipsis still says more than half a border does.
        let room = max(0, bounds.size.width - 4)
        let panel = TooltipPanel(text: Label.truncated(text, width: room))
        let size = panel.intrinsicContentSize ?? Size(width: 8, height: 3)
        let spaceBelow = bounds.size.height - (point.y + 1)
        let y = spaceBelow >= size.height ? point.y + 1 : point.y - size.height

        panel.frame = Rect(
            origin: Point(
                x: max(0, min(point.x, bounds.size.width - size.width)),
                y: max(0, y)
            ),
            size: size
        )

        addSubview(panel)
        tooltipPanel = panel
        // Deliberately no `makeFirstResponder`: see TooltipPanel.
    }

    /// Takes any help text off the screen.
    public func dismissTooltip() {
        guard let panel = tooltipPanel else {
            return
        }

        tooltipPanel = nil
        panel.removeFromSuperview()
        setNeedsDisplay()
    }

    /// Dismisses the open context menu, if any.
    public func dismissContextMenu() {
        guard let dropdown = contextDropdown else {
            return
        }

        contextDropdown = nil
        let hadFocus = firstResponder === dropdown
        dropdown.removeFromSuperview()

        if hadFocus {
            makeFirstResponder(nil)
        }
    }

    // The view's origin in window coordinates (sum of frame origins up the
    // superview chain).
    private func windowOrigin(of view: TUIView) -> Point {
        var origin = Point.zero
        var current: TUIView? = view

        while let ancestor = current, ancestor !== self {
            origin = origin + ancestor.frame.origin
            current = ancestor.superview
        }

        return origin
    }

    /// If a transient overlay (menu dropdown, pop-up list, context menu) holds
    /// focus and `point` (window-local) falls outside it, dismiss it by moving
    /// focus off — its `didResignFirstResponder` tears it down. Lets a press on
    /// the desktop or another window close an open menu, which normal routing
    /// (which only reacts to presses that hit a view *in this window*) misses.
    ///
    /// - Parameter point: The press position in this window's coordinates.
    /// - Returns: `true` when an overlay was dismissed.
    @discardableResult
    func dismissOverlayIfPressOutside(_ point: Point) -> Bool {
        guard let overlay = firstResponder, overlay.dismissesOnOutsidePress else {
            return false
        }

        let frame = Rect(origin: windowOrigin(of: overlay), size: overlay.frame.size)

        guard !frame.contains(point) else {
            return false   // inside the overlay — let it handle the press
        }

        makeFirstResponder(nil)
        return true
    }
}
