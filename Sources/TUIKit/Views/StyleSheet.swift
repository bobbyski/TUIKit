// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

/// A logical style sheet: CSS-shaped selectors over the semantic theme.
///
/// The stylesheet layer stays *logical* by construction. Selectors address
/// what a view **is** (type, `#identifier`, `.styleClasses`, `:focused`),
/// never where it sits on screen; properties write into the semantic
/// `Theme` slots and text attributes, never layout — geometry remains the
/// business of anchors, stacks, and grids.
///
/// ```swift
/// window.styleSheet = StyleSheet("""
///     Button          { color: brightWhite; bold: true; }
///     .warning        { color: brightYellow; }
///     #save           { accent: green; }
///     ListView.sidebar { selection-background: #4477aa; }
///     TextField:focused { underline: true; }
///     Panel Label     { color: cyan; }          /* descendant */
/// """)
/// ```
///
/// **Selectors.** A compound is `Type`, `#id`, `.class` (repeatable), and
/// `:focused` in any combination; whitespace between compounds means
/// descendant. Comma separates alternatives. Type names are the Swift
/// class names (`Button`, `ListView`, `FloatingWindow`).
///
/// **Properties** — open-ended: every `name: value;` parses. The names
/// TUIKit knows write theme slots; every other name is kept, typed by its
/// value's shape, in `theme.custom` for the application to read:
///
/// | Property                                     | Writes to              |
/// |----------------------------------------------|------------------------|
/// | `color`, `background`                        | `theme.base`           |
/// | `bold`, `dim`, `italic`, `underline`         | `theme.base.flags`     |
/// | `accent`                                     | `theme.accent`         |
/// | `secondary-accent`                           | `theme.secondaryAccent` (toolbar tint) |
/// | `chart-axis`                                 | `theme.chartAxisColor` |
/// | `chart-data-1` … `chart-data-10`             | the chart series palette |
/// | `selection-color`, `selection-background`    | `theme.selection`      |
/// | `header-color`, `border-color`, `placeholder-color` | those slots' foregrounds |
/// | *anything else*                              | `theme.custom[name]`   |
///
/// Color values: the 16 ANSI names (`red`, `brightBlue`, …), `#rrggbb`,
/// `palette(n)`, or `standard`. Flag values: `true` / `false`.
///
/// **Cascade.** Assign sheets to any view; outer sheets apply first, then
/// inner ones, then specificity (`#id` = 100, `.class`/`:focused` = 10,
/// type = 1, summed over the chain), then source order. The resolved
/// result *is* the view's `effectiveTheme`, so themed controls need no
/// stylesheet awareness of their own.
///
/// Parsing is tolerant: malformed rules and unknown properties are
/// skipped, never fatal.
public struct StyleSheet: Hashable, Sendable {
    /// Parsed rules in source order.
    public private(set) var rules: [StyleRule]

    /// Parses a stylesheet from source text.
    ///
    /// - Parameter source: Rules in the `selector { property: value; }`
    ///   form; `/* comments */` allowed.
    public init(_ source: String) {
        self.rules = Self.parse(source)
    }

    /// Applies every rule matching a view onto a theme, honoring the
    /// cascade (specificity, then source order).
    ///
    /// - Parameters:
    ///   - view: TUIView being resolved.
    ///   - theme: Theme the declarations write into.
    @MainActor
    func apply(to view: TUIView, theme: inout ResolvedTheme) {
        var matched: [(specificity: Int, order: Int, rule: StyleRule)] = []

        for (order, rule) in rules.enumerated() {
            let best = rule.selectors
                .filter { $0.matches(view) }
                .map(\.specificity)
                .max()

            if let best {
                matched.append((best, order, rule))
            }
        }

        matched.sort {
            ($0.specificity, $0.order) < ($1.specificity, $1.order)
        }

        for entry in matched {
            entry.rule.apply(to: &theme)
        }
    }

    // MARK: - Parsing

