// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

/// Horizontal placement of text within a control.
public enum TextAlignment: Hashable, Sendable {
    /// Text starts at the leading edge.
    case leading

    /// Text centers in the available width.
    case center

    /// Text ends at the trailing edge.
    case trailing
}

/// Single-line text display.
///
/// Labels are the simplest control: they show text, truncate with an
/// ellipsis when space runs out, and report their natural size so layout
/// containers can fit them.
///
/// ```swift
/// let title = Label("Report", style: CellStyle(flags: .bold))
/// ```
@MainActor
public final class Label: TUIView {
    /// Text shown by the label.
    public var text: String {
        didSet {
            if text != oldValue {
                superview?.setNeedsLayout()
                setNeedsDisplay()
            }
        }
    }

    /// Style applied to the text.
    public var style: CellStyle {
        didSet {
            if style != oldValue {
                setNeedsDisplay()
            }
        }
    }

    /// Horizontal placement of the text.
    public var alignment: TextAlignment {
        didSet {
            if alignment != oldValue {
                setNeedsDisplay()
            }
        }
    }

    /// Creates a label.
    ///
    /// - Parameters:
    ///   - text: Text to show.
    ///   - style: Style applied to the text.
    ///   - alignment: Horizontal placement of the text.
    public init(
        _ text: String,
        style: CellStyle = .default,
        alignment: TextAlignment = .leading
    ) {
        self.text = text
        self.style = style
        self.alignment = alignment
        super.init(frame: .zero)
    }

    /// One row at the text's character count.
    public override var intrinsicContentSize: Size? {
        Size(width: DisplayWidth.of(text), height: 1)
    }

    /// Draws the text, aligned and truncated to the bounds.
    ///
    /// - Parameter painter: Clipped, translated surface for this view.
    public override func draw(_ painter: Painter) {
        let width = bounds.size.width

        guard width > 0, bounds.size.height > 0 else {
            return
        }

        let visible = Self.truncated(text, width: width)
        let visibleWidth = DisplayWidth.of(visible)
        let x: Int

        switch alignment {
        case .leading:
            x = 0
        case .center:
            x = (width - visibleWidth) / 2
        case .trailing:
            x = width - visibleWidth
        }

        painter.write(visible, at: Point(x: x, y: 0), style: style)
    }

    /// Truncates text to a width, ending with an ellipsis when cut.
    ///
    /// Width is in display COLUMNS, not characters — `日` costs two — and a
    /// wide character is never split across the boundary (`DisplayWidth`).
    ///
    /// - Parameters:
    ///   - text: Text to truncate.
    ///   - width: Available cell count.
    /// - Returns: The text, or a prefix ending in `…` when it does not fit.
    public static func truncated(_ text: String, width: Int) -> String {
        guard DisplayWidth.of(text) > width else {
            return text
        }

        guard width > 1 else {
            return width == 1 ? "…" : ""
        }

        return DisplayWidth.prefix(of: text, fitting: width - 1).text + "…"
    }
}
