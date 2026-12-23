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

import Foundation


/// Esc twice within `window` seconds stops everything. Pure logic.
public struct KillSwitch: Sendable {
    public var window: Double
    public private(set) var lastEscape: Double?
    public private(set) var reason: String?
    public var stopped: Bool { reason != nil }

    public init(window: Double = 1.0) { self.window = window }

    /// Feed an Esc key-down at time `t` (seconds). True if this one triggers the stop.
    public mutating func onEscape(at t: Double) -> Bool {
        if let last = lastEscape, t - last >= 0, t - last <= window {
            trigger("Esc pressed twice")
            lastEscape = nil
            return true
        }
        lastEscape = t
        return false
    }

    public mutating func trigger(_ why: String) { if reason == nil { reason = why } }
    public mutating func reset() {
        reason = nil
        lastEscape = nil
    }
}

/// What the listen-only tap saw, reduced to what the arbiter needs.
public struct ObservedInput: Equatable, Sendable {
    public enum Kind: String, Sendable { case keyDown, keyUp, flagsChanged, mouseDown, mouseUp, mouseMove, mouseDrag, scroll }
    public var kind: Kind
    public var keyCode: UInt16?
    /// kCGEventSourceUserData of the event; Tandem tags its own events.
    public var userData: Int64
    public var flags: UInt64 = 0
    public var repeated = false
    public var time: Double
    /// Pointer location (Quartz global points) for mouse events, when known.
    public var x: Double?
    public var y: Double?

    public init(kind: Kind, keyCode: UInt16? = nil, userData: Int64 = 0, time: Double, x: Double? = nil, y: Double? = nil) {
        self.kind = kind
        self.keyCode = keyCode
        self.userData = userData
        self.time = time
        self.x = x
        self.y = y
    }

    public var isOurs: Bool { userData == InputTag.value }
}

public enum InputTag {
    public static let value: Int64 = 0x54414E44454D
}

public struct InputArbiter: Sendable {
    public private(set) var killSwitch = KillSwitch()
    public private(set) var generation: UInt64 = 0
    public private(set) var lastUserInput: Double?
    public init() {}

    public mutating func observe(_ e: ObservedInput) {
        guard !e.isOurs else { return }
        revoke()
        lastUserInput = e.time
        guard e.kind == .keyDown, !e.repeated else { return }
        if e.keyCode == Keys.escapeKeyCode { _ = killSwitch.onEscape(at: e.time) }
        let stopFlags = Keys.flags(for: ["cmd", "shift"])
        if e.keyCode == Keys.codes["."] && e.flags & stopFlags == stopFlags {
            killSwitch.trigger("Command-Shift-period")
        }
    }

    mutating func revoke() { generation &+= 1 }

    public mutating func stop(_ reason: String) { killSwitch.trigger(reason) }
}