    private static func parse(_ source: String) -> [StyleRule] {
        // Strip comments.
        var text = ""
        var rest = Substring(source)

        while let start = rest.range(of: "/*") {
            text += rest[..<start.lowerBound]

            if let end = rest.range(of: "*/", range: start.upperBound..<rest.endIndex) {
                rest = rest[end.upperBound...]
            } else {
                rest = ""
            }
        }

        text += rest

        var rules: [StyleRule] = []
        var remaining = Substring(text)

        while let open = remaining.firstIndex(of: "{") {
            let selectorText = String(remaining[..<open])

            guard let close = remaining[open...].firstIndex(of: "}") else {
                break
            }

            let body = String(remaining[remaining.index(after: open)..<close])
            remaining = remaining[remaining.index(after: close)...]

            let selectors = selectorText
                .split(separator: ",")
                .compactMap { StyleSelector(parsing: String($0)) }

            let declarations = Self.parseDeclarations(body)

            if !selectors.isEmpty, !declarations.isEmpty {
                rules.append(StyleRule(selectors: selectors, declarations: declarations))
            }
        }

        return rules
    }

    private static func parseDeclarations(_ body: String) -> [StyleDeclaration] {
        body.split(separator: ";").compactMap { entry in
            let parts = entry.split(separator: ":", maxSplits: 1)

            guard parts.count == 2 else {
                return nil
            }

            let name = parts[0].trimmed.lowercased()
            let value = parts[1].trimmed

            guard !name.isEmpty, !value.isEmpty else {
                return nil
            }

            // A KNOWN property's kind decides how its value must parse (a
            // malformed value drops the declaration, tolerant as ever).
            if let property = StyleDeclaration.Property.named(name) {
                switch property.kind {
                case .color:
                    guard let color = TerminalColor(styleValue: value) else {
                        return nil
                    }

                    return StyleDeclaration(property: property, value: .color(color))

                case .flag:
                    guard let flag = Bool(value.lowercased()) else {
                        return nil
                    }

                    return StyleDeclaration(property: property, value: .flag(flag))

                case .border:
                    guard let style = BorderStyle(rawValue: value.lowercased()) else {
                        return nil
                    }

                    return StyleDeclaration(property: property, value: .border(style))
                }
            }

            // Everything else is open-ended: keep the declaration, typing
            // the value by its shape (colors and flags stay usable as such;
            // anything else survives verbatim as text).
            if let color = TerminalColor(styleValue: value) {
                return StyleDeclaration(name: name, value: .color(color))
            }

            if let flag = Bool(value.lowercased()) {
                return StyleDeclaration(name: name, value: .flag(flag))
            }

            if let style = BorderStyle(rawValue: value.lowercased()) {
                return StyleDeclaration(name: name, value: .border(style))
            }

            return StyleDeclaration(name: name, value: .text(value))
        }
    }
}

/// One stylesheet rule: selectors and the declarations they apply.
public struct StyleRule: Hashable, Sendable {
    /// Alternative selectors (comma-separated in source).
    public var selectors: [StyleSelector]

    /// Property assignments in source order.
    public var declarations: [StyleDeclaration]

    // Writes the declarations into a theme.
    func apply(to theme: inout ResolvedTheme) {
        for declaration in declarations {
            declaration.apply(to: &theme)
        }
    }
}

/// One property assignment.
///
/// CSS here is **open-ended**: any `name: value;` parses. Names TUIKit
/// knows (``Property``) route into the matching `ResolvedTheme` slot;
/// `chart-data-1`…`chart-data-10` set the chart series palette by name; and
/// every OTHER name is kept, typed by its value's shape, in
/// ``ResolvedTheme/custom`` — so an application can invent
/// `glow-color: #ff8800;` and read it off `effectiveTheme` without TUIKit
/// ever having heard of it.
public struct StyleDeclaration: Hashable, Sendable {
    /// The *known* properties — the vocabulary TUIKit itself routes into
    /// theme slots. Deliberately not a restriction: unknown names still
    /// parse and land in ``ResolvedTheme/custom``.
    public enum Property: String, Hashable, Sendable, CaseIterable {
        /// `color`: the text color (the theme's foreground).
        case color
        /// `background`: the background color.
        case background
        /// `accent`: the accent color.
        case accent
        /// `secondary-accent`: the secondary accent color.
        case secondaryAccent = "secondary-accent"
        /// `chart-axis`: the color of chart axes.
        case chartAxis = "chart-axis"
        /// `selection-color`: the text color of the selected row, tab or item.
        case selectionColor = "selection-color"
        /// `selection-background`: the bar behind the selected row, tab or item.
        case selectionBackground = "selection-background"
        /// `header-color`: the text color of headers.
        case headerColor = "header-color"
        /// `header-background`: the background of headers.
        case headerBackground = "header-background"
        /// `toolbar-color`: the text color of toolbars.
        case toolbarColor = "toolbar-color"
        /// `toolbar-background`: the background of toolbars.
        case toolbarBackground = "toolbar-background"
        /// `border-color`: the color of borders.
        case borderColor = "border-color"
        /// `border-background`: the background behind border characters.
        case borderBackground = "border-background"
        /// `placeholder-color`: the text color of placeholders.
        case placeholderColor = "placeholder-color"
        /// `placeholder-background`: the background of placeholders.
        case placeholderBackground = "placeholder-background"
        /// `scrollbar-color`: the scrollbar's thumb and arrows; prefer `tuikit.secondaryControlMarker`.
        case scrollbarColor = "scrollbar-color"
        /// `scrollbar-background`: the scrollbar's track; prefer `tuikit.secondaryControlBackground`.
        case scrollbarBackground = "scrollbar-background"

