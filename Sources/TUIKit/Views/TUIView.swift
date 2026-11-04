// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

/// Base class for everything drawable in TUIKit.
///
/// Views form a tree, AppKit style: each view has a `frame` expressed in its
/// parent's coordinate space and draws in its own local space starting at
/// (0, 0). Containers own translation and clipping — a view never learns its
/// absolute position, and its drawing physically cannot escape its parent's
/// viewport (see `Painter`).
///
/// ```text
///   root (frame in screen coords)
///    └─ panel (frame in root coords)
///        └─ label (frame in panel coords, draws at its own 0,0)
/// ```
///
/// Subclasses override `draw(_:)` to paint their content, and the responder
/// methods (`keyDown(_:)`, `mouseEvent(_:)`, hot/cold key hooks) to handle
/// input. A view receives input only through the typed responder surface —
/// raw terminal bytes never reach the view layer. Focus itself is owned by
/// the view's `Window` (the focus scope), not by individual views.
@MainActor
open class TUIView {
    /// The parent view, when attached.
    public private(set) weak var superview: TUIView?

    /// Child views in back-to-front drawing order.
    public private(set) var subviews: [TUIView] = []

    /// The window this view lives in, when attached to one.
    ///
    /// Walks the superview chain; a detached view returns `nil`. Windows
    /// return themselves. Through the window, views reach app services:
    /// `owningWindow?.app?.pasteboard`.
    public var owningWindow: Window? {
        var view: TUIView? = self

        while let current = view {
            if let window = current as? Window {
                return window
            }

            view = current.superview
        }

        return nil
    }

    /// Position and size in the parent's coordinate space.
    public var frame: Rect {
        didSet {
            if frame != oldValue {
                setNeedsDisplay()
            }

            if frame.size != oldValue.size {
                setNeedsLayout()
            }
        }
    }

    /// Whether the view and its subtree are skipped during rendering.
    public var isHidden: Bool = false {
        didSet {
            if isHidden != oldValue {
                setNeedsDisplay()
            }
        }
    }

    /// Theme override for this view and its subtree.
    ///
    /// `nil` (the default) inherits the nearest ancestor's theme; the root
    /// fallback is `Theme.standard`. Setting a theme relayouts and repaints
    /// the subtree — intrinsic sizes can be theme-dependent (a button grows
    /// for its drop shadow under Turbo), so display alone is not enough.
    public var theme: Theme? {
        didSet {
            if theme != oldValue {
                invalidateThemeDependentLayout()
            }
        }
    }

    /// The theme *context* for this view and its subtree — which parallel
    /// palette its slots resolve through (see `ThemeContext`, Docs/Themes.md).
    ///
    /// `nil` (the default) follows the parent; with none set anywhere, slots
    /// resolve against the theme's `base`. Windows set this by type
    /// (`contentWindow`, `modalWindows`, …); chrome sets `desktop`.
    public var themeContext: ThemeContext? {
        didSet {
            if themeContext != oldValue {
                invalidateThemeDependentLayout()
            }
        }
    }

    // A theme (or context) change can move intrinsic sizes, so every container
    // in the subtree re-measures — marking only display would leave controls
    // drawing into stale frames (e.g. a shadowed button truncating its label).
    /// Bumped whenever anything that can change how a theme resolves changes.
    ///
    /// **Structural, not a list.** `effectiveTheme` reads six mutable
    /// properties (`theme`, `themeContext`, `styleSheet`, `identifier`,
    /// `styleClasses`, `isFirstResponder`) plus the ancestor chain, and every
    /// one of those already routes through `setNeedsDisplay()` or
    /// `invalidateThemeDependentLayout()` when it changes. Bumping there
    /// means the cache cannot go stale because somebody added a seventh input
    /// and forgot to invalidate — which is how a resolved theme has gone
    /// stale here before.
    ///
    /// It over-invalidates: any redraw anywhere clears every view's cache.
    /// That is the safe direction, and the win it leaves on the table is
    /// small — the cost was never *across* frames, it was the same view
    /// resolving three or four times *within* one, from `renderTree` and then
    /// from its own `draw`.
    @MainActor
    private static var themeEpoch = 0

    @MainActor
    static func invalidateResolvedThemes() {
        themeEpoch &+= 1
    }

    private var cachedTheme: (epoch: Int, theme: ResolvedTheme)?

