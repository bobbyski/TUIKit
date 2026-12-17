// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

import Foundation

/// A hardware-style segmented LED meter with dim unlit ramp, dual VU peak markers,
/// and automatic VectorTerminal (VTG) vector chrome upgrade with ANSI cell fallback.
///
/// ```text
///   Horizontal (cells):   At reset ▮▮▮▮▮▮▮▮▮▮····▮·▮······ 40%/105%
///   Vertical (cells):     CHATS
///                           ▬  (amber, dim)
///                           ▬  (amber, lit)
///                           ▬  (green, lit)
///                           ▬  (green, lit)
///                           3
/// ```
///
/// Unlit segments keep their ramp color dimly visible so an idle or `nil` meter
/// remains unmistakably an instrument rather than a plain progress bar.
///
/// - **Tier 1 (ANSI / Unicode cells):** Every terminal, tmux, SSH, and `HeadlessDriver`.
///   Uses 24-bit RGB foreground colors with `.dim` on unlit segments (graceful
///   degradation on 256-color/16-color terminals) and optional ASCII `#`/`.` glyphs.
/// - **Tier 2 (VectorTerminal VTG chrome):** When `painter.chrome` is active and
///   unoccluded, draws a recessed dark bezel and crisp rounded vector segments via
///   `ChromeSurface` with zero app-code changes.
@MainActor
public final class LEDMeter: TUIView {
    /// Orientation of the segmented LED strip.
    public enum Axis: Hashable, Sendable {
        /// Segments run left to right (0% at left, 100% at right).
        case horizontal

        /// Segments run bottom to top (0% at bottom, 100% at top).
        case vertical
    }

    /// Color gradient and scale range for an LED meter.
    public struct Ramp: Hashable, Sendable {
        /// One color anchor along the normalized `0...1` scale.
        public struct Stop: Hashable, Sendable {
            /// Normalized position in `0...1`.
            public var position: Double

            /// RGB color at this position.
            public var color: ChromeColor

            /// Creates a color stop.
            public init(position: Double, color: ChromeColor) {
                self.position = min(1, max(0, position))
                self.color = color
            }
        }

        /// Scale range (for example `0...100` or `0...125`).
        public var range: ClosedRange<Double>

        /// Ordered color stops from low (`0`) to high (`1`).
        public var stops: [Stop]

        /// Creates a ramp with a range and ordered color stops.
        public init(range: ClosedRange<Double> = 0...100, stops: [Stop]) {
            self.range = range
            self.stops = stops.sorted { $0.position < $1.position }
        }

        /// Standard green → amber → red load / quota ramp (`0...100`).
        public static let load = Ramp(
            range: 0...100,
            stops: [
                Stop(position: 0.0, color: ChromeColor(red: 0x4C, green: 0xD9, blue: 0x59)),
                Stop(position: 0.55, color: ChromeColor(red: 0xFF, green: 0xD1, blue: 0x1A)),
                Stop(position: 1.0, color: ChromeColor(red: 0xFF, green: 0x40, blue: 0x38)),
            ]
        )

        /// Warm amber → gold ramp (`0...100`).
        public static let amber = Ramp(
            range: 0...100,
            stops: [
                Stop(position: 0.0, color: ChromeColor(red: 0xEB, green: 0xA8, blue: 0x0A)),
                Stop(position: 0.55, color: ChromeColor(red: 0xFF, green: 0xD1, blue: 0x1F)),
                Stop(position: 1.0, color: ChromeColor(red: 0xFF, green: 0xF0, blue: 0x73)),
            ]
        )

        /// Cool blue → sky cyan ramp (`0...100`).
        public static let cool = Ramp(
            range: 0...100,
            stops: [
                Stop(position: 0.0, color: ChromeColor(red: 0x24, green: 0x70, blue: 0xF2)),
                Stop(position: 0.55, color: ChromeColor(red: 0x4D, green: 0x9E, blue: 0xFF)),
                Stop(position: 1.0, color: ChromeColor(red: 0x8F, green: 0xCC, blue: 0xFF)),
            ]
        )

        /// Active-chats ramp (`0...8`): green lower half, amber upper half.
        public static let chats = Ramp(
            range: 0...8,
            stops: [
                Stop(position: 0.0, color: ChromeColor(red: 0x33, green: 0xBF, blue: 0x59)),
                Stop(position: 0.55, color: ChromeColor(red: 0x33, green: 0xBF, blue: 0x59)),
                Stop(position: 0.551, color: ChromeColor(red: 0xF0, green: 0xB4, blue: 0x22)),
                Stop(position: 1.0, color: ChromeColor(red: 0xF0, green: 0xB4, blue: 0x22)),
            ]
        )