        // Namespaced spellings of four slots that ordinary CSS words could
        // collide with. `background`, `color` and `selection` are the most
        // borrowed words in styling, and a sheet written for something else
        // that happens to define them should not silently repaint a
        // scrollbar. These names say whose they are.
        //
        // The generic spellings above keep working — nothing that reads
        // today stops reading — but these are the ones to write.

        /// The scrollbar's moving part: the thumb AND the end arrows, which
        /// are one color because they are one control.
        case secondaryControlMarker = "tuikit.secondaryControlMarker"

        /// The trough the marker travels in.
        case secondaryControlBackground = "tuikit.secondaryControlBackground"

        /// Text of the selected row, tab or item.
        case selectedItemColor = "tuikit.selectedItemColor"

        /// The bar behind it.
        case selectedItemBackgroundColor = "tuikit.selectedItemBackgroundColor"
        /// `border`: the border style: `none`, `single`, `rounded` or `double`.
        case border
        /// `bold`: `true` adds the bold attribute, `false` removes it.
        case bold
        /// `dim`: `true` adds the dim attribute, `false` removes it.
        case dim
        /// `italic`: `true` adds the italic attribute, `false` removes it.
        case italic
        /// `underline`: `true` adds the underline attribute, `false` removes it.
        case underline

        /// What value form the property takes.
        var kind: Kind {
            switch self {
            case .bold, .dim, .italic, .underline:
                return .flag

            case .border:
                return .border

            default:
                return .color
            }
        }

        enum Kind {
            case color
            case flag
            case border
        }

        /// Looks a property up the way CSS does: without caring about case.
        ///
        /// The namespaced names are camel-cased (`tuikit.secondaryControlMarker`),
        /// and a parser that lowercases what it reads would never match them
        /// again — which is a silently ignored declaration, the worst kind.
        static func named(_ name: String) -> Property? {
            byLowercasedName[name.lowercased()]
        }

        private static let byLowercasedName: [String: Property] = Dictionary(
            uniqueKeysWithValues: Property.allCases.map { ($0.rawValue.lowercased(), $0) }
        )
    }

    /// A property's value, typed by shape.
    public enum Value: Hashable, Sendable {
        /// A color: `standard`, a named color, `palette(N)` or `#RRGGBB`.
        case color(TerminalColor)
        /// A `true` or `false` flag.
        case flag(Bool)
        /// A border style.
        case border(BorderStyle)

        /// Anything that parses as none of the above — kept verbatim for
        /// custom properties.
        case text(String)
    }

    /// The property name as written (lowercased kebab-case).
    public var name: String

    /// Assigned value.
    public var value: Value

    /// The known property this names, when TUIKit knows it.
    public var property: Property? {
        Property(rawValue: name)
    }

    /// Creates a declaration by name — the open-ended form.
    ///
    /// - Parameters:
    ///   - name: The property name, lowercased kebab-case as the parser writes it. A known name is matched exactly,
    ///     so a namespaced name must keep its camel case (`tuikit.selectedItemColor`).
    ///   - value: The value to assign.
    public init(name: String, value: Value) {
        self.name = name
        self.value = value
    }

