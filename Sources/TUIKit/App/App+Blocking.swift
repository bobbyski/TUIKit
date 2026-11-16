// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif

/// Running an app from code that cannot `await`.
///
/// **An exception to the no-blocking rule, made by Bobby on 2026-11-16**
/// (PLAN.md, Architecture North Star). `run(_:)` is async and on the main
/// actor, which is the right shape for a Swift program. A program in a
/// language that compiles onto Swift but has no way to await a main-actor
/// call (Python through PySwift, whose asyncio loop and the main actor's
/// queue cannot both run) needs the same loop behind a plain call. This is
/// that call, and nothing else in TUIKit blocks: it starts `run(_:)` in a
/// task and parks the calling thread in the main run loop, which drains the
/// main actor's queue, until the app stops. A Swift program keeps using
/// `run(_:)`.
///
/// It is the same doorway ActivePascal's TUIPascalKit opens for Pascal
/// programs (`TUIProgram.run`), moved here so every such language gets it
/// without a facade package of its own. PySwift's TUIKit starter is the
/// first caller.
@MainActor
extension App {
    /// Runs the application until stopped, blocking the calling thread.
    ///
    /// Call it from the main thread, as a program's last statement, and only
    /// from a language that cannot await `run(_:)`. It returns once
    /// ``stop()`` ends the loop and the terminal is restored. It cannot be
    /// called from inside a main-queue job (a Swift Testing test, say): the
    /// main queue does not re-enter from a nested run loop.
    ///
    /// - Parameter window: Initial window to present.
    /// - Throws: Any driver startup error, such as there being no terminal.
    public func runUntilStopped(_ window: Window) throws {
        var failure: (any Error)?
        var finished = false
        Task { @MainActor in
            do {
                try await self.run(window)
            } catch {
                failure = error
            }
            finished = true
            #if canImport(Darwin)
            CFRunLoopStop(CFRunLoopGetMain())
            #endif
        }
        #if canImport(Darwin)
        // Wakes for the main queue's work, so the main actor's jobs run here.
        while !finished {
            CFRunLoopRun()
        }
        #else
        while !finished {
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        #endif
        if let failure { throw failure }
    }
}