        /// Returns a copy of this ramp with a different numeric scale (e.g. `0...125`).
        public func withRange(_ newRange: ClosedRange<Double>) -> Ramp {
            Ramp(range: newRange, stops: stops)
        }

        /// Normalized `0...1` fraction for a value on `range`.
        public func fraction(for value: Double) -> Double {
            let span = range.upperBound - range.lowerBound
            guard span > 0 else { return 0 }
            return min(1, max(0, (value - range.lowerBound) / span))
        }

        /// Interpolated RGBA color at a normalized fraction in `0...1`.
        public func chromeColor(at fraction: Double) -> ChromeColor {
            let t = min(1, max(0, fraction))
            guard let first = stops.first else {
                return ChromeColor(red: 0x4C, green: 0xD9, blue: 0x59)
            }
            guard stops.count > 1 else {
                return first.color
            }
            if t <= first.position { return first.color }
            if let last = stops.last, t >= last.position { return last.color }

            for idx in 0..<(stops.count - 1) {
                let a = stops[idx]
                let b = stops[idx + 1]
                if t >= a.position && t <= b.position {
                    let span = b.position - a.position
                    let local = span > 0 ? (t - a.position) / span : 0
                    return ChromeColor.lerp(a.color, b.color, local)
                }
            }
            return stops.last?.color ?? first.color
        }

        /// Interpolated color at a numeric value on `range`.
        public func chromeColor(for value: Double) -> ChromeColor {
            chromeColor(at: fraction(for: value))
        }

        /// Terminal RGB color at a normalized fraction, optionally dimmed for unlit segments.
        public func terminalColor(at fraction: Double, unlit: Bool = false, unlitScale: Double = 0.28) -> TerminalColor {
            let base = chromeColor(at: fraction)
            guard unlit else {
                return .rgb(red: base.red, green: base.green, blue: base.blue)
            }
            let scale = min(1, max(0.08, unlitScale))
            return .rgb(
                red: UInt8(clamping: Int((Double(base.red) * scale).rounded())),
                green: UInt8(clamping: Int((Double(base.green) * scale).rounded())),
                blue: UInt8(clamping: Int((Double(base.blue) * scale).rounded()))
            )
        }
    }

    // MARK: - Properties

    /// Direction the LED segments grow. Fixed at creation.
    public let axis: Axis

    /// Color ramp and numeric range.
    public var ramp: Ramp {
        didSet { setNeedsDisplay() }
    }

    /// Current reading on `ramp.range`, or `nil` for "no reading yet" (dim ramp + `nilText`).
    public var value: Double? {
        didSet {
            updateAutoPeak()
            setNeedsDisplay()
        }
    }

    /// Optional stacked secondary band painted immediately above `value` (for example,
    /// waiting chats in amber stacked atop running chats in green on a vertical `CHATS` meter).
    public var secondaryValue: Double? {
        didSet { setNeedsDisplay() }
    }

    /// Color for the optional `secondaryValue` band (defaults to amber `#F0B422`).
    public var secondaryColor: ChromeColor = ChromeColor(red: 0xF0, green: 0xB4, blue: 0x22) {
        didSet { setNeedsDisplay() }
    }

    /// Explicit primary VU peak marker on `ramp.range` (for example, linear projection).
    /// When `nil` and `showsPeak` is enabled, returns the tracked auto-decaying peak.
    public var peak: Double? {
        get { explicitPeak ?? (showsPeak ? currentAutoPeak() : nil) }
        set {
            explicitPeak = newValue
            setNeedsDisplay()
        }
    }

    /// Explicit secondary VU peak marker on `ramp.range` (for example, weighted projection).
    public var recentPeak: Double? {
        didSet { setNeedsDisplay() }
    }

    /// Whether an automatic decaying hardware VU peak tracks `value` when `peak` is not set explicitly.
    public var showsPeak = false {
        didSet {
            updateAutoPeak()
            setNeedsDisplay()
        }
    }

    /// Hold duration in seconds before an auto-tracked peak starts decaying.
    public var peakHold: TimeInterval = 1.5