    /// Creates a declaration for a known property.
    ///
    /// - Parameters:
    ///   - property: The known property to set.
    ///   - value: The value to assign; it should be the shape the property takes (a color, flag or border style).
    public init(property: Property, value: Value) {
        self.init(name: property.rawValue, value: value)
    }

    // The 0-based series index of a `chart-data-N` property, or nil.
    private var chartDataIndex: Int? {
        guard name.hasPrefix("chart-data-"),
              let number = Int(name.dropFirst("chart-data-".count)),
              (1...10).contains(number) else {
            return nil
        }

        return number - 1
    }

    // Writes one assignment into the resolved theme (the on-top CSS layer).
    func apply(to theme: inout ResolvedTheme) {
        // One series entry: materialize the derived palette first, so
        // setting `chart-data-3` alone leaves 1–2 (and 4–10) at their
        // theme-derived values instead of dropping them.
        if let index = chartDataIndex, case .color(let color) = value {
            var colors = (0..<10).map { theme.chartData($0) }
            colors[index] = color
            theme.chartDataColors = colors
            return
        }

        // A name TUIKit doesn't know is the application's: keep it, typed,
        // where `effectiveTheme` carries it to whoever asked for it.
        guard let property else {
            theme.custom[name] = value
            return
        }

        switch (property, value) {
        case (.color, .color(let color)):
            theme.foreground = color

        case (.background, .color(let color)):
            theme.background = color

        case (.accent, .color(let color)):
            theme.accent = color

        case (.secondaryAccent, .color(let color)):
            theme.secondaryAccent = color

        case (.chartAxis, .color(let color)):
            theme.chartAxisColor = color

        case (.selectionColor, .color(let color)):
            theme.selectionForeground = color

        case (.selectionBackground, .color(let color)):
            theme.selectionBackground = color

        case (.headerColor, .color(let color)):
            theme.headerForeground = color

        case (.headerBackground, .color(let color)):
            theme.headerBackground = color

        case (.toolbarColor, .color(let color)):
            theme.toolbarForeground = color

        case (.toolbarBackground, .color(let color)):
            theme.toolbarBackground = color

        case (.borderColor, .color(let color)):
            theme.borderForeground = color

        case (.borderBackground, .color(let color)):
            theme.borderBackground = color

        case (.placeholderColor, .color(let color)):
            theme.placeholderForeground = color

        case (.placeholderBackground, .color(let color)):
            theme.placeholderBackground = color

        case (.scrollbarColor, .color(let color)), (.secondaryControlMarker, .color(let color)):
            theme.scrollbarThumb = color

        case (.scrollbarBackground, .color(let color)), (.secondaryControlBackground, .color(let color)):
            theme.scrollbarTrack = color

        case (.selectedItemColor, .color(let color)):
            theme.selectionForeground = color

        case (.selectedItemBackgroundColor, .color(let color)):
            theme.selectionBackground = color

        case (.border, .border(let style)):
            theme.borderStyle = style

        case (.bold, .flag(let on)):
            Self.setFlag(.bold, to: on, in: &theme)

        case (.dim, .flag(let on)):
            Self.setFlag(.dim, to: on, in: &theme)

        case (.italic, .flag(let on)):
            Self.setFlag(.italic, to: on, in: &theme)

        case (.underline, .flag(let on)):
            Self.setFlag(.underline, to: on, in: &theme)

        default:
            break
        }
    }

    private static func setFlag(_ flag: CellFlags, to on: Bool, in theme: inout ResolvedTheme) {
        if on {
            theme.baseAttributes.insert(flag)
        } else {
            theme.baseAttributes.remove(flag)
        }
    }
}

/// A selector: a descendant chain of compounds.
public struct StyleSelector: Hashable, Sendable {
    /// One `Type#id.class:focused` unit.
    public struct Compound: Hashable, Sendable {
        /// Swift class name to match, when present.
        public var type: String?

        /// `#identifier` to match, when present.
        public var id: String?

        /// `.class` names that must all be present.
        public var classes: Set<String> = []

        /// Whether the view must be first responder.
        public var focused = false

        @MainActor
        func matches(_ view: TUIView) -> Bool {
            if let type, String(describing: Swift.type(of: view)) != type {
                return false
            }

            if let id, view.identifier != id {
                return false
            }

            if !classes.isSubset(of: view.styleClasses) {
                return false
            }

            if focused, !view.isFirstResponder {
                return false
            }

            return true
        }