    private func invalidateThemeDependentLayout() {
        Self.invalidateResolvedThemes()
        setNeedsLayout()

        for subview in subviews {
            subview.invalidateThemeDependentLayout()
        }
    }

    /// Opts this view AND its subtree out of vector chrome (Phase 10).
    ///
    /// On a VTG terminal the painter simply reports no `ChromeSurface`
    /// below here, so every view takes its plain-cell fallback branch —
    /// which is how the gallery shows a chart's VTG and ANSI renderings
    /// side by side on the same screen, and how an app pins a region to
    /// cells (a diff view where sub-cell smoothness would lie about column
    /// alignment, say). A no-op on plain terminals.
    public var suppressesVectorChrome = false {
        didSet {
            if suppressesVectorChrome != oldValue {
                setNeedsDisplay()
            }
        }
    }

    /// Name for the data layer: dotted-path lookup, bulk form I/O, and
    /// bindings (`Docs/DataBinding.md`). Distinct from `identifier`, which is
    /// the stylesheet `#id`.
    public var name: String?

    /// The value binding attached to this view, when any (set by `bind(...)`).
    /// Storage lives here so `load()`/`save()` can walk the tree generically.
    var fieldBinding: FieldBinding?

    // MARK: - Style identity (the CSS layer's selector hooks)

    /// Unique name for stylesheet `#id` selectors.
    public var identifier: String? {
        didSet {
            if identifier != oldValue {
                setNeedsDisplay()
            }
        }
    }

    /// Class names for stylesheet `.class` selectors (HTML `class=`).
    public var styleClasses: Set<String> = [] {
        didSet {
            if styleClasses != oldValue {
                setNeedsDisplay()
            }
        }
    }

    /// Style sheet applying to this view and its subtree.
    ///
    /// Sheets cascade: an inner sheet's rules apply after (and can
    /// override) an outer one's. See `StyleSheet` and
    /// `Docs/StyleSheets.md`.
    public var styleSheet: StyleSheet? {
        didSet {
            if styleSheet != oldValue {
                setNeedsDisplay()
            }
        }
    }

    /// Menu shown on right-click over this view (or its subtree, unless a
    /// descendant sets its own).
    ///
    /// The owning `Window` presents it at the pointer — below when there
    /// is room, above otherwise — with the usual menu keyboard model
    /// (↑/↓, Return, Esc); clicking elsewhere dismisses.
    public var contextMenu: Menu?

    /// Help text shown after the pointer rests over this view.
    ///
    /// The terminal's `NSView.toolTip` — and, like it, inherited: the owning
    /// `Window` walks up from whatever the pointer is over to the nearest
    /// view that sets one, so a container can label a row of unlabeled
    /// glyph buttons in one place.
    ///
    /// Shown by ``TooltipPanel`` after ``Window/tooltipDelay``, and dismissed
    /// by any click, key or scroll. It never takes focus.
    public var toolTip: String?

    /// The theme in effect for this view: the nearest ancestor's theme,
    /// with matching stylesheet rules applied when any sheets exist
    /// (outer sheets first, then specificity, then source order).
    ///
    /// Style sheets are entirely optional — with none in the ancestor
    /// chain this is exactly the inherited theme.
    public var effectiveTheme: ResolvedTheme {
        if let cachedTheme, cachedTheme.epoch == Self.themeEpoch {
            return cachedTheme.theme
        }

        let resolved = resolveTheme()
        cachedTheme = (Self.themeEpoch, resolved)
        return resolved
    }

    // Walks the ancestor chain for the theme, the context and the sheets, and
    // cascades them. Called only on a cache miss.
    private func resolveTheme() -> ResolvedTheme {
        var inherited: Theme?
        var context: ThemeContext?
        var foundContext = false
        var sheetHolders: [TUIView] = []
        var current: TUIView? = self

        // Nearest ancestor with a theme, and (independently) the nearest with a
        // context — both walked over the same weak `superview` chain.
        while let view = current {
            if inherited == nil, let theme = view.theme {
                inherited = theme
            }

            if !foundContext, let viewContext = view.themeContext {
                context = viewContext
                foundContext = true
            }

            if view.styleSheet != nil {
                sheetHolders.append(view)
            }

            current = view.superview
        }

        // Resolve the matrix for this view's context, then cascade sheets on
        // top from the root inward.
        var resolved = (inherited ?? .standard).resolved(for: context)

        for holder in sheetHolders.reversed() {
            holder.styleSheet?.apply(to: self, theme: &resolved)
        }

        return resolved
    }