    /// Decay rate of an auto-tracked peak in fractions of full scale per second.
    public var peakDecay: Double = 0.5

    /// Optional caption drawn before a horizontal meter or above a vertical meter.
    public var caption: String? {
        didSet {
            superview?.setNeedsLayout()
            setNeedsDisplay()
        }
    }

    /// Optional caption foreground color; `nil` uses the ramp's top color or theme caption.
    public var captionColor: TerminalColor? {
        didSet { setNeedsDisplay() }
    }

    /// Formats `value` into the trailing (horizontal) or bottom (vertical) readout.
    /// Set to `nil` to hide the readout entirely.
    public var valueText: ((Double) -> String)? = { String(format: "%.0f%%", $0) } {
        didSet {
            superview?.setNeedsLayout()
            setNeedsDisplay()
        }
    }

    /// Optional explicit override string for the readout (for example `"40%/105%"`).
    /// When non-nil, supersedes `valueText` and `nilText`.
    public var customReadout: String? {
        didSet {
            superview?.setNeedsLayout()
            setNeedsDisplay()
        }
    }

    /// Text displayed when `value` is `nil` (and `customReadout` is `nil`).
    public var nilText = "—" {
        didSet { setNeedsDisplay() }
    }

    /// Renders the numeric readout in bold using the ramp color at `readoutColorValue ?? value`.
    public var boldRampColoredReadout = false {
        didSet { setNeedsDisplay() }
    }

    /// Optional value used to pick the ramp color for the readout when it differs from `value`
    /// (such as coloring a collapsed quota readout by its largest projected estimate).
    public var readoutColorValue: Double? {
        didSet { setNeedsDisplay() }
    }

    /// Explicit segment count, or `nil` to fill the available cells along `axis`.
    public var segmentCount: Int? {
        didSet {
            superview?.setNeedsLayout()
            setNeedsDisplay()
        }
    }

    /// Relative luminance (0.08...1.0) for unlit ramp segments.
    public var unlitOpacity: Double = 0.26 {
        didSet { setNeedsDisplay() }
    }

    /// When `true`, draws ASCII `#` / `.` glyphs instead of Unicode `▮` / `▬` blocks.
    public var asciiFallback = false {
        didSet { setNeedsDisplay() }
    }

    /// Clock seam for deterministic peak hold/decay tests.
    var now: () -> Date = Date.init
    private var explicitPeak: Double?
    private var autoPeakValue: Double?
    private var autoPeakTimestamp = Date.distantPast

    /// Creates an LED meter.
    ///
    /// - Parameters:
    ///   - axis: Orientation (`.horizontal` or `.vertical`).
    ///   - ramp: Color gradient and scale range. Defaults to `.load`.
    ///   - value: Initial reading, or `nil` for no reading yet.
    public init(axis: Axis = .horizontal, ramp: Ramp = .load, value: Double? = nil) {
        self.axis = axis
        self.ramp = ramp
        self.value = value
        super.init(frame: .zero)
        updateAutoPeak()
    }

    // MARK: - Layout

    public override var intrinsicContentSize: Size? {
        let segs = max(1, segmentCount ?? (axis == .horizontal ? 16 : 6))
        switch axis {
        case .horizontal:
            let capW = caption.map { DisplayWidth.of($0) + 1 } ?? 0
            let readW = resolvedReadoutText().map { DisplayWidth.of($0) + 1 } ?? 0
            return Size(width: capW + segs + readW, height: 1)
        case .vertical:
            let capW = caption.map { DisplayWidth.of($0) } ?? 0
            let readW = resolvedReadoutText().map { DisplayWidth.of($0) } ?? 0
            let w = max(1, max(capW, readW))
            let h = segs + (caption == nil ? 0 : 1) + (resolvedReadoutText() == nil ? 0 : 1)
            return Size(width: w, height: h)
        }
    }

    // MARK: - Segment Math (internal for tests)

    /// Number of lit primary segments for a normalized fraction in `0...1` across `count` segments.
    public static func litCount(for fraction: Double, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let clamped = min(1, max(0, fraction))
        if clamped <= 0 { return 0 }
        return min(count, max(1, Int((clamped * Double(count)).rounded())))
    }

    /// Segment index (`0..<count`) highlighted by a peak reading on `ramp.range`.
    public func segmentIndex(for reading: Double, count: Int) -> Int? {
        guard count > 0 else { return nil }
        let frac = ramp.fraction(for: reading)
        if frac <= 0 { return nil }
        return min(count - 1, max(0, Int((frac * Double(count - 1)).rounded())))
    }