        var specificity: Int {
            (id != nil ? 100 : 0)
                + (classes.count + (focused ? 1 : 0)) * 10
                + (type != nil ? 1 : 0)
        }
    }

    /// Compounds from outermost ancestor to the subject view.
    public var chain: [Compound]

    /// Parses one selector (no commas), or `nil` when empty/invalid.
    ///
    /// - Parameter text: Selector text, like `"Panel ListView.sidebar"`.
    public init?(parsing text: String) {
        let compounds = text
            .split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" })
            .compactMap { Self.parseCompound(String($0)) }

        guard !compounds.isEmpty else {
            return nil
        }

        self.chain = compounds
    }

    /// Selector weight for cascade ordering.
    public var specificity: Int {
        chain.reduce(0) { $0 + $1.specificity }
    }

    /// Whether the selector matches a view (walking ancestors for
    /// descendant compounds).
    ///
    /// - Parameter view: The view to test.
    /// - Returns: `true` when the last compound matches `view` and each earlier compound matches some ancestor, in
    ///   order from the innermost outward.
    @MainActor
    public func matches(_ view: TUIView) -> Bool {
        var compounds = chain

        guard let last = compounds.popLast(), last.matches(view) else {
            return false
        }

        // Remaining compounds must match ancestors, innermost outward.
        var ancestor = view.superview

        while let compound = compounds.last {
            while let candidate = ancestor, !compound.matches(candidate) {
                ancestor = candidate.superview
            }

            guard ancestor != nil else {
                return false
            }

            ancestor = ancestor?.superview
            compounds.removeLast()
        }

        return true
    }

    // Parses "Type#id.a.b:focused".
    private static func parseCompound(_ text: String) -> Compound? {
        var compound = Compound()
        var index = text.startIndex

        // Leading type name.
        var type = ""

        while index < text.endIndex, text[index] != "." && text[index] != "#" && text[index] != ":" {
            type.append(text[index])
            index = text.index(after: index)
        }

        if !type.isEmpty {
            compound.type = type
        }

        // Marker-led segments.
        while index < text.endIndex {
            let marker = text[index]
            index = text.index(after: index)
            var name = ""

            while index < text.endIndex, text[index] != "." && text[index] != "#" && text[index] != ":" {
                name.append(text[index])
                index = text.index(after: index)
            }

            switch marker {
            case ".":
                guard !name.isEmpty else {
                    return nil
                }

                compound.classes.insert(name)

            case "#":
                guard !name.isEmpty else {
                    return nil
                }

                compound.id = name

            case ":":
                guard name == "focused" else {
                    return nil
                }

                compound.focused = true

            default:
                return nil
            }
        }

        guard compound.type != nil || compound.id != nil || !compound.classes.isEmpty || compound.focused else {
            return nil
        }

        return compound
    }
}

// MARK: - Value parsing helpers

extension TerminalColor {
    /// Parses a stylesheet color value: an ANSI name, `#rrggbb`,
    /// `palette(n)`, or `standard`.
    init?(styleValue: String) {
        let text = styleValue.trimmed

        if text.lowercased() == "standard" {
            self = .standard
            return
        }

        if text.hasPrefix("#"), text.count == 7,
           let value = UInt32(text.dropFirst(), radix: 16) {
            self = .rgb(
                red: UInt8((value >> 16) & 0xff),
                green: UInt8((value >> 8) & 0xff),
                blue: UInt8(value & 0xff)
            )
            return
        }

        if text.lowercased().hasPrefix("palette("), text.hasSuffix(")"),
           let index = UInt8(text.dropFirst(8).dropLast()) {
            self = .palette(index)
            return
        }

        let lowered = text.lowercased()

        if let named = NamedColor.allCases.first(where: { $0.rawValue.lowercased() == lowered }) {
            self = .named(named)
            return
        }

        return nil
    }
}

extension Substring {
    var trimmed: String {
        var slice = self

        while let first = slice.first, first == " " || first == "\n" || first == "\t" {
            slice = slice.dropFirst()
        }

        while let last = slice.last, last == " " || last == "\n" || last == "\t" {
            slice = slice.dropLast()
        }

        return String(slice)
    }
}

extension String {
    var trimmed: String {
        Substring(self).trimmed
    }
}