    /// Whether this view needs to be redrawn.
    public private(set) var needsDisplay = true

    // Whether any descendant needs to be redrawn.
    private var subtreeNeedsDisplay = true

    /// Creates a view.
    ///
    /// - Parameter frame: Position and size in the parent's coordinate space.
    public init(frame: Rect = .zero) {
        self.frame = frame
    }

    /// The view's own coordinate space: origin zero, the frame's size.
    public var bounds: Rect {
        Rect(origin: .zero, size: frame.size)
    }

    // MARK: - Hierarchy

    /// Adds a child view at the front of the drawing order.
    ///
    /// The view is removed from any previous parent first.
    ///
    /// - Parameter view: TUIView to add.
    public func addSubview(_ view: TUIView) {
        view.removeFromSuperview()
        subviews.append(view)
        view.superview = self
        setNeedsLayout()
    }

    /// Detaches the view from its parent.
    public func removeFromSuperview() {
        guard let superview else {
            return
        }

        superview.subviews.removeAll { $0 === self }
        superview.setNeedsLayout()
        self.superview = nil
    }

    // MARK: - Drawing

    /// Paints the view's content in local coordinates.
    ///
    /// The base implementation draws nothing. Subclasses override this and
    /// draw through the painter only — there is no way to reach the terminal
    /// from a view, by design.
    ///
    /// - Parameter painter: Clipped, translated surface for this view.
    open func draw(_ painter: Painter) {}

    /// Marks the view as needing redraw and records dirtiness up the tree.
    public func setNeedsDisplay() {
        Self.invalidateResolvedThemes()
        needsDisplay = true

        var ancestor = superview
        var window = self as? Window

        while let view = ancestor {
            view.subtreeNeedsDisplay = true

            if let found = view as? Window {
                window = found
            }

            ancestor = view.superview
        }

        // The walk already passes the window, so reaching the app costs
        // nothing extra. Without this a change made outside the event loop —
        // a page that finished loading, a task that completed — marks itself
        // dirty and then sits there until the reader happens to press a key.
        window?.app?.requestFrame()
    }

    /// Forces this view and its whole subtree to redraw on the next frame.
    ///
    /// A convenience over `setNeedsDisplay()` that also re-dirties every
    /// descendant, so a view whose children hold stale content can be
    /// refreshed wholesale — handy for manually managed containers like
    /// `AbsoluteLayout`.
    public func refresh() {
        setNeedsDisplay()

        for subview in subviews {
            subview.refresh()
        }
    }

    /// Whether this view or anything beneath it needs redrawing.
    public var needsDisplayInTree: Bool {
        needsDisplay || subtreeNeedsDisplay
    }

    // MARK: - Layout

    /// The size the view's content wants, when it has a natural size.
    ///
    /// Layout containers use this for fit-content sizing; views without a
    /// natural size return `nil` and are treated as flexible.
    open var intrinsicContentSize: Size? {
        nil
    }

    /// Smallest size layout containers may give the view.
    public var minimumSize: Size = .zero {
        didSet {
            if minimumSize != oldValue {
                superview?.setNeedsLayout()
            }
        }
    }

    /// Largest size layout containers may give the view, when limited.
    public var maximumSize: Size? {
        didSet {
            if maximumSize != oldValue {
                superview?.setNeedsLayout()
            }
        }
    }

    /// Edge/center pinning applied by the parent's default layout pass.
    ///
    /// Layout containers (stacks, grids) own their children's frames and
    /// ignore anchors.
    public var anchors: AnchorSet? {
        didSet {
            if anchors != oldValue {
                superview?.setNeedsLayout()
            }
        }
    }

    /// Whether the view needs a layout pass.
    public private(set) var needsLayout = true

    /// Marks the view as needing layout (and therefore redraw).
    public func setNeedsLayout() {
        needsLayout = true
        setNeedsDisplay()
    }

