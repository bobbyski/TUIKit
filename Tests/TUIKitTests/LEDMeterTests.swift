// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

import Foundation
import Testing
@testable import TUIKit

@MainActor
private func renderControl(
    _ view: TUIView,
    size: Size,
    chrome: Bool = false
) -> (buffer: CellBuffer, chrome: [ChromeCommand]) {
    let window = Window(frame: Rect(origin: .zero, size: size))
    view.frame = Rect(origin: .zero, size: size)
    window.addSubview(view)
    let renderer = SceneRenderer(root: window)
    renderer.chromeEnabled = chrome
    let buffer = renderer.render(size: size)
    return (buffer, renderer.chromeCommands)
}

// MARK: - LEDMeter Tier 1 (ANSI / Unicode Cells)

@Test @MainActor func horizontalLEDMeterLitRunDimRampAndDualVUPeaks() {
    let meter = LEDMeter(axis: .horizontal, ramp: .load.withRange(0...125), value: 40)
    meter.peak = 88        // linear estimate
    meter.recentPeak = 105 // weighted estimate
    meter.valueText = nil  // pure 20-cell segment strip
    meter.segmentCount = 20

    let (buf, chrome) = renderControl(meter, size: Size(width: 20, height: 1), chrome: false)
    #expect(chrome.isEmpty)

    // Value 40/125 = 0.32 -> 6 lit segments (indices 0..<6).
    let expectedLit = LEDMeter.litCount(for: meter.ramp.fraction(for: 40), count: 20)
    let peakIdx = meter.segmentIndex(for: 88, count: 20)!
    let recentIdx = meter.segmentIndex(for: 105, count: 20)!

    #expect(expectedLit == 6)
    #expect(peakIdx > expectedLit)
    #expect(recentIdx > peakIdx)

    for x in 0..<20 {
        let cell = buf[Point(x: x, y: 0)]
        #expect(cell.character == "▮")
        let shouldBeLit = (x < expectedLit) || (x == peakIdx) || (x == recentIdx)
        if shouldBeLit {
            #expect(!cell.style.flags.contains(.dim), "cell \(x) should be lit")
        } else {
            #expect(cell.style.flags.contains(.dim), "cell \(x) should stay dim")
        }
    }
}

@Test @MainActor func horizontalLEDMeterNilReadingShowsDimRampAndDash() {
    let meter = LEDMeter(axis: .horizontal, ramp: .load, value: nil)
    let (buf, _) = renderControl(meter, size: Size(width: 14, height: 1))
    let line = buf.textLines()[0]
    #expect(line.hasSuffix("—"))
    // Every segment cell stays dim (instrument stays visibly alive).
    for x in 0..<12 {
        #expect(buf[Point(x: x, y: 0)].style.flags.contains(.dim))
    }
}

@Test @MainActor func horizontalLEDMeterBoldRampColoredReadoutAndAsciiFallback() {
    let meter = LEDMeter(axis: .horizontal, ramp: .load.withRange(0...125), value: 10)
    meter.customReadout = "10%/125%"
    meter.boldRampColoredReadout = true
    meter.readoutColorValue = 125
    meter.asciiFallback = true

    let (buf, _) = renderControl(meter, size: Size(width: 24, height: 1))
    let line = buf.textLines()[0]
    #expect(line.contains("#"))
    #expect(line.contains("."))
    #expect(line.hasSuffix("10%/125%"))

    // Trailing readout cell is bold and tinted red (top of .load ramp for readoutColorValue 125).
    let readoutCell = buf[Point(x: 23, y: 0)]
    #expect(readoutCell.style.flags.contains(.bold))
    #expect(readoutCell.style.foreground == meter.ramp.terminalColor(at: 1.0, unlit: false))
}

@Test @MainActor func ledMeterAutoPeakHoldsAndDecays() {
    var clock = Date(timeIntervalSince1970: 1_000)
    let meter = LEDMeter(axis: .horizontal, ramp: .load, value: 80)
    meter.now = { clock }
    meter.showsPeak = true
    meter.peakHold = 1.5
    meter.peakDecay = 0.5
    meter.value = 80
    meter.value = 20

    // Still holding within peakHold.
    clock = clock.addingTimeInterval(1.0)
    #expect(meter.peak == 80)

    // 0.5 s past hold -> drops 0.5 * 0.5 * 100 = 25 -> 55.
    clock = clock.addingTimeInterval(1.0)
    #expect(abs((meter.peak ?? 0) - 55) < 0.01)

    // Eventually settles at current value (20).
    clock = clock.addingTimeInterval(5.0)
    #expect(meter.peak == 20)
}

