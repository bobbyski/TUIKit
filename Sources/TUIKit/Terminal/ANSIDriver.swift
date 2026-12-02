// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

import Dispatch
import Foundation
import VectorTerminalSDK

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
// Static Linux (the musl SDK): the same C library under its own module name.
import Musl
#elseif os(Windows)
import WinSDK
#endif

/// Terminal driver for real ANSI/VT terminals on macOS and Linux.
///
/// The driver owns all terminal state: raw mode via termios, the alternate
/// screen, cursor visibility, SGR mouse reporting, size probing, and
/// SIGWINCH resize handling. Bytes are read through a non-blocking file
/// descriptor and a `DispatchSourceRead` — never a synchronous `read()` on a
/// calling thread — and decoded by the pure `ANSIInputDecoder`, honoring the
/// framework's never-block requirement. Output writes happen on a dedicated
/// dispatch queue behind `await`, so no cooperative thread ever blocks on
/// terminal I/O.
///
/// `present(_:)` is damage-diffed: rows are compared against the previous
/// frame and only changed ones are rewritten (`ANSIEncoder.frame`), so an
/// idle app writes nothing and a one-cell change costs one row.
public actor ANSIDriver: TerminalDriver {
    /// Errors produced by the ANSI driver.
    public enum DriverError: Error, Equatable, Sendable {
        /// `begin()` was called while the driver was already active.
        case alreadyBegan

        /// Standard input/output is not a terminal.
        case notATerminal
    }

    private let inputDescriptor: Int32 = STDIN_FILENO
    private let outputDescriptor: Int32 = STDOUT_FILENO
    private let outputQueue = DispatchQueue(label: "tuikit.ansidriver.output")
    private let inputQueue = DispatchQueue(label: "tuikit.ansidriver.input")

    #if os(Windows)
    // The console's modes as begin() found them: Windows has no termios, and
    // VectorTerminalSDK's raw mode is the console's equivalent of cfmakeraw.
    private var originalConsole: TerminalRawMode?
    // Windows has no dispatch read source for a console, so a thread reads it.
    private var consolePump: ConsoleInputPump?
    #else
    private var originalTermios: termios?
    // Preserve the caller's file flags across suspend and final shutdown.
    private var originalInputFlags: Int32?
    #endif
    private var decoder = ANSIInputDecoder()
    private var readSource: (any DispatchSourceRead)?
    // SIGWINCH on POSIX; on Windows, a timer that looks at the console's size.
    private var resizeSource: (any DispatchSourceProtocol)?

    // Ordered hand-off from the read source to the decoder. Chunks are
    // yielded into this stream ON the serial input queue and consumed by
    // ONE long-lived task, so they decode strictly in arrival order.
    // (The earlier shape — an unstructured `Task { consume(bytes) }` per
    // read event — had no ordering guarantee between tasks: two reordered
    // chunks could feed a control-string terminator before its opener,
    // parking the decoder in the payload-swallowing state and leaving the
    // app deaf to every key after it.)
    private var inputChunks: AsyncStream<[UInt8]>.Continuation?
    private var decodeTask: Task<Void, Never>?

    // The rows last written, for damage diffing in `present(_:)`. `nil`
    // whenever the terminal's actual content is unknown — before the first
    // frame, after resume() (a child owned the screen), and after a resize
    // (terminals crop, pad, or reflow the alternate screen on their own) —
    // which forces the next present to paint everything.
    private var presentedLines: [String]?
    private var continuations: [Int: AsyncStream<TerminalInput>.Continuation] = [:]
    private var nextContinuationID = 0
    private var currentSize = Size(width: 80, height: 24)
    private var isActive = false
    private var escapeGeneration = 0

    // Whether the VTG probe found a VectorTerminal (Phase 10). The canvas
    // itself lives in `vtgState`, confined to the output queue.
    private var graphicsDetected = false

    // VTG canvas, glyph mapper, and last chrome frame. The class is only
    // ever touched on `outputQueue`, which is what makes the @unchecked
    // Sendable sound — the actor never reads it directly.
    private let vtgState = VTGState()

    private final class VTGState: @unchecked Sendable {
        var canvas: VectorTerminalCanvas?
        var mapper: CellPixelMapper?
        var previous: [ChromeCommand] = []
        var capabilities: GraphicsCapabilities?
        var uploadedAssets: Set<String> = []
    }

    // VTGOutput writing straight to the terminal descriptor, waiting out
    // EAGAIN like the driver's own writes (stdin's O_NONBLOCK is shared).
    private final class FDSink: VTGOutput {
        private let descriptor: Int32

        init(descriptor: Int32) {
            self.descriptor = descriptor
        }

        func write(_ data: Data) {
            #if os(Windows)
            ANSIDriver.writeAll([UInt8](data))
            #else
            let bytes = [UInt8](data)
            var offset = 0

            while offset < bytes.count {
                let written = bytes[offset...].withUnsafeBytes { pointer -> Int in
                    #if canImport(Darwin)
                    Darwin.write(descriptor, pointer.baseAddress, pointer.count)
                    #elseif canImport(Musl)
                    Musl.write(descriptor, pointer.baseAddress, pointer.count)
                    #else
                    Glibc.write(descriptor, pointer.baseAddress, pointer.count)
                    #endif
                }

                if written > 0 {
                    offset += written
                    continue
                }

                if written == -1, errno == EAGAIN || errno == EWOULDBLOCK {
                    var descriptorSet = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&descriptorSet, 1, 100)
                    continue
                }

                break
            }
            #endif
        }
    }

    /// How the app occupies the terminal.
    public enum Presentation: Hashable, Sendable {
        /// The alternate screen: the whole terminal, restored on exit.
        case fullScreen

        /// The next `rows` lines at the cursor, inside the normal scrolling
        /// screen — a quick parameter prompt for a utility. The lines stay
        /// on screen when the app ends, and the cursor is left on the line
        /// BELOW the last one drawn, so the shell continues right under it.
        /// Cells only: no alternate screen, no VTG chrome.
        case inline(rows: Int)
    }

    /// Full screen, or inline at the cursor.
    public let presentation: Presentation

    // Terminal row (0-based) where the app's row 0 lands; 0 when full screen.
    private var inlineOrigin = 0

    /// Creates an ANSI driver bound to standard input and output.
    ///
    /// - Parameter presentation: Full screen (the default) or inline.
    public init(presentation: Presentation = .fullScreen) {
        self.presentation = presentation
    }

    // MARK: - TerminalDriver

    /// Current terminal size in cells.
    public var size: Size {
        currentSize
    }

    /// Enters raw mode, switches to the alternate screen, and starts the
    /// asynchronous input pipeline.
    ///
    /// - Throws: `DriverError.notATerminal` when stdin/stdout is not a TTY,
    ///   or `DriverError.alreadyBegan` when already active.
    public func begin() async throws {
        guard !isActive else {
            throw DriverError.alreadyBegan
        }

        #if os(Windows)
        // Both ends must be a console; raw mode also turns on VT output and
        // UTF-8, which is what makes the escape sequences below render.
        var consoleMode: DWORD = 0
        guard GetConsoleMode(GetStdHandle(STD_INPUT_HANDLE), &consoleMode),
              GetConsoleMode(GetStdHandle(STD_OUTPUT_HANDLE), &consoleMode),
              let raw = TerminalRawMode.enter() else {
            throw DriverError.notATerminal
        }
        originalConsole = raw
        #else
        guard isatty(inputDescriptor) == 1, isatty(outputDescriptor) == 1 else {
            throw DriverError.notATerminal
        }

        var raw = termios()
        tcgetattr(inputDescriptor, &raw)
        originalTermios = raw
        cfmakeraw(&raw)
        tcsetattr(inputDescriptor, TCSANOW, &raw)

        // Non-blocking reads: the dispatch source tells us when bytes exist,
        // and the read call itself can never park a thread.
        let flags = fcntl(inputDescriptor, F_GETFL)
        if flags != -1 { originalInputFlags = flags }
        _ = fcntl(inputDescriptor, F_SETFL, flags | O_NONBLOCK)
        #endif

        isActive = true
        presentedLines = nil

        switch presentation {
        case .fullScreen:
            // Alternate screen, hidden cursor, SGR mouse reporting.
            await write("\u{1B}[?1049h\u{1B}[?25l\u{1B}[?1002h\u{1B}[?1006h\u{1B}[2J\u{1B}[H")

            // Probe AFTER switching to the alternate screen: it reflects the full
            // window, whereas a probe on a normal screen with heavy scrollback can
            // report a reduced content area.
            currentSize = Self.probeSize(descriptor: outputDescriptor) ?? currentSize

            // Probe for VectorTerminal Graphics BEFORE the read source starts —
            // the probe reads its own APC responses from stdin, and a running
            // read source would consume them (Phase 10.1).
            graphicsDetected = await probeGraphics()

        case .inline(let rows):
            // Stay on the normal screen: hidden cursor and mouse reporting
            // only. Find the cursor, make room below it (scrolling if the
            // prompt would run off the bottom), and claim those rows.
            await write("\u{1B}[?25l\u{1B}[?1002h\u{1B}[?1006h")
            let terminalSize = Self.probeSize(descriptor: outputDescriptor) ?? currentSize
            let report = await readCursorReport() ?? (row: terminalSize.height, column: 1)
            let placement = Self.inlinePlacement(
                cursorRow: report.row, cursorColumn: report.column,
                terminalRows: terminalSize.height, rows: rows
            )

            if placement.newlines > 0 {
                await write(String(repeating: "\n", count: placement.newlines))
            }

            inlineOrigin = placement.origin
            currentSize = Size(width: terminalSize.width, height: placement.height)
            graphicsDetected = false   // cells only, by design
        }

        startReadSource()
        startResizeSource()
    }

    /// Hands the terminal back to the shell without ending the session.
    ///
    /// Unlike ``end()``, the input-stream continuations are left OPEN, so the
    /// app's run loop survives and ``resume()`` can pick it up again.
    public func suspend() async {
        guard isActive else {
            return
        }

        stopReadSource()
        resizeSource?.cancel()
        resizeSource = nil

        // Disable mouse, show cursor, leave the alternate screen — the
        // child program gets a normal terminal in its normal state.
        await write("\u{1B}[?1006l\u{1B}[?1002l\u{1B}[?25h\u{1B}[?1049l")

        #if os(Windows)
        // The child gets the console as the shell left it.
        originalConsole?.restore()
        #else
        // Blocking stdin again: the child does its own reads, and a
        // non-blocking descriptor it did not ask for would break it.
        if let flags = originalInputFlags {
            _ = fcntl(inputDescriptor, F_SETFL, flags)
        }

        if var original = originalTermios {
            tcsetattr(inputDescriptor, TCSANOW, &original)
        }
        #endif

        isActive = false
    }

    /// Retakes the terminal after ``suspend()``.
    ///
    /// The window may have been resized while the child owned the screen, so
    /// the size is re-probed; callers redraw from scratch.
    public func resume() async {
        #if os(Windows)
        guard !isActive, originalConsole != nil else {
            return   // never began, or never suspended
        }

        // Raw again; the modes to restore are still the ones begin() found.
        _ = TerminalRawMode.enter()
        #else
        guard !isActive, originalTermios != nil else {
            return   // never began, or never suspended
        }

        var raw = termios()
        tcgetattr(inputDescriptor, &raw)
        cfmakeraw(&raw)
        tcsetattr(inputDescriptor, TCSANOW, &raw)

        let flags = fcntl(inputDescriptor, F_GETFL)
        _ = fcntl(inputDescriptor, F_SETFL, flags | O_NONBLOCK)
        #endif

        isActive = true
        presentedLines = nil

        await write("\u{1B}[?1049h\u{1B}[?25l\u{1B}[?1002h\u{1B}[?1006h\u{1B}[2J\u{1B}[H")
        currentSize = Self.probeSize(descriptor: outputDescriptor) ?? currentSize

        // A half-typed escape sequence from before the handover would now be
        // decoded against unrelated bytes.
        decoder = ANSIInputDecoder()

        startReadSource()
        startResizeSource()
    }

    /// Restores the terminal and stops the input pipeline.
    ///
    /// Safe to call unconditionally, including after a failed `begin()`.
    public func end() async {
        StopTrace.log("ANSIDriver.end(): sources cancelling")
        stopReadSource()
        resizeSource?.cancel()
        resizeSource = nil

        // Remove any retained vector chrome before leaving the screen.
        if graphicsDetected {
            let state = vtgState

            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                outputQueue.async {
                    state.canvas?.clear()
                    // Stop the terminal replying before we hand it back.
                    //
                    // VTG replies are only meaningful to the app that asked.
                    // Anything still on its way once this process is gone is
                    // delivered to whatever owns the terminal next — the
                    // user's shell — which treats what it is given as typed
                    // input, so the prompt fills with
                    // `VTG;frameStarted,id=…,timeout=250`.
                    //
                    // After detaching the terminal still *applies* what it is
                    // sent, which is why the clear() above still lands; it
                    // simply stops answering. Hosts also mute on their own
                    // when the foreground process changes, which is what
                    // covers a signalled program — this is the polite half.
                    state.canvas?.detach()
                    state.canvas = nil
                    state.mapper = nil
                    state.previous = []
                    continuation.resume()
                }
            }

            graphicsDetected = false
            StopTrace.log("ANSIDriver.end(): VTG scene cleared")
        }

        if isActive {
            switch presentation {
            case .fullScreen:
                // Disable mouse, show cursor, leave the alternate screen.
                await write("\u{1B}[?1006l\u{1B}[?1002l\u{1B}[?25h\u{1B}[?1049l")

            case .inline:
                // Leave the prompt on screen; park the cursor on the line
                // BELOW the last drawn row (scrolling one line when that row
                // was the terminal's last), reset attributes, restore modes.
                let terminalRows = Self.probeSize(descriptor: outputDescriptor)?.height ?? currentSize.height
                let below = inlineOrigin + currentSize.height
                let row = min(below, terminalRows - 1)
                var sequence = "\u{1B}[\(row + 1);1H\u{1B}[0m"

                if below >= terminalRows {
                    sequence += "\n"
                }

                await write(sequence + "\u{1B}[?1006l\u{1B}[?1002l\u{1B}[?25h")
            }

            StopTrace.log("ANSIDriver.end(): restore sequence written")
        }

        #if os(Windows)
        originalConsole?.restore()
        originalConsole = nil
        #else
        if var original = originalTermios {
            tcsetattr(inputDescriptor, TCSANOW, &original)
            originalTermios = nil
        }

        if let flags = originalInputFlags {
            _ = fcntl(inputDescriptor, F_SETFL, flags)
            originalInputFlags = nil
        }
        #endif

        isActive = false

        for continuation in continuations.values {
            continuation.finish()
        }

        continuations.removeAll()
    }

    /// Presents a buffer, repainting only the rows that changed.
    ///
    /// The first frame after `begin()`/`resume()` — and after a resize,
    /// when the terminal may have reflowed or cleared on its own — paints
    /// everything; after that, unchanged rows write nothing. An idle app
    /// with one live cell (a clock) costs the terminal a row a second
    /// instead of a full screen a second.
    ///
    /// - Parameter buffer: Composed cells to display.
    public func present(_ buffer: CellBuffer) async {
        let lines = ANSIEncoder.encode(buffer)
        let frame = ANSIEncoder.frame(lines: lines, previous: presentedLines, originRow: inlineOrigin)
        presentedLines = lines

        guard !frame.isEmpty else {
            return
        }

        await write(frame)
    }

    /// Updates the terminal cursor.
    ///
    /// - Parameter cursor: Cursor position and visibility.
    public func setCursor(_ cursor: TerminalCursor) async {
        var sequence = "\u{1B}[\(inlineOrigin + cursor.position.y + 1);\(cursor.position.x + 1)H"
        sequence += cursor.isVisible ? "\u{1B}[?25h" : "\u{1B}[?25l"
        await write(sequence)
    }

    /// Places text on the system clipboard via OSC 52.
    ///
    /// Modern terminals (Terminal.app, iTerm2, kitty, …) apply OSC 52 to the
    /// real clipboard, including across ssh. Terminals without support
    /// ignore the sequence harmlessly.
    ///
    /// - Parameter text: Text to place on the clipboard.
    public func setClipboard(_ text: String) async {
        let encoded = Data(text.utf8).base64EncodedString()
        await write("\u{1B}]52;c;\(encoded)\u{07}")
    }

    // MARK: - VTG Chrome (Phase 10)

    /// Whether the begin-time probe found a VectorTerminal.
    public var supportsGraphicsChrome: Bool {
        graphicsDetected
    }

    /// What that VectorTerminal said it can do.
    ///
    /// Asked once during the probe, inside a budget already being spent on
    /// two round trips — and treated as optional: a terminal that draws
    /// images but will not answer the question reports the baseline rather
    /// than nothing, because "it draws images, we do not know what else" is
    /// the true statement and refusing to draw anything would be a worse one.
    public var graphicsCapabilities: GraphicsCapabilities? {
        graphicsDetected ? (vtgState.capabilities ?? .baseline) : nil
    }

    // Detects VTG support and glyph metrics on the output queue, where the
    // probe's blocking poll-with-deadline reads cannot park a cooperative
    // thread. Runs before the read source exists, so the APC responses on
    // stdin are the probe's to consume. `TUIKIT_VTG=0` opts out entirely.
    /// Appends one line of probe progress to `$TUIKIT_VTG_LOG`, when set.
    ///
    /// The probe's outcome is otherwise a silent boolean, and "my charts
    /// are drawing cells" has three possible causes — no VectorTerminal,
    /// no glyph metrics, or the opt-out — that look identical on screen.
    /// A terminal that answers nothing writes nothing beyond the first
    /// line, which is itself the answer.
    static func logProbe(_ message: String) {
        guard let path = ProcessInfo.processInfo.environment["TUIKIT_VTG_LOG"] else {
            return
        }

        let line = Data("vtg probe: \(message)\n".utf8)
        if let handle = FileHandle(forWritingAtPath: path) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: URL(fileURLWithPath: path))
        }
    }

    private func probeGraphics() async -> Bool {
        guard ProcessInfo.processInfo.environment["TUIKIT_VTG"] != "0" else {
            Self.logProbe("skipped — TUIKIT_VTG=0")
            return false
        }

        let state = vtgState
        let descriptor = outputDescriptor

        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            outputQueue.async {
                let sink = FDSink(descriptor: descriptor)

                // Not a VectorTerminal → no VTG bytes beyond this one probe.
                guard let canvas = try? VectorTerminalCanvas(
                    input: .standardInput,
                    output: sink,
                    timeoutMilliseconds: 400
                ) else {
                    Self.logProbe("capabilities: no answer — not a VectorTerminal (or slower than 400 ms)")
                    continuation.resume(returning: false)
                    return
                }
                Self.logProbe("capabilities: answered")

                // Chrome must sit exactly behind text; without real glyph
                // metrics, alignment would be a guess — treat as unsupported.
                guard let glyph = canvas.queryTerminalWSize(timeoutMilliseconds: 400),
                      glyph.width > 0, glyph.height > 0 else {
                    Self.logProbe("glyph metrics: none — chrome cannot align, so cells it is")
                    continuation.resume(returning: false)
                    return
                }
                Self.logProbe("glyph metrics: \(glyph.width)x\(glyph.height)")

                // One more round trip, before the read source exists and
                // while the APC responses on stdin are still the probe's to
                // consume. A terminal that does not answer leaves this nil
                // and the baseline stands.
                let reported = canvas.queryCapabilityInfo(timeoutMilliseconds: 400)
                Self.logProbe("capability info: \(reported == nil ? "none — baseline stands" : "reported")")
                Self.logProbe("vector chrome ACTIVE")

                canvas.clear()
                state.canvas = canvas
                state.mapper = CellPixelMapper(glyphWidth: glyph.width, glyphHeight: glyph.height)
                state.previous = []
                state.capabilities = reported.map(GraphicsCapabilities.init(reported:))
                continuation.resume(returning: true)
            }
        }
    }

    /// Presents one frame of vector chrome, following the reconciler's
    /// plan: identical frames write nothing; same-structure frames update
    /// only the changed shapes in place; reordered frames rebuild (delete
    /// all, redraw) so retained stacking matches cell compositing. Each
    /// write batch rides a VTG frame for tear-free updates.
    ///
    /// - Parameter commands: The frame's chrome, in draw order.
    public func presentChrome(_ commands: [ChromeCommand]) async {
        guard graphicsDetected else {
            return
        }

        let state = vtgState

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            outputQueue.async {
                defer {
                    continuation.resume()
                }

                guard let canvas = state.canvas, let mapper = state.mapper else {
                    return
                }

                let deletions: [String]
                let draws: [ChromeCommand]

                switch ChromeSceneReconciler.plan(previous: state.previous, current: commands) {
                case .unchanged:
                    return

                case .update(let changed):
                    deletions = []
                    draws = changed

                case .rebuild(let stale):
                    deletions = stale
                    draws = commands
                }

                canvas.startFrame(id: "tuikit-chrome")

                for id in deletions {
                    canvas.delete(id: id)
                }

                // Assets already sent, so a scroll moves twenty bytes rather
                // than re-sending the picture. Kept on the driver, because
                // "has this terminal seen these pixels" is a fact about the
                // terminal and about nothing above it.
                var uploaded = state.uploadedAssets

                for command in draws {
                    Self.draw(
                        command,
                        on: canvas,
                        mapper: mapper,
                        uploaded: &uploaded,
                        capabilities: state.capabilities ?? .baseline
                    )
                }

                state.uploadedAssets = uploaded

                canvas.endFrame(id: "tuikit-chrome")
                state.previous = commands
            }
        }
    }

    // One chrome command as SDK calls, in canvas pixels.
    private static func draw(
        _ command: ChromeCommand,
        on canvas: VectorTerminalCanvas,
        mapper: CellPixelMapper,
        uploaded: inout Set<String>,
        capabilities: GraphicsCapabilities
    ) {
        // Raster goes where the terminal can draw it, which is not always
        // the plane the view asked for (a Metal VectorTerminal draws no
        // images under the text). Shapes go exactly where they were sent.
        let plane: ChromeLayer = switch command.shape {
        case .image, .sprite: capabilities.rasterLayer(requested: command.layer)
        default: command.layer
        }
        let layer = plane == .underText ? VTGLayer.underText : VTGLayer.defaultOverlay

        switch command.shape {
        case .sprite(let rect, let asset):
            let pixels = mapper.rect(rect)

            // A terminal without sprite support draws the picture the plain
            // way, from the same bytes. An asset must never be the reason
            // something does not appear — that is the blank-region failure
            // capabilities exist to prevent.
            guard capabilities.supportsSprites else {
                var plain = capabilities
                plain.supportsSprites = false
                draw(
                    ChromeCommand(
                        id: command.id,
                        layer: command.layer,
                        shape: .image(rect, source: nil, data: asset.data, format: asset.format)
                    ),
                    on: canvas,
                    mapper: mapper,
                    uploaded: &uploaded,
                    capabilities: plain
                )
                return
            }

            // Uploaded once, keyed by the asset's own id: every later frame
            // that places it sends the placement and not the payload.
            if uploaded.insert(asset.id).inserted {
                switch asset.format {
                case .png:
                    canvas.uploadSprite(
                        id: asset.id,
                        width: asset.pixelWidth > 0 ? asset.pixelWidth : pixels.width,
                        height: asset.pixelHeight > 0 ? asset.pixelHeight : pixels.height,
                        pngData: asset.data
                    )

                case .jpeg:
                    canvas.uploadSprite(
                        id: asset.id,
                        width: asset.pixelWidth > 0 ? asset.pixelWidth : pixels.width,
                        height: asset.pixelHeight > 0 ? asset.pixelHeight : pixels.height,
                        jpegData: asset.data
                    )
                }
            }

            canvas.sprite(
                id: command.id,
                imageID: asset.id,
                x: pixels.x,
                y: pixels.y,
                anchorX: 0,
                anchorY: 0,
                layer: layer
            )

        case .image(let rect, let source, let data, let format):
            let pixels = mapper.rect(rect)

            // NOT YET HONOURED, and deliberately not faked: VTG's `image`
            // command takes an id, a format, a rect and a filter — there is
            // no source rectangle in the protocol, so a terminal cannot be
            // asked to crop. A partly-scrolled image is therefore still
            // scaled into what survives clipping, which is the squash R3
            // describes.
            //
            // The rect is carried anyway because the geometry is the hard
            // part and it is right: the day VTG grows a source parameter,
            // this switch is the only place that changes. Until then a
            // consumer can read it and decide for itself — which is what
            // TUIWebBrowser does, drawing a placeholder for anything not
            // wholly visible.
            _ = source

            switch format {
            case .png:
                canvas.image(
                    id: command.id,
                    x: pixels.x,
                    y: pixels.y,
                    width: pixels.width,
                    height: pixels.height,
                    pngData: data,
                    layer: layer
                )

            case .jpeg:
                canvas.image(
                    id: command.id,
                    x: pixels.x,
                    y: pixels.y,
                    width: pixels.width,
                    height: pixels.height,
                    jpegData: data,
                    layer: layer
                )
            }

        case .rect(let rect, let fill, let stroke, let lineWidth, let radius, let corners):
            let pixels = mapper.rect(rect)

            canvas.rect(
                id: command.id,
                x: pixels.x,
                y: pixels.y,
                width: pixels.width,
                height: pixels.height,
                stroke: stroke.map(vtgColor),
                fill: fill.map(vtgColor),
                lineWidth: max(1, mapper.scalar(lineWidth)),
                radius: corners.isEmpty ? 0 : mapper.scalar(radius),
                corners: cornersString(corners),
                layer: layer
            )

        case .circle(let center, let radius, let fill, let stroke, let lineWidth):
            let pixels = mapper.point(center)

            canvas.circle(
                id: command.id,
                cx: pixels.x,
                cy: pixels.y,
                radius: mapper.scalar(radius),
                stroke: stroke.map(vtgColor),
                fill: fill.map(vtgColor),
                lineWidth: max(1, mapper.scalar(lineWidth)),
                layer: layer
            )

        case .line(let from, let to, let color, let width):
            let a = mapper.point(from)
            let b = mapper.point(to)

            canvas.line(
                id: command.id,
                x1: a.x,
                y1: a.y,
                x2: b.x,
                y2: b.y,
                stroke: vtgColor(color),
                width: max(1, mapper.scalar(width)),
                layer: layer
            )

        case .polyline(let points, let color, let width):
            canvas.draw(
                id: command.id,
                points: points.map { point in
                    let pixel = mapper.point(point)
                    return VTGPoint(x: pixel.x, y: pixel.y)
                },
                stroke: vtgColor(color),
                width: max(1, mapper.scalar(width)),
                lineCap: .round,
                lineJoin: .round,
                layer: layer
            )

        case .polygon(let points, let fill, let stroke, let width):
            let payload = points.enumerated().map { index, point in
                let pixel = mapper.point(point)
                return "\(index == 0 ? "M" : "L") \(pixel.x) \(pixel.y)"
            }.joined(separator: " ") + " Z"

            canvas.path(
                id: command.id,
                payload: payload,
                stroke: stroke.map(vtgColor),
                fill: fill.map(vtgColor),
                lineWidth: max(1, mapper.scalar(width)),
                lineJoin: .round,
                layer: layer
            )

        case .sector(let center, let radius, let innerRadius, let start, let end, let fill):
            let pixelCenter = mapper.point(center)

            canvas.path(
                id: command.id,
                payload: ChromeSectorPath.payload(
                    centerX: Double(pixelCenter.x),
                    centerY: Double(pixelCenter.y),
                    radius: Double(mapper.scalar(radius)),
                    innerRadius: Double(mapper.scalar(innerRadius)),
                    start: start,
                    end: end
                ),
                stroke: nil,
                fill: vtgColor(fill),
                layer: layer
            )
        }
    }

    private static func vtgColor(_ color: ChromeColor) -> VTGColor {
        VTGColor(color.hexString)
    }

    // VTG's corner digits: 1 top-left, 2 top-right, 3 bottom-right,
    // 4 bottom-left; nil rounds all four.
    private static func cornersString(_ corners: ChromeCorners) -> String? {
        guard corners != .all else {
            return nil
        }

        var digits = ""
        if corners.contains(.topLeft) { digits += "1" }
        if corners.contains(.topRight) { digits += "2" }
        if corners.contains(.bottomRight) { digits += "3" }
        if corners.contains(.bottomLeft) { digits += "4" }
        return digits
    }

    /// Creates a stream of decoded input events.
    ///
    /// Streams finish when the driver ends.
    ///
    /// - Returns: Stream of decoded terminal input.
    public func inputStream() -> AsyncStream<TerminalInput> {
        AsyncStream { continuation in
            let id = nextContinuationID
            nextContinuationID += 1
            continuations[id] = continuation

            continuation.onTermination = { _ in
                Task { [weak self] in
                    await self?.removeContinuation(id)
                }
            }
        }
    }

    // MARK: - Input Pipeline

    // Starts the dispatch source that feeds decoder input.
    private func startReadSource() {
        let (chunks, continuation) = AsyncStream<[UInt8]>.makeStream()
        inputChunks = continuation

        decodeTask = Task { [weak self] in
            for await bytes in chunks {
                await self?.consume(bytes)
            }
        }

        #if os(Windows)
        // One thread hands over each burst in arrival order, as the read
        // source does on its serial queue.
        let pump = ConsoleInputPump()
        pump.start { bytes in
            continuation.yield(bytes)
        }
        consolePump = pump
        #else
        let source = DispatchSource.makeReadSource(
            fileDescriptor: inputDescriptor,
            queue: inputQueue
        )

        let descriptor = inputDescriptor

        source.setEventHandler {
            var bytes: [UInt8] = []
            var chunk = [UInt8](repeating: 0, count: 512)

            while true {
                let count = read(descriptor, &chunk, chunk.count)

                guard count > 0 else {
                    break
                }

                bytes.append(contentsOf: chunk[0..<count])
            }

            guard !bytes.isEmpty else {
                return
            }

            // Yielded on the serial input queue; the stream's FIFO buffer
            // preserves this order for the single decode task.
            continuation.yield(bytes)
        }

        source.activate()
        readSource = source
        #endif
    }

    // Stops the read pipeline started by `startReadSource()`.
    private func stopReadSource() {
        #if os(Windows)
        consolePump?.cancel()
        consolePump = nil
        #endif
        readSource?.cancel()
        readSource = nil
        inputChunks?.finish()
        inputChunks = nil
        decodeTask?.cancel()
        decodeTask = nil
    }

    // Decodes a chunk and publishes its events.
    private func consume(_ bytes: [UInt8]) {
        escapeGeneration += 1

        for event in decoder.feed(bytes) {
            publish(event)
        }

        // A trailing lone ESC is ambiguous; resolve it as the Escape key if
        // no more bytes arrive shortly. The wait is a suspension, not a
        // blocked thread.
        if decoder.hasPendingEscape {
            let generation = escapeGeneration

            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(25))
                await self?.flushPendingEscape(ifStillGeneration: generation)
            }
        }
    }

    // Flushes a pending ESC when no newer input has arrived.
    private func flushPendingEscape(ifStillGeneration generation: Int) {
        guard generation == escapeGeneration else {
            return
        }

        for event in decoder.flushPending() {
            publish(event)
        }
    }

    private func publish(_ event: TerminalInput) {
        var event = event

        // Inline: mouse rows arrive in terminal coordinates; the app's row 0
        // is `inlineOrigin`. Clicks outside the prompt are not its business.
        if case .inline = presentation, case .mouse(var mouse) = event {
            let row = mouse.position.y - inlineOrigin

            guard row >= 0, row < currentSize.height else {
                return
            }

            mouse.position = Point(x: mouse.position.x, y: row)
            event = .mouse(mouse)
        }

        for continuation in continuations.values {
            continuation.yield(event)
        }
    }

    // Asks the terminal where the cursor is (CPR) and reads the answer on the
    // output queue with a short deadline — before the read source exists, so
    // the reply is ours. `nil` when the terminal does not answer in time.
    private func readCursorReport() async -> (row: Int, column: Int)? {
        #if os(Windows)
        return await withCheckedContinuation { (continuation: CheckedContinuation<(row: Int, column: Int)?, Never>) in
            outputQueue.async {
                Self.writeAll(Array("\u{1B}[6n".utf8))

                var reader = TerminalInputReader()
                var collected: [UInt8] = []
                let deadline = Date().addingTimeInterval(0.3)

                while Date() < deadline {
                    let remaining = Int32(max(1, deadline.timeIntervalSinceNow * 1000))

                    guard reader.wait(timeoutMilliseconds: remaining) > 0 else {
                        break
                    }

                    guard let byte = reader.readByte() else {
                        continue
                    }

                    collected.append(byte)

                    if let report = Self.parseCursorReport(collected) {
                        continuation.resume(returning: report)
                        return
                    }
                }

                continuation.resume(returning: Self.parseCursorReport(collected))
            }
        }
        #else
        let input = inputDescriptor
        let output = outputDescriptor

        return await withCheckedContinuation { (continuation: CheckedContinuation<(row: Int, column: Int)?, Never>) in
            outputQueue.async {
                let query = Array("\u{1B}[6n".utf8)
                _ = query.withUnsafeBytes { pointer in
                    #if canImport(Darwin)
                    Darwin.write(output, pointer.baseAddress, pointer.count)
                    #elseif canImport(Musl)
                    Musl.write(output, pointer.baseAddress, pointer.count)
                    #else
                    Glibc.write(output, pointer.baseAddress, pointer.count)
                    #endif
                }

                var collected: [UInt8] = []
                var chunk = [UInt8](repeating: 0, count: 64)
                let deadline = Date().addingTimeInterval(0.3)

                while Date() < deadline {
                    var descriptorSet = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
                    let remaining = Int32(max(1, deadline.timeIntervalSinceNow * 1000))

                    guard poll(&descriptorSet, 1, remaining) > 0 else {
                        break
                    }

                    let count = read(input, &chunk, chunk.count)

                    guard count > 0 else {
                        continue
                    }

                    collected.append(contentsOf: chunk[0..<count])

                    if let report = Self.parseCursorReport(collected) {
                        continuation.resume(returning: report)
                        return
                    }
                }

                continuation.resume(returning: Self.parseCursorReport(collected))
            }
        }
        #endif
    }

    /// Parses a cursor position report (`ESC [ row ; col R`) out of bytes
    /// that may carry other input around it. 1-based, as the terminal says.
    static func parseCursorReport(_ bytes: [UInt8]) -> (row: Int, column: Int)? {
        var index = 0

        while index + 1 < bytes.count {
            if bytes[index] == 0x1B, bytes[index + 1] == UInt8(ascii: "[") {
                var cursor = index + 2
                var digits = ""

                while cursor < bytes.count {
                    let byte = bytes[cursor]

                    if byte == UInt8(ascii: "R") {
                        let parts = digits.split(separator: ";").compactMap { Int($0) }

                        if parts.count == 2 {
                            return (parts[0], parts[1])
                        }

                        break
                    }

                    guard byte == UInt8(ascii: ";") || (0x30...0x39).contains(byte) else {
                        break
                    }

                    digits.append(Character(UnicodeScalar(byte)))
                    cursor += 1
                }
            }

            index += 1
        }

        return nil
    }

    /// Where an inline prompt lands.
    ///
    /// The prompt starts on the cursor's line — or the next one, when the
    /// cursor sits mid-line after a partial prompt — and needs `rows` lines
    /// (at most the terminal's height). When that runs past the bottom, the
    /// terminal is scrolled by `newlines` so the prompt ends on the last row.
    ///
    /// - Returns: The 0-based origin row, the rows claimed, and the newlines
    ///   to emit first.
    static func inlinePlacement(cursorRow: Int, cursorColumn: Int, terminalRows: Int, rows: Int) -> (origin: Int, height: Int, newlines: Int) {
        let height = max(1, min(rows, terminalRows))
        var start = max(0, cursorRow - 1)

        if cursorColumn > 1 {
            start += 1   // finish the partial line; the prompt begins below it
        }

        let overflow = start + height - terminalRows

        guard overflow > 0 else {
            return (start, height, 0)
        }

        return (terminalRows - height, height, overflow)
    }

    private func removeContinuation(_ id: Int) {
        continuations[id] = nil
    }

    // MARK: - Resize

    // Starts SIGWINCH handling for terminal resizes.
    private func startResizeSource() {
        #if os(Windows)
        // No SIGWINCH on Windows: look at the console's size four times a
        // second. handleResize() publishes only a real change.
        let timer = DispatchSource.makeTimerSource(queue: inputQueue)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            Task { [weak self] in
                await self?.handleResize()
            }
        }
        timer.activate()
        resizeSource = timer
        #else
        signal(SIGWINCH, SIG_IGN)

        let source = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: inputQueue)

        source.setEventHandler { [weak self] in
            Task { [weak self] in
                await self?.handleResize()
            }
        }

        source.activate()
        resizeSource = source
        #endif
    }

    private func handleResize() {
        guard let terminalSize = Self.probeSize(descriptor: outputDescriptor) else {
            return
        }

        var size = terminalSize

        if case .inline(let rows) = presentation {
            // Inline keeps its rows, clamped to the terminal; the origin
            // slides up when the terminal got shorter than the prompt.
            let height = max(1, min(rows, terminalSize.height))
            inlineOrigin = min(inlineOrigin, max(0, terminalSize.height - height))
            size = Size(width: terminalSize.width, height: height)
        }

        guard size != currentSize else {
            return
        }

        currentSize = size
        presentedLines = nil
        publish(.resize(size))
    }

    // Reads the terminal size from the kernel.
    private static func probeSize(descriptor: Int32) -> Size? {
        #if os(Windows)
        return consoleSize()
        #else
        var window = winsize()

        guard ioctl(descriptor, UInt(TIOCGWINSZ), &window) == 0,
              window.ws_col > 0,
              window.ws_row > 0 else {
            return nil
        }

        return Size(width: Int(window.ws_col), height: Int(window.ws_row))
        #endif
    }

    // MARK: - Output

    // Writes to the terminal on the output queue so no cooperative thread
    // ever blocks on terminal I/O (never-block requirement).
    private func write(_ text: String) async {
        #if !os(Windows)
        let descriptor = outputDescriptor
        #endif
        let bytes = Array(text.utf8)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            outputQueue.async {
                #if os(Windows)
                Self.writeAll(bytes)
                #else
                var offset = 0

                while offset < bytes.count {
                    let written = bytes[offset...].withUnsafeBytes { pointer -> Int in
                        #if canImport(Darwin)
                        Darwin.write(descriptor, pointer.baseAddress, pointer.count)
                        #elseif canImport(Musl)
                        Musl.write(descriptor, pointer.baseAddress, pointer.count)
                        #else
                        Glibc.write(descriptor, pointer.baseAddress, pointer.count)
                        #endif
                    }

                    if written > 0 {
                        offset += written
                        continue
                    }

                    // On a terminal, stdin/stdout share one file description,
                    // so the O_NONBLOCK set for input reads also applies here:
                    // a large frame can return EAGAIN when the terminal's
                    // write buffer is full. Wait for writability and retry
                    // rather than dropping the rest of the frame (which would
                    // truncate the display). This waits on the dedicated
                    // output queue, never a cooperative thread.
                    if written == -1, errno == EAGAIN || errno == EWOULDBLOCK {
                        var descriptorSet = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                        _ = poll(&descriptorSet, 1, 100)
                        continue
                    }

                    // A genuine error; stop.
                    break
                }
                #endif

                continuation.resume()
            }
        }
    }
}