    /// Computes subview frames.
    ///
    /// The default implementation applies each subview's `anchors`. Layout
    /// containers override this and own their children's frames outright.
    open func layoutSubviews() {
        for subview in subviews {
            guard let anchors = subview.anchors else {
                continue
            }

            subview.frame = anchors.resolvedFrame(
                in: bounds,
                current: subview.frame,
                preferred: subview.intrinsicContentSize
            )
        }
    }

    /// Runs any pending layout for the view and its subtree, top down.
    ///
    /// Rendering calls this automatically; tests call it directly to assert
    /// geometry without rendering anything.
    public func layoutIfNeeded() {
        if needsLayout {
            layoutSubviews()
            needsLayout = false
        }

        for subview in subviews {
            subview.layoutIfNeeded()
        }
    }

    /// Forces a layout re-evaluation of this view *and its ancestors* on the
    /// next frame.
    ///
    /// `setNeedsLayout()` alone re-lays-out this view's own children, but a
    /// parent that sizes itself from this view — a stack around an
    /// `AbsoluteLayout` whose children just moved, say — would not re-measure.
    /// `relayout()` also marks the ancestor chain, so the whole path
    /// re-evaluates and the parent adopts this view's new intrinsic size.
    public func relayout() {
        setNeedsLayout()

        var ancestor = superview

        while let view = ancestor {
            view.setNeedsLayout()
            ancestor = view.superview
        }
    }

    // MARK: - Responder Surface

    /// Whether the view can hold keyboard focus.
    ///
    /// Focusable controls override this to return `true`. Focus itself is
    /// granted and revoked by the view's `Window` through
    /// `makeFirstResponder(_:)`.
    open var acceptsFirstResponder: Bool {
        false
    }

    /// Whether the view currently holds keyboard focus.
    ///
    /// Managed by the owning `Window`; views only read it (typically to draw
    /// a focus indicator).
    public internal(set) var isFirstResponder = false {
        didSet {
            if isFirstResponder != oldValue {
                setNeedsDisplay()
            }
        }
    }

    /// Called after the view gains keyboard focus.
    open func didBecomeFirstResponder() {}

    /// Called after the view loses keyboard focus.
    open func didResignFirstResponder() {}

    /// Whether this view is a transient overlay (a menu dropdown, pop-up list,
    /// or context menu) that a press *anywhere outside it* should dismiss —
    /// including a press that lands on the desktop or a different window, which
    /// its own window would otherwise never see. Such overlays tear themselves
    /// down from `didResignFirstResponder`, so dismissal is just moving focus
    /// off them. Ordinary views stay put on an outside click.
    open var dismissesOnOutsidePress: Bool { false }

    /// Handles a key while the view is (or contains) the first responder.
    ///
    /// Unhandled keys bubble up the superview chain, then fall through to
    /// focus traversal (Tab / Shift+Tab) and finally the cold-key pass.
    ///
    /// - Parameter key: Decoded key input.
    /// - Returns: `true` when the view consumed the key.
    open func keyDown(_ key: KeyInput) -> Bool {
        false
    }

    /// Offers a key to the view before focus routing (accelerators).
    ///
    /// The window walks the tree depth-first; the first view returning
    /// `true` consumes the key.
    ///
    /// - Parameter key: Decoded key input.
    /// - Returns: `true` when the view consumed the key.
    open func handleHotKey(_ key: KeyInput) -> Bool {
        false
    }

    /// Offers a key nothing else consumed (fallback shortcuts).
    ///
    /// - Parameter key: Decoded key input.
    /// - Returns: `true` when the view consumed the key.
    open func handleColdKey(_ key: KeyInput) -> Bool {
        false
    }

    /// Handles a mouse event delivered in the view's local coordinates.
    ///
    /// Unhandled events bubble up the superview chain.
    ///
    /// - Parameter mouse: Decoded mouse event, position in local coordinates.
    /// - Returns: `true` when the view consumed the event.
    open func mouseEvent(_ mouse: MouseInput) -> Bool {
        false
    }

    /// Tells a view holding a mouse press that the gesture was taken away.
    ///
    /// A long-press hands the gesture to something else — a handler, a
    /// context menu — and the eventual release must not activate the control
    /// that was being held. The window calls this on the grab view when that
    /// happens; controls with pressed-state (a button's held face, a
    /// toolbar's held slot) clear it here *without* firing their action.
    /// Default: nothing, which is right for views without press state.
    open func mouseGestureCancelled() {}

    // MARK: - Hit Testing and Traversal