    private func updateAutoPeak() {
        guard showsPeak else { return }
        guard let v = value else { return }
        let current = currentAutoPeak()
        if current == nil || v >= (current ?? -.infinity) {
            autoPeakValue = v
            autoPeakTimestamp = now()
        }
    }

    private func currentAutoPeak() -> Double? {
        guard showsPeak, let stored = autoPeakValue else { return nil }
        let elapsed = now().timeIntervalSince(autoPeakTimestamp)
        if elapsed <= peakHold {
            return stored
        }
        let span = ramp.range.upperBound - ramp.range.lowerBound
        guard span > 0 else { return stored }
        let drop = (elapsed - peakHold) * peakDecay * span
        let decayed = stored - drop
        if let v = value, decayed <= v {
            return v
        }
        return decayed > ramp.range.lowerBound ? decayed : nil
    }

    private func resolvedReadoutText() -> String? {
        if let customReadout { return customReadout }
        guard let valueText else { return nil }
        if let value {
            return valueText(value)
        }
        return nilText
    }

    private func readoutStyle(theme: ResolvedTheme) -> CellStyle {
        var style = CellStyle()
        if boldRampColoredReadout {
            style.flags.insert(.bold)
            if let colorSource = readoutColorValue ?? value {
                style.foreground = ramp.terminalColor(at: ramp.fraction(for: colorSource), unlit: false)
            } else {
                style.foreground = theme.placeholderForeground
            }
        } else {
            style.foreground = value == nil ? theme.placeholderForeground : theme.foreground
        }
        return style
    }

    // MARK: - Drawing

    public override func draw(_ painter: Painter) {
        guard bounds.size.width > 0, bounds.size.height > 0 else { return }
        painter.fill(bounds, with: .blank)

        let theme = effectiveTheme
        switch axis {
        case .horizontal:
            drawHorizontal(painter, theme: theme)
        case .vertical:
            drawVertical(painter, theme: theme)
        }
    }