#if os(Windows)
extension ANSIDriver {
    /// Writes every byte to standard output, continuing after a short write
    /// as the POSIX writers do after EAGAIN. Stops on a genuine error.
    fileprivate static func writeAll(_ bytes: [UInt8]) {
        let output = GetStdHandle(STD_OUTPUT_HANDLE)
        var offset = 0

        while offset < bytes.count {
            var written: DWORD = 0
            let succeeded = bytes[offset...].withUnsafeBytes { pointer in
                WriteFile(output, pointer.baseAddress, DWORD(pointer.count), &written, nil) != false
            }

            guard succeeded, written > 0 else {
                break
            }

            offset += Int(written)
        }
    }

    /// The console's visible window, in cells.
    fileprivate static func consoleSize() -> Size? {
        var info = CONSOLE_SCREEN_BUFFER_INFO()

        guard GetConsoleScreenBufferInfo(GetStdHandle(STD_OUTPUT_HANDLE), &info) else {
            return nil
        }

        let width = Int(info.srWindow.Right) - Int(info.srWindow.Left) + 1
        let height = Int(info.srWindow.Bottom) - Int(info.srWindow.Top) + 1

        guard width > 0, height > 0 else {
            return nil
        }

        return Size(width: width, height: height)
    }
}

/// Reads the console on a thread of its own: Windows has no dispatch read
/// source for a console handle. It wakes at least every 100 ms, so a stop is
/// noticed promptly, and hands each burst of bytes over in arrival order.
/// The reading itself is VectorTerminalSDK's, which the VTG probe also uses.
private final class ConsoleInputPump: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func start(_ deliver: @escaping @Sendable ([UInt8]) -> Void) {
        let thread = Thread { [self] in
            var reader = TerminalInputReader()

            while !isStopped {
                let ready = reader.wait(timeoutMilliseconds: 100)

                if ready < 0 {
                    // Standard input is gone or is not a console: do not spin.
                    Thread.sleep(forTimeInterval: 0.1)
                    continue
                }

                guard ready > 0 else {
                    continue
                }

                var bytes: [UInt8] = []

                repeat {
                    guard let byte = reader.readByte() else {
                        break
                    }
                    bytes.append(byte)
                } while bytes.count < 4096 && reader.wait(timeoutMilliseconds: 0) > 0

                if !bytes.isEmpty, !isStopped {
                    deliver(bytes)
                }
            }
        }

        thread.name = "tuikit.ansidriver.console-input"
        thread.start()
    }

    func cancel() {
        lock.lock()
        stopped = true
        lock.unlock()
    }
}
#endif