    /// Finds the deepest visible view containing a point.
    ///
    /// Overridable: a view can decline points inside its frame to become
    /// click-through there (a menu-bar strip window claims only its bar
    /// row). Click-to-activate honors this — declined points fall to the
    /// windows behind.
    ///
    /// - Parameter point: Position in this view's local coordinates.
    /// - Returns: The deepest hit view and the point translated into its
    ///   local coordinates, or `nil` when the point is outside this view.
    open func hitTest(_ point: Point) -> (view: TUIView, local: Point)? {
        guard !isHidden, bounds.contains(point) else {
            return nil
        }

        for subview in subviews.reversed() {
            if let hit = subview.hitTest(point - subview.frame.origin) {
                return hit
            }
        }

        return (self, point)
    }

    // MARK: - Coordinate conversion

    /// This view's origin in `ancestor`'s coordinate space.
    ///
    /// Sums frame origins up the superview chain, stopping at `ancestor`.
    /// Returns nil when `ancestor` is not actually an ancestor — a detached
    /// view, or two views in different windows — rather than answering a
    /// number that would silently be wrong.
    ///
    /// `Window` has carried a private version of this walk for its drag
    /// handling. This is the same arithmetic, said once and in public,
    /// because anything hosting TUIKit needs it too: ActiveUI's terminal
    /// backend was reduced to re-deriving it, which is how it surfaced.
    ///
    /// - Parameter ancestor: The view to measure against. Passing `self`
    ///   answers `.zero`.
    /// - Returns: The origin in `ancestor`'s space, or nil when unrelated.
    public func origin(in ancestor: TUIView) -> Point? {
        var origin = Point.zero
        var current: TUIView? = self

        while let node = current {
            if node === ancestor {
                return origin
            }
            origin = origin + node.frame.origin
            current = node.superview
        }

        return nil
    }

    /// Converts a point from this view's space into another's.
    ///
    /// Works in either direction — up, down, or across — by routing through
    /// the nearest common ancestor.
    ///
    /// - Parameters:
    ///   - point: A point in this view's local coordinates.
    ///   - other: The view to convert into.
    /// - Returns: The point in `other`'s coordinates, or nil when the two
    ///   views share no ancestor.
    public func convert(_ point: Point, to other: TUIView) -> Point? {
        guard let shared = nearestCommonAncestor(with: other),
              let mine = origin(in: shared),
              let theirs = other.origin(in: shared) else {
            return nil
        }

        return point + mine - theirs
    }

    /// Converts a point from another view's space into this one's.
    ///
    /// - Parameters:
    ///   - point: A point in `other`'s local coordinates.
    ///   - other: The view the point came from.
    /// - Returns: The point in this view's coordinates, or nil when the two
    ///   views share no ancestor.
    public func convert(_ point: Point, from other: TUIView) -> Point? {
        other.convert(point, to: self)
    }

    /// The nearest view that is an ancestor of both, or nil when there is
    /// none — two detached trees, or two different windows.
    ///
    /// A view is considered an ancestor of itself, so this answers `self`
    /// when one view contains the other.
    ///
    /// - Parameter other: The view to compare with.
    /// - Returns: The deepest view in both superview chains, or `nil` when the chains never meet.
    public func nearestCommonAncestor(with other: TUIView) -> TUIView? {
        var chain: Set<ObjectIdentifier> = []
        var current: TUIView? = self

        while let node = current {
            chain.insert(ObjectIdentifier(node))
            current = node.superview
        }

        var candidate: TUIView? = other

        while let node = candidate {
            if chain.contains(ObjectIdentifier(node)) {
                return node
            }
            candidate = node.superview
        }

        return nil
    }

    // Visits the visible tree depth-first (self, then children in order)
    // until the body returns true. Returns whether any visit returned true.
    @discardableResult
    func traverseVisible(_ body: (TUIView) -> Bool) -> Bool {
        guard !isHidden else {
            return false
        }

        if body(self) {
            return true
        }

        for subview in subviews {
            if subview.traverseVisible(body) {
                return true
            }
        }

        return false
    }

    // Collects visible views depth-first that satisfy the predicate.
    func collectVisible(where predicate: (TUIView) -> Bool) -> [TUIView] {
        var result: [TUIView] = []

        traverseVisible { view in
            if predicate(view) {
                result.append(view)
            }

            return false
        }

        return result
    }