@Test @MainActor func verticalLEDMeterFillsBottomToTopWithStackedSecondaryBand() {
    let chats = LEDMeter(axis: .vertical, ramp: .chats, value: 2)
    chats.secondaryValue = 1
    chats.caption = "CH"
    chats.valueText = { "\(Int($0))" }
    chats.segmentCount = 4

    let (buf, _) = renderControl(chats, size: Size(width: 3, height: 6))
    let lines = buf.textLines()
    #expect(lines[0].contains("CH"))
    #expect(lines[5].contains("2"))

    // Segments live at rows 1..4 (row 4 = bottom = index 0, row 1 = top = index 3).
    // value 2/8 -> 1 lit primary at index 0 (row 4), value+sec 3/8 -> 2 total -> index 1 (row 3) amber.
    #expect(!buf[Point(x: 1, y: 4)].style.flags.contains(.dim))
    #expect(!buf[Point(x: 1, y: 3)].style.flags.contains(.dim))
    #expect(buf[Point(x: 1, y: 3)].style.foreground == .rgb(
        red: chats.secondaryColor.red,
        green: chats.secondaryColor.green,
        blue: chats.secondaryColor.blue
    ))
    #expect(buf[Point(x: 1, y: 1)].style.flags.contains(.dim))
}

// MARK: - LEDMeter Tier 2 (VectorTerminal VTG Chrome)

@Test @MainActor func ledMeterEmitsVTGChromeBezelAndSegmentsWhenEnabled() {
    let meter = LEDMeter(axis: .horizontal, ramp: .load, value: 60)
    meter.peak = 90
    meter.valueText = nil
    meter.segmentCount = 10

    let (_, chrome) = renderControl(meter, size: Size(width: 10, height: 1), chrome: true)
    #expect(chrome.contains { $0.id.contains("bezel") })
    let segCommands = chrome.filter { $0.id.contains("seg_") }
    #expect(segCommands.count == 10)

    // Wide automatic-count meter at half-integer glyphWidth (7.5px) must produce strictly equal
    // pixel widths and pixel gaps with zero "groups of two" rounding aliasing.
    let wide = LEDMeter(axis: .horizontal, ramp: .load, value: 50)
    wide.valueText = nil
    let (_, wideChrome) = renderControl(wide, size: Size(width: 40, height: 1), chrome: true)
    let mapper = CellPixelMapper(glyphWidth: 7.5, glyphHeight: 15.0)
    let pixelRects: [(x: Int, y: Int, width: Int, height: Int)] = wideChrome.compactMap { cmd in
        guard cmd.id.contains("seg_"), case .rect(let r, _, _, _, _, _) = cmd.shape else { return nil }
        return mapper.rect(r)
    }
    #expect(pixelRects.count == 20)
    let widths = Set(pixelRects.map(\.width))
    let gaps = Set(zip(pixelRects, pixelRects.dropFirst()).map { $1.x - ($0.x + $0.width) })
    #expect(widths.count == 1, "all LED segments must have identical pixel width")
    #expect(gaps.count == 1, "all gaps between LED segments must be identical (no pairs of two)")
}

// MARK: - LEDLamp & LEDHeader

@Test @MainActor func ledLampStatesFaultRedAndReduceMotionBlink() {
    let lamp = LEDLamp(color: LEDLamp.greenColor, state: .on, blinks: true)
    lamp.label = "LIVE"

    let (onBuf, _) = renderControl(lamp, size: Size(width: 8, height: 1))
    #expect(onBuf[Point(x: 0, y: 0)].character == "◉")
    #expect(onBuf.textLines()[0].contains("LIVE"))

    lamp.advanceBlinkPhase()
    #expect(!lamp.isLit)
    let (dimBuf, _) = renderControl(lamp, size: Size(width: 8, height: 1))
    #expect(dimBuf[Point(x: 0, y: 0)].character == "○")

    // Reduce Motion keeps a blinking lamp steadily lit.
    lamp.reduceMotion = true
    lamp.advanceBlinkPhase()
    #expect(lamp.isLit)

    // Fault is always red regardless of configured color.
    lamp.state = .fault
    #expect(lamp.activeChromeColor == LEDLamp.redColor)

    // VTG chrome emits bulb + specular core circles when lit.
    let (_, chrome) = renderControl(lamp, size: Size(width: 8, height: 1), chrome: true)
    #expect(chrome.contains { $0.id.contains("bulb") })
    #expect(chrome.contains { $0.id.contains("core") })
}

@Test @MainActor func ledHeaderRendersUppercaseTitleRuleAndTrailing() {
    let header = LEDHeader("Claude", trailing: "138%")
    let (buf, _) = renderControl(header, size: Size(width: 20, height: 1))
    let line = buf.textLines()[0]
    #expect(line.hasPrefix("CLAUDE"))
    #expect(line.hasSuffix("138%"))
    #expect(line.contains("─"))
}
