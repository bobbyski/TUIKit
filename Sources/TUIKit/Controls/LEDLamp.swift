// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

/// A round indicator LED lamp for status strips, alerts, and health rows.
///
/// ```text
///   Cells:  ◉ ON   ◉ WAIT   ◉ FAULT   ○ OFF
///   VTG:    circular glowing LED bulb with specular highlight core
/// ```
///
/// A `.fault` lamp is always lit red regardless of `color`, reserving red for errors.
/// When `reduceMotion` is `true`, blinking is suppressed and the lamp stays steadily lit.
@MainActor
public final class LEDLamp: TUIView {
    /// Visual state of the lamp.
    public enum State: Hashable, Sendable {
        /// Dark/unlit bulb.
        case off
        /// Lit in `color`.
        case on
        /// Lit in fault red regardless of `color`.
        case fault
    }

    /// Standard semantic lamp colors.
    public static let greenColor = ChromeColor(red: 0x33, green: 0xBF, blue: 0x59)
    public static let amberColor = ChromeColor(red: 0xF0, green: 0xB4, blue: 0x22)
    public static let redColor = ChromeColor(red: 0xF2, green: 0x29, blue: 0x24)
    public static let blueColor = ChromeColor(red: 0x2F, green: 0x8F, blue: 0xE8)
    public static let offColor = ChromeColor(red: 0x3A, green: 0x42, blue: 0x4E)

    /// Current state (`.off`, `.on`, `.fault`).
    public var state: State {
        didSet { setNeedsDisplay() }
    }

    /// Color used when `state == .on`.
    public var color: ChromeColor {
        didSet { setNeedsDisplay() }
    }

    /// Whether a lit lamp alternates on/off when `advanceBlinkPhase()` ticks.
    public var blinks = false {
        didSet {
            if !blinks { blinkPhaseOn = true }
            setNeedsDisplay()
        }
    }

    /// Respects Reduce Motion: when `true`, blinking lamps stay steadily lit.
    public var reduceMotion = false {
        didSet {
            if reduceMotion { blinkPhaseOn = true }
            setNeedsDisplay()
        }
    }

    /// Optional inline label drawn right after the bulb.
    public var label: String? {
        didSet {
            superview?.setNeedsLayout()
            setNeedsDisplay()
        }
    }

    /// When `true`, draws ASCII `*` / `o` instead of Unicode `◉` / `○`.
    public var asciiFallback = false {
        didSet { setNeedsDisplay() }
    }

    /// Current blink phase (always `true` when not blinking or when `reduceMotion` is on).
    public private(set) var blinkPhaseOn = true

    /// Creates an LED lamp.
    public init(color: ChromeColor = LEDLamp.greenColor, state: State = .off, blinks: Bool = false) {
        self.color = color
        self.state = state
        self.blinks = blinks
        super.init(frame: .zero)
    }

    /// Advances the blink clock by one half-cycle (no-op when off, not blinking, or Reduce Motion is enabled).
    public func advanceBlinkPhase() {
        guard blinks, !reduceMotion, state != .off else {
            blinkPhaseOn = true
            return
        }
        blinkPhaseOn.toggle()
        setNeedsDisplay()
    }

    /// Whether the bulb is currently illuminated.
    public var isLit: Bool {
        switch state {
        case .off:
            return false
        case .on, .fault:
            return (!blinks || reduceMotion) ? true : blinkPhaseOn
        }
    }

    /// Active bulb RGB color (fault red, `color`, or dim off gray).
    public var activeChromeColor: ChromeColor {
        guard isLit else { return Self.offColor }
        return state == .fault ? Self.redColor : color
    }

    public override var intrinsicContentSize: Size? {
        let labelW = label.map { DisplayWidth.of($0) + 1 } ?? 0
        return Size(width: 1 + labelW, height: 1)
    }

    public override func draw(_ painter: Painter) {
        guard bounds.size.width > 0, bounds.size.height > 0 else { return }
        painter.fill(bounds, with: .blank)

        let y = bounds.size.height / 2
        let bulbRect = Rect(x: 0, y: y, width: 1, height: 1)
        let bulbColor = activeChromeColor

        if let chrome = painter.chrome, chrome.covers(bulbRect), !painter.isOccluded(bulbRect) {
            painter.withBase(CellStyle()).fill(bulbRect, with: .blank)
            let center = ChromePoint(x: 0.5, y: Double(y) + 0.5)
            chrome.circle(
                "bulb",
                center: center,
                radius: 0.34,
                fill: bulbColor,
                stroke: ChromeColor.lerp(bulbColor, ChromeColor(red: 0x0C, green: 0x0F, blue: 0x14), 0.55),
                lineWidth: 0.05
            )
            if isLit {
                chrome.circle(
                    "core",
                    center: ChromePoint(x: 0.44, y: Double(y) + 0.44),
                    radius: 0.13,
                    fill: ChromeColor.lerp(bulbColor, ChromeColor(red: 0xFF, green: 0xFF, blue: 0xFF), 0.55)
                )
            }
        } else {
            let glyph: Character
            if asciiFallback {
                glyph = isLit ? "*" : "o"
            } else {
                glyph = isLit ? "◉" : "○"
            }
            let style = CellStyle(
                foreground: .rgb(red: bulbColor.red, green: bulbColor.green, blue: bulbColor.blue),
                flags: isLit ? [] : [.dim]
            )
            painter.set(TerminalCell(character: glyph, style: style), at: Point(x: 0, y: y))
        }

        if let label, !label.isEmpty, bounds.size.width > 2 {
            painter.write(label, at: Point(x: 2, y: y), style: CellStyle(foreground: effectiveTheme.foreground))
        }
    }
}
