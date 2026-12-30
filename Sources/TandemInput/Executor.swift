// MIT License
//
// Copyright (c) 2026 Freefall contributors
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import AppKit
import ApplicationServices
import Carbon

public enum InputFailure: Error, CustomStringConvertible, Equatable {
    case interrupted, stale, unavailable(String), monitoring, tap, protectedField

    public var description: String {
        switch self {
        case .interrupted: return "User input or stop"
        case .stale: return "Screen or frontmost application changed"
        case .monitoring: return "Missing Input Monitoring permission"
        case .tap: return "Input tap disabled"
        case .protectedField: return "Secure keyboard input is active"
        case .unavailable(let why): return why
        }
    }
}

/// The main actor serializes the input tap and the act of posting. Sleeps
/// yield to the run loop. A stop can release a partial chord immediately.
@MainActor
public final class Executor {
    private let poster: any EventPoster
    private var tap: UserInputTap?
    private let lock = NSLock()
    private var held: [OSEvent] = []
    private var arbiter = InputArbiter()
    private let target: pid_t?
    private let newApplicationInstance: Bool
    public private(set) var openedApplication: NSRunningApplication?
    private var busy = false
    public private(set) var postedCount = 0
    package private(set) var activations = 0
    // Count completed graphemes on their final key-down, even if the matching
    // key-up is delivered by releaseAll. Posting does not prove insertion.
    public private(set) var postedCharacters = 0
    // The same count as text, for the type command now running or interrupted.
    // Empty once a command finishes, fails otherwise or another one starts.
    public private(set) var interruptedText = ""
    public var generation: UInt64 { arbiter.generation }
    public var stopReason: String? { arbiter.killSwitch.reason }
    public var heldCount: Int { lock.withLock { held.count } }

    public static func preflight() throws {
        guard CGPreflightPostEventAccess(), AXIsProcessTrusted() else { throw PostError.noPostAccess }
        guard CGPreflightListenEventAccess() else {
            throw InputFailure.monitoring
        }
    }

    public init(target: pid_t? = nil, newApplicationInstance: Bool = false) throws {
        try Self.preflight()
        self.target = target
        self.newApplicationInstance = newApplicationInstance
        poster = CGEventPoster(target: target)
        let input = UserInputTap()
        tap = input
        input.executor = self
        try input.start()
    }

    // Tests inject a sink that has no access to the production poster.
    private var waitForInterruption = false
    public init(testSink: any EventPoster, waitForInterruption: Bool = false) {
        self.waitForInterruption = waitForInterruption
        target = nil
        newApplicationInstance = false
        poster = testSink
    }

    /// While a terminal decision is pending only y, n and Return are
    /// consumed by the prompt. All other input still invalidates tickets.
    public var awaitingDecision = false
    // A nonactivating control panel can receive input while the executor is idle.
    // A test boundary can pin launches to a previously isolated process.
    public var pinnedLaunch: ((String) throws -> NSRunningApplication?)?
    public var panelInput: ((ObservedInput) -> Bool)?

    // ScreenCaptureKit displayTime uses the mach clock. Stamp the observation
    // even when the panel consumes it (including key releases while paused).
    public private(set) var lastInputTime: UInt64?

    public func cancelBatch() {
        arbiter.revoke()
        releaseAll()
    }

    public func observe(_ input: ObservedInput) {
        guard !input.isOurs else { return }
        lastInputTime = mach_absolute_time()
        if let panelInput {
            if panelInput(input) { return }
        } else if awaitingDecision, input.kind == .keyDown || input.kind == .keyUp,
           let code = input.keyCode, [16, 45, 36].contains(code) { return }
        arbiter.observe(input)
        releaseAll()
    }

    public func stop(_ reason: String = "Stopped") {
        arbiter.stop(reason)
        releaseAll()
    }

    public func check(_ ticket: UInt64) throws {
        if let tap, !tap.enabled { throw InputFailure.tap }
        if generation != ticket || stopReason != nil || Task.isCancelled { throw InputFailure.interrupted }
    }

    private func releaseAll() {
        let releases = lock.withLock {
            let releases = held.reversed().compactMap(\.release)
            held.removeAll()
            return releases
        }
        var flags = releases.reduce(UInt64(0)) { $0 | $1.flags }
        for var up in releases {
            if let key = up.key { flags &= ~Keys.flags(for: [key]) }
            up.flags = flags
            do { try poster.post(up) }
            catch { arbiter.stop("Release failed") }
        }
    }

    private func post(_ event: OSEvent) throws {
        try poster.post(event)
        postedCount += 1
        if event.kind == .mouseDown || event.kind == .keyDown { activations += 1 }
        lock.withLock {
            switch event.kind {
            case .keyDown, .mouseDown: held.append(event)
            case .keyUp: held.removeAll { $0.kind == .keyDown && $0.key == event.key }
            case .mouseUp: held.removeAll { $0.kind == .mouseDown && $0.button == event.button }
            default: break
            }
        }
    }