    private func drawHorizontal(_ painter: Painter, theme: ResolvedTheme) {
        let y = bounds.size.height / 2
        var stripStartX = 0
        var stripEndX = bounds.size.width

        if let caption, !caption.isEmpty {
            let capStyle = CellStyle(foreground: captionColor ?? theme.placeholderForeground)
            painter.write(caption, at: Point(x: 0, y: y), style: capStyle)
            stripStartX = min(bounds.size.width, DisplayWidth.of(caption) + 1)
        }

        let readout = resolvedReadoutText()
        if let readout, !readout.isEmpty {
            let w = DisplayWidth.of(readout)
            let rx = max(stripStartX, bounds.size.width - w)
            painter.write(readout, at: Point(x: rx, y: y), style: readoutStyle(theme: theme))
            stripEndX = max(stripStartX, rx - 1)
        }

        let available = max(0, stripEndX - stripStartX)
        guard available > 0 else { return }

        let stripRect = Rect(x: stripStartX, y: y, width: available, height: 1)

        // Tier 2: VectorTerminal (VTG) ChromeSurface upgrade when available & unoccluded.
        if let chrome = painter.chrome, chrome.covers(stripRect), !painter.isOccluded(stripRect) {
            // When width is wide and segmentCount is automatic, use a 2-cell pitch (0.25 inset,
            // 1.50 width) so every integer and half-integer glyphWidth (e.g. 6.5, 7.5, 8.5px)
            // maps to strictly identical pixel widths and gaps with zero "pairs of two" aliasing.
            let useDoublePitch = (segmentCount == nil) && available >= 20
            let count = segmentCount.map { min(available, max(1, $0)) } ?? (useDoublePitch ? (available / 2) : available)
            let pitch: Double = useDoublePitch ? 2.0 : (Double(available) / Double(count))
            let bezelWidth = useDoublePitch ? Double(count * 2) : Double(available)

            let litPrimary = value.map { Self.litCount(for: ramp.fraction(for: $0), count: count) } ?? 0
            let litSecondaryTotal: Int = {
                guard let sec = secondaryValue, sec > 0 else { return litPrimary }
                let base = value ?? ramp.range.lowerBound
                return max(litPrimary, Self.litCount(for: ramp.fraction(for: base + sec), count: count))
            }()
            let peakIdx = peak.flatMap { segmentIndex(for: $0, count: count) }
            let recentIdx = recentPeak.flatMap { segmentIndex(for: $0, count: count) }

            painter.withBase(CellStyle()).fill(stripRect, with: .blank)
            chrome.rect(
                "bezel",
                ChromeRect(x: Double(stripStartX), y: Double(y) + 0.08, width: bezelWidth, height: 0.84),
                fill: ChromeColor(red: 0x0B, green: 0x0E, blue: 0x13),
                stroke: ChromeColor(red: 0x2A, green: 0x33, blue: 0x40),
                lineWidth: 0.04,
                radius: 0.14
            )
            let inset: Double = pitch >= 1.99 ? 0.25 : pitch * 0.22
            let segW: Double = max(0.30, pitch - inset * 2.0)
            for i in 0..<count {
                let frac = count > 1 ? Double(i) / Double(count - 1) : 0
                let isPrimaryLit = i < litPrimary
                let isSecondaryLit = !isPrimaryLit && i < litSecondaryTotal
                let isPeakLit = (i == peakIdx) || (i == recentIdx)
                let fill = segmentChromeColor(
                    fraction: frac,
                    isPrimaryLit: isPrimaryLit,
                    isSecondaryLit: isSecondaryLit,
                    isPeakLit: isPeakLit
                )
                chrome.rect(
                    "seg_\(i)",
                    ChromeRect(
                        x: Double(stripStartX) + Double(i) * pitch + inset,
                        y: Double(y) + 0.18,
                        width: segW,
                        height: 0.64
                    ),
                    fill: fill,
                    radius: 0.14
                )
            }
            return
        }

        let count = segmentCount.map { min(available, max(1, $0)) } ?? available
        let litPrimary = value.map { Self.litCount(for: ramp.fraction(for: $0), count: count) } ?? 0
        let litSecondaryTotal: Int = {
            guard let sec = secondaryValue, sec > 0 else { return litPrimary }
            let base = value ?? ramp.range.lowerBound
            return max(litPrimary, Self.litCount(for: ramp.fraction(for: base + sec), count: count))
        }()
        let peakIdx = peak.flatMap { segmentIndex(for: $0, count: count) }
        let recentIdx = recentPeak.flatMap { segmentIndex(for: $0, count: count) }

        // Tier 1: ANSI / Unicode cells (or ASCII fallback).
        let litGlyph: Character = asciiFallback ? "#" : "▮"
        let unlitGlyph: Character = asciiFallback ? "." : "▮"
        for i in 0..<count {
            let frac = count > 1 ? Double(i) / Double(count - 1) : 0
            let isPrimaryLit = i < litPrimary
            let isSecondaryLit = !isPrimaryLit && i < litSecondaryTotal
            let isPeakLit = (i == peakIdx) || (i == recentIdx)
            let lit = isPrimaryLit || isSecondaryLit || isPeakLit

            let fg: TerminalColor
            if isSecondaryLit && !isPeakLit {
                fg = .rgb(red: secondaryColor.red, green: secondaryColor.green, blue: secondaryColor.blue)
            } else {
                fg = ramp.terminalColor(at: frac, unlit: !lit, unlitScale: unlitOpacity)
            }
            let style = CellStyle(foreground: fg, flags: lit ? [] : [.dim])
            painter.set(
                TerminalCell(character: lit ? litGlyph : unlitGlyph, style: style),
                at: Point(x: stripStartX + i, y: y)
            )
        }
    }