    // Whether this view is the given view or one of its descendants.
    func isDescendant(of ancestor: TUIView) -> Bool {
        var current: TUIView? = self

        while let view = current {
            if view === ancestor {
                return true
            }

            current = view.superview
        }

        return false
    }

    // Draws this view and its subtree, clearing dirty flags.
    //
    // Order is deterministic: a view paints before its children, and
    // children paint in `subviews` order (later siblings overdraw earlier
    // ones).
    func renderTree(with painter: Painter) {
        guard !isHidden else {
            clearDisplayFlagsInTree()
            return
        }

        // **Nothing inside an empty clip can reach the buffer.** Every write
        // goes through `Painter`, which clips it, and `ChromeSurface` carries
        // the same clip — so a view whose clip has no area cannot produce a
        // cell or a vector command however hard it draws.
        //
        // Descending anyway was the single largest cost in a frame. A list is
        // a stack of rows in a shorter window, and the rows past the bottom
        // paid the full price of being drawn: theme resolution, a chrome
        // owner id built by string interpolation, a trace record, and the
        // view's own drawing — all of it thrown away by the clip one layer
        // down. Measured on a 200-row stack in a 60-row window: 17.3ms a
        // frame, ~82µs of it per invisible row.
        guard !painter.clip.isEmpty else {
            clearDisplayFlagsInTree()
            return
        }

        // Re-base the painter on this view's resolved theme (explicit
        // theme override and/or stylesheet rules); a no-op when nothing
        // applies. Chrome object ids are scoped to this view's identity —
        // stable across frames for the terminal's retained vector scene.
        // The owner id is what keeps a view's vector chrome addressable
        // across frames — and it is built by interpolating a pointer into a
        // String, per view, per frame. A plain terminal never reads it, so it
        // is only worth paying for where chrome is live.
        var painter = painter.withBase(effectiveTheme.base)

        if painter.chromeIsActive {
            painter = painter.withChromeOwner("v\(UInt(bitPattern: ObjectIdentifier(self)))")
        }

        if suppressesVectorChrome {
            painter = painter.withoutChrome()
        }

        // Why this view drew cells rather than vectors.
        //
        // The probe log says whether the *terminal* can do chrome; it cannot
        // say whether a given view used it. "My charts are drawing cells"
        // then still has two causes that look identical on screen — the
        // subtree opted out, or the frame it was handed is empty — and the
        // gallery draws the same chart twice precisely so the two can be
        // compared, which makes telling them apart the whole question.
        //
        // Once per view, not per frame: this is a diagnostic, not a trace.
        // The `isEnabled` check keeps the call itself off the hot path when
        // the log is not on, which is every run but a debugging one.
        if TUIChromeTrace.isEnabled {
            TUIChromeTrace.record(self, painter: painter)
        }

        draw(painter)

        for (index, subview) in subviews.enumerated() {
            var subviewPainter = painter.forSubview(frame: subview.frame)

            // What is stacked ABOVE this subview — the later siblings that
            // overlap it. Cells need none of this (a later sibling simply
            // overwrites them), but the terminal composites vector chrome
            // over the whole frame, so a covered window's titlebar would
            // paint across the window in front of it. Gated on chrome being
            // live, so a plain terminal pays nothing for the bookkeeping.
            if painter.chromeIsActive, index + 1 < subviews.count {
                let above = subviews[(index + 1)...]
                    .filter { !$0.isHidden && $0.frame.intersects(subview.frame) }
                    .map { Rect(origin: painter.origin + $0.frame.origin, size: $0.frame.size) }

                if !above.isEmpty {
                    subviewPainter = subviewPainter.withOccluders(above)
                }
            }

            subview.renderTree(with: subviewPainter)
        }

        needsDisplay = false
        subtreeNeedsDisplay = false
    }

    /// Marks this view and everything under it as drawn.
    ///
    /// A subtree that was skipped — hidden, or clipped away entirely — must
    /// still come out of the frame clean, or `needsDisplayInTree` stays true
    /// and the run loop composes a new frame on every tick forever.
    private func clearDisplayFlagsInTree() {
        needsDisplay = false
        subtreeNeedsDisplay = false

        for subview in subviews {
            subview.clearDisplayFlagsInTree()
        }
    }
}
