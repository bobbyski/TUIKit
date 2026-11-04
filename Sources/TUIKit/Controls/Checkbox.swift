// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

/// Toggleable option rendered as `[x] Label`.
///
/// Space, Return, or a click toggles; the application receives one semantic
/// event:
///
/// ```swift
/// let wrap = Checkbox("Wrap lines", isChecked: true)
/// wrap.onChange = { enabled in editor.wraps = enabled }
/// ```
@MainActor
public final class Checkbox: TUIView {
    /// Text shown beside the box.
    public var label: String {
        didSet {
            if label != oldValue {
                superview?.setNeedsLayout()
                setNeedsDisplay()
            }
        }
    }

    /// Whether the box is checked.
    public private(set) var isChecked: Bool

    /// Whether the box shows the mixed state, `[-]`: "some of the items this
    /// stands for are on". Set by the application; a click or Space on a
    /// mixed box checks it, as a mixed checkbox does on the Mac. (ActiveUI R6.)
    public var isMixed = false {
        didSet {
            if isMixed != oldValue {
                setNeedsDisplay()
            }
        }
    }

    /// Called when the checked state changes through interaction or
    /// `setChecked(_:notify:)`.
    public var onChange: (Bool) -> Void = { _ in }

    /// Creates a checkbox.
    ///
    /// - Parameters:
    ///   - label: Text shown beside the box.
    ///   - isChecked: Initial checked state.
    public init(_ label: String, isChecked: Bool = false) {
        self.label = label
        self.isChecked = isChecked
        super.init(frame: .zero)
    }

    /// Checkboxes take keyboard focus.
    public override var acceptsFirstResponder: Bool {
        true
    }

    /// One row at `[x] Label` width.
    public override var intrinsicContentSize: Size? {
        Size(width: DisplayWidth.of(label) + 4, height: 1)
    }

    /// Sets the checked state programmatically.
    ///
    /// - Parameters:
    ///   - checked: New state.
    ///   - notify: Whether `onChange` fires. Defaults to silent.
    public func setChecked(_ checked: Bool, notify: Bool = false) {
        guard checked != isChecked else {
            return
        }

        isChecked = checked
        setNeedsDisplay()

        if notify {
            onChange(isChecked)
        }
    }

    /// Toggles the state, exactly as user interaction would.
    public func toggle() {
        if isMixed {
            isMixed = false
            isChecked = true
        } else {
            isChecked.toggle()
        }
        setNeedsDisplay()
        onChange(isChecked)
    }

    /// Draws the box and label. The focus cue recolors the box to the accent
    /// (bold as a fallback for colorless themes) rather than inverting it, so
    /// the window background always shows through the box — no dark block.
    ///
    /// - Parameter painter: Clipped, translated surface for this view.
    public override func draw(_ painter: Painter) {
        var boxStyle = CellStyle()

        if isFirstResponder {
            boxStyle.flags.insert(.bold)

            if effectiveTheme.accent != .standard {
                boxStyle.foreground = effectiveTheme.accent
            }
        }

        let mark = isMixed ? "[-]" : isChecked ? "[x]" : "[ ]"

        painter.write(mark, at: .zero, style: boxStyle)
        painter.write(
            Label.truncated(label, width: max(0, bounds.size.width - 4)),
            at: Point(x: 4, y: 0)
        )
    }

    /// Space or Return toggles.
    ///
    /// - Parameter key: Decoded key input.
    /// - Returns: `true` when the view consumed the key.
    public override func keyDown(_ key: KeyInput) -> Bool {
        guard key.modifiers.isEmpty else {
            return false
        }

        switch key.key {
        case .enter, .character(" "):
            toggle()
            return true

        default:
            return false
        }
    }

    /// Click toggles.
    ///
    /// - Parameter mouse: Decoded mouse event, position in local coordinates.
    /// - Returns: `true` when the view consumed the event.
    public override func mouseEvent(_ mouse: MouseInput) -> Bool {
        guard mouse.action == .press, mouse.button == .left else {
            return false
        }

        toggle()
        return true
    }
}
