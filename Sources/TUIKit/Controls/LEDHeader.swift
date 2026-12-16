// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

/// Uppercase dot-matrix / ruled panel header strip matching Industrial captions.
///
/// ```text
///   CLAUDE ─────────────────────────── 138%
/// ```
@MainActor
public final class LEDHeader: TUIView {
    /// Leading title (rendered uppercase).
    public var title: String {
        didSet {
            superview?.setNeedsLayout()
            setNeedsDisplay()
        }
    }

    /// Optional right-aligned value or badge.
    public var trailing: String {
        didSet {
            superview?.setNeedsLayout()
            setNeedsDisplay()
        }
    }

    /// Title ink color (defaults to industrial cyan `#52C7FF`).
    public var titleColor: TerminalColor = .rgb(red: 0x52, green: 0xC7, blue: 0xFF) {
        didSet { setNeedsDisplay() }
    }

    /// Fill rule character between title and trailing readout.
    public var fillCharacter: Character = "─" {
        didSet { setNeedsDisplay() }
    }

    /// Creates an LED panel header.
    public init(_ title: String, trailing: String = "") {
        self.title = title
        self.trailing = trailing
        super.init(frame: .zero)
    }

    public override var intrinsicContentSize: Size? {
        let leftW = DisplayWidth.of(title.uppercased())
        let rightW = trailing.isEmpty ? 0 : DisplayWidth.of(trailing) + 1
        return Size(width: leftW + 4 + rightW, height: 1)
    }

    public override func draw(_ painter: Painter) {
        guard bounds.size.width > 0, bounds.size.height > 0 else { return }
        painter.fill(bounds, with: .blank)

        let y = bounds.size.height / 2
        let upper = title.uppercased()
        let titleStyle = CellStyle(foreground: titleColor, flags: [.bold])
        painter.write(upper, at: Point(x: 0, y: y), style: titleStyle)

        let leftEnd = DisplayWidth.of(upper)
        let trailingW = trailing.isEmpty ? 0 : DisplayWidth.of(trailing)
        let rightStart = trailing.isEmpty ? bounds.size.width : max(leftEnd + 1, bounds.size.width - trailingW)

        if !trailing.isEmpty, rightStart < bounds.size.width {
            painter.write(trailing, at: Point(x: rightStart, y: y), style: titleStyle)
        }

        let fillStart = leftEnd + 1
        let fillEnd = trailing.isEmpty ? bounds.size.width : rightStart - 1
        if fillStart < fillEnd {
            let ruleStyle = CellStyle(foreground: effectiveTheme.placeholderForeground, flags: [.dim])
            for x in fillStart..<fillEnd {
                painter.set(TerminalCell(character: fillCharacter, style: ruleStyle), at: Point(x: x, y: y))
            }
        }
    }
}