    // Paste only into a verified editor. Use the normal tap, secure-input
    // checks, scope validation and release path for every event in the chord.
    // False means no paste event was dispatched. Once dispatch starts, a
    // failure must surface to the caller without typing a second copy.
    package func paste(_ text: String, mapping: Mapping, ticket: UInt64,
                       validate: @MainActor (OSEvent) throws -> Void,
                       matches: @MainActor () -> Bool) async throws -> Bool {
        guard !busy, tap != nil else { throw InputFailure.stale }
        try check(ticket)
        try Self.preflight()
        guard !IsSecureEventInputEnabled() else { throw InputFailure.protectedField }
        busy = true
        interruptedText = ""
        defer { releaseAll(); busy = false }
        let plan = try EventPlanner.plan(.key(["cmd","v"]),mapping:mapping)
        guard let paste = LiteralPaste(text,board:.general) else { return false }
        defer { paste.restore() }
        try await dispatch(plan,ticket:ticket,validate:{ event in
            guard paste.current else { throw InputFailure.stale }
            try validate(event)
        })
        let deadline = ContinuousClock.now + .milliseconds(600)
        repeat {
            try await Task.sleep(for:.milliseconds(20))
            try check(ticket)
            if matches() {
                postedCharacters += text.count
                return true
            }
        } while .now < deadline
        throw InputFailure.unavailable("Paste dispatched. Could not verify the whole draft. Inspect the editor before continuing. Do not retype the whole draft.")
    }

    public func execute(_ command: Command, mapping: Mapping, ticket: UInt64,
                        validate: @MainActor (OSEvent) throws -> Void = { _ in }) async throws {
        guard !busy else { throw InputFailure.unavailable("Executor is busy") }
        busy = true
        interruptedText = ""
        var interrupted = false
        defer { releaseAll(); busy = false; if !interrupted { interruptedText = "" } }
        do { try await perform(command,mapping:mapping,ticket:ticket,validate:validate) }
        catch {
            interrupted = error as? InputFailure == .interrupted || error is CancellationError
            throw error
        }
    }

    private func perform(_ command: Command, mapping: Mapping, ticket: UInt64,
                         validate: @MainActor (OSEvent) throws -> Void) async throws {
        try check(ticket)
        if tap != nil { try Self.preflight() }
        if case .openApp(let name) = command {
            guard tap != nil else { throw InputFailure.unavailable("No workspace in tests") }
            try await open(name, ticket: ticket)
            return
        }
        if case .type(let text) = command {
            // Plan only one character at a time. A long string must never
            // monopolize the main actor while the input tap or Live is waiting.
            for character in text {
                try check(ticket)
                let slice = try EventPlanner.plan(.type(String(character)), mapping: mapping)
                try await dispatch(slice, ticket:ticket, validate:validate, typing:character)
            }
        } else {
            try await dispatch(EventPlanner.plan(command,mapping:mapping),ticket:ticket,validate:validate)
        }
        try check(ticket)
    }

    private func dispatch(_ plan: [OSEvent], ticket: UInt64,
                          validate: @MainActor (OSEvent) throws -> Void, typing: Character? = nil) async throws {
        for (index,e) in plan.enumerated() {
            try check(ticket)
            if e.kind == .sleep, tap == nil {
                if e.ms > 0 { try await syntheticStep(ticket,waiting:true) }
                continue
            }
            if e.kind == .sleep {
                let deadline = ContinuousClock.now + .milliseconds(e.ms)
                while ContinuousClock.now < deadline {
                    try check(ticket)
                    try await Task.sleep(for: .milliseconds(3))
                }
                continue
            }
            if let target, NSWorkspace.shared.frontmostApplication?.processIdentifier != target {
                throw InputFailure.stale
            }
            if tap != nil, e.kind == .keyDown && IsSecureEventInputEnabled() {
                throw InputFailure.protectedField
            }
            try validate(e)
            try check(ticket)
            try post(e)
            if let typing, e.kind == .keyDown, index == plan.count - 2 {
                postedCharacters += 1
                interruptedText.append(typing)
            }
            // Down and up are separate cancellable events. Pacing also gives
            // the destination time to update focus before the next command.
            if tap == nil { try await syntheticStep(ticket) }
            else { try await Task.sleep(for: e.kind == .mouseMove ? .milliseconds(12) : .milliseconds(2)) }
        }
        try check(ticket)
    }

    // A synthetic sink can hold an event until the real interruption path
    // invalidates its ticket. No scheduling window between key down and key up.
    private func syntheticStep(_ ticket: UInt64, waiting: Bool = false) async throws {
        repeat {
            await Task.yield()
            try check(ticket)
        } while waitForInterruption && (waiting || heldCount > 0)
    }

    private func open(_ name: String, ticket: UInt64) async throws {
        guard !name.isEmpty, !name.contains("/"), !name.contains(":") else {
            throw InputFailure.unavailable("Expected an application name")
        }
        openedApplication = nil
        if let pinned = try pinnedLaunch?(name) {
            guard pinned.isActive, !pinned.isTerminated else { throw InputFailure.stale }
            openedApplication = pinned
            return
        }
        openedApplication = try await AppLaunch().open(name, isolated: newApplicationInstance) {
            try self.check(ticket)
        }
    }

    public var usesDesktop: Bool { tap != nil }
}