    private func drawVertical(_ painter: Painter, theme: ResolvedTheme) {
        var stripTopY = 0
        var stripBottomY = bounds.size.height

        if let caption, !caption.isEmpty {
            let w = DisplayWidth.of(caption)
            let cx = max(0, (bounds.size.width - w) / 2)
            let topColor = captionColor ?? ramp.terminalColor(at: 1.0, unlit: false)
            painter.write(caption, at: Point(x: cx, y: 0), style: CellStyle(foreground: topColor))
            stripTopY = min(bounds.size.height, 1)
        }

        let readout = resolvedReadoutText()
        if let readout, !readout.isEmpty, bounds.size.height > stripTopY {
            let w = DisplayWidth.of(readout)
            let rx = max(0, (bounds.size.width - w) / 2)
            painter.write(readout, at: Point(x: rx, y: bounds.size.height - 1), style: readoutStyle(theme: theme))
            stripBottomY = max(stripTopY, bounds.size.height - 1)
        }

        let available = max(0, stripBottomY - stripTopY)
        guard available > 0 else { return }
        let count = segmentCount.map { min(available, max(1, $0)) } ?? available
        let barX = bounds.size.width / 2

        let litPrimary = value.map { Self.litCount(for: ramp.fraction(for: $0), count: count) } ?? 0
        let litSecondaryTotal: Int = {
            guard let sec = secondaryValue, sec > 0 else { return litPrimary }
            let base = value ?? ramp.range.lowerBound
            return max(litPrimary, Self.litCount(for: ramp.fraction(for: base + sec), count: count))
        }()
        let peakIdx = peak.flatMap { segmentIndex(for: $0, count: count) }
        let recentIdx = recentPeak.flatMap { segmentIndex(for: $0, count: count) }

        let stripRect = Rect(x: barX, y: stripTopY, width: 1, height: count)

        if let chrome = painter.chrome, chrome.covers(stripRect), !painter.isOccluded(stripRect) {
            painter.withBase(CellStyle()).fill(stripRect, with: .blank)
            chrome.rect(
                "bezel",
                ChromeRect(x: Double(barX) + 0.08, y: Double(stripTopY), width: 0.84, height: Double(count)),
                fill: ChromeColor(red: 0x0B, green: 0x0E, blue: 0x13),
                stroke: ChromeColor(red: 0x2A, green: 0x33, blue: 0x40),
                lineWidth: 0.04,
                radius: 0.14
            )
            for i in 0..<count {
                // i = 0 is bottom segment; row y grows downward.
                let row = stripTopY + (count - 1 - i)
                let frac = count > 1 ? Double(i) / Double(count - 1) : 0
                let isPrimaryLit = i < litPrimary
                let isSecondaryLit = !isPrimaryLit && i < litSecondaryTotal
                let isPeakLit = (i == peakIdx) || (i == recentIdx)
                let fill = segmentChromeColor(
                    fraction: frac,
                    isPrimaryLit: isPrimaryLit,
                    isSecondaryLit: isSecondaryLit,
                    isPeakLit: isPeakLit
                )
                chrome.rect(
                    "seg_\(i)",
                    ChromeRect(
                        x: Double(barX) + 0.16,
                        y: Double(row) + 0.14,
                        width: 0.68,
                        height: 0.72
                    ),
                    fill: fill,
                    radius: 0.10
                )
            }
            return
        }

        let litGlyph: Character = asciiFallback ? "#" : "▬"
        let unlitGlyph: Character = asciiFallback ? "." : "▬"
        for i in 0..<count {
            let row = stripTopY + (count - 1 - i)
            let frac = count > 1 ? Double(i) / Double(count - 1) : 0
            let isPrimaryLit = i < litPrimary
            let isSecondaryLit = !isPrimaryLit && i < litSecondaryTotal
            let isPeakLit = (i == peakIdx) || (i == recentIdx)
            let lit = isPrimaryLit || isSecondaryLit || isPeakLit

            let fg: TerminalColor
            if isSecondaryLit && !isPeakLit {
                fg = .rgb(red: secondaryColor.red, green: secondaryColor.green, blue: secondaryColor.blue)
            } else {
                fg = ramp.terminalColor(at: frac, unlit: !lit, unlitScale: unlitOpacity)
            }
            let style = CellStyle(foreground: fg, flags: lit ? [] : [.dim])
            painter.set(
                TerminalCell(character: lit ? litGlyph : unlitGlyph, style: style),
                at: Point(x: barX, y: row)
            )
        }
    }

    private func segmentChromeColor(
        fraction: Double,
        isPrimaryLit: Bool,
        isSecondaryLit: Bool,
        isPeakLit: Bool
    ) -> ChromeColor {
        if isSecondaryLit && !isPeakLit {
            return secondaryColor
        }
        let base = ramp.chromeColor(at: fraction)
        if isPrimaryLit || isPeakLit {
            return base
        }
        let scale = min(1, max(0.10, unlitOpacity))
        return ChromeColor(
            red: UInt8(clamping: Int((Double(base.red) * scale).rounded())),
            green: UInt8(clamping: Int((Double(base.green) * scale).rounded())),
            blue: UInt8(clamping: Int((Double(base.blue) * scale).rounded())),
            alpha: 255
        )
    }
}
