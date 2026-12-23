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

/// One OS input event. Pure value, so dry-run, tests and live backends see
/// exactly the same plan.
public struct OSEvent: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case mouseMove = "mouse_move", mouseDown = "mouse_down", mouseUp = "mouse_up"
        case keyDown = "key_down", keyUp = "key_up", scroll, sleep
    }

    public var kind: Kind
    public var x: Double?
    public var y: Double?
    public var button: MouseButton = .left
    public var clickState: Int = 1
    public var keyCode: UInt16?
    public var key: String?
    public var flags: UInt64 = 0
    public var text: String?
    public var dx: Int = 0
    public var dy: Int = 0
    public var ms: Int = 0

    public init(_ kind: Kind, x: Double? = nil, y: Double? = nil, button: MouseButton = .left, clickState: Int = 1,
                key: String? = nil, flags: UInt64 = 0, text: String? = nil, dx: Int = 0, dy: Int = 0, ms: Int = 0)
    {
        self.kind = kind
        self.x = x
        self.y = y
        self.button = button
        self.clickState = clickState
        self.key = key
        self.keyCode = key.flatMap { Keys.codes[$0] }
        self.flags = flags
        self.text = text
        self.dx = dx
        self.dy = dy
        self.ms = ms
    }

    var release: OSEvent? {
        var up = self
        switch kind {
        case .mouseDown: up.kind = .mouseUp
        case .keyDown: up.kind = .keyUp
        default: return nil
        }
        return up
    }
}

public enum MouseButton: String, Sendable { case left, right }

public enum Command: Equatable, Sendable {
    case click(x: Int, y: Int, button: MouseButton, count: Int)
    case scroll(x: Int, y: Int, dx: Int, dy: Int)
    case type(String)
    case key([String])
    case openApp(String)
    case wait(Int)
}

public enum EventPlanner {
    public static let scrollPxPerLine = 40
    public static let typeChunk = 20

    public enum PlanError: Error { case invalidCommand }

    public static func plan(_ cmd: Command, mapping: Mapping) throws -> [OSEvent] {
        func g(_ x: Int, _ y: Int) throws -> (Double, Double) {
            guard (0..<mapping.shotW).contains(x), (0..<mapping.shotH).contains(y) else {
                throw PlanError.invalidCommand
            }
            return mapping.toGlobal(Double(x), Double(y))
        }
        switch cmd {
        case .click(let x, let y, let button, let count):
            guard (1...2).contains(count) else { throw PlanError.invalidCommand }
            let (gx, gy) = try g(x, y)
            var evs = [OSEvent(.mouseMove, x: gx, y: gy)]
            for n in 1...count {
                evs.append(OSEvent(.mouseDown, x: gx, y: gy, button: button, clickState: n))
                evs.append(OSEvent(.mouseUp, x: gx, y: gy, button: button, clickState: n))
            }
            return evs
        case .scroll(let x, let y, let dx, let dy):
            let (gx, gy) = try g(x, y)
            func lines(_ d: Int) throws -> Int {
                guard Int32(exactly: d) != nil else { throw PlanError.invalidCommand }
                guard d != 0 else { return 0 }
                let l = -Int((Double(d) / Double(scrollPxPerLine)).rounded())
                return l != 0 ? l : (d > 0 ? -1 : 1)
            }
            return try [OSEvent(.mouseMove, x: gx, y: gy), OSEvent(.scroll, x: gx, y: gy, dx: lines(dx), dy: lines(dy))]
        case .type(let text):
            // Keep surrogate pairs together even when a grapheme exceeds 20 units.
            var evs: [OSEvent] = []
            var chunk = ""
            func flush() {
                if !chunk.isEmpty {
                    for kind in [OSEvent.Kind.keyDown, .keyUp] {
                        evs.append(OSEvent(kind, key: "unicode", text: chunk))
                    }
                    chunk = ""
                }
            }
            // Some controls consume only the first character of each
            // Unicode key event. Keep each grapheme together when possible.
            for character in text {
                for scalar in character.unicodeScalars {
                    if chunk.utf16.count + scalar.utf16.count > typeChunk { flush() }
                    chunk.unicodeScalars.append(scalar)
                }
                flush()
            }
            return evs
        case .key(let keys):
            guard let k = keys.last, !Keys.isModifier(k), Keys.supported(k),
                  keys.dropLast().allSatisfy(Keys.isModifier) else { throw PlanError.invalidCommand }
            var evs: [OSEvent] = []
            var acc: UInt64 = 0
            for m in keys.dropLast() {
                acc |= Keys.flags(for: [m])
                evs.append(OSEvent(.keyDown, key: m, flags: acc))
            }
            evs.append(OSEvent(.keyDown, key: k, flags: acc))
            evs.append(OSEvent(.keyUp, key: k, flags: acc))
            for m in keys.dropLast().reversed() {
                acc &= ~Keys.flags(for: [m])
                evs.append(OSEvent(.keyUp, key: m, flags: acc))
            }
            return evs
        case .wait(let ms):
            guard (0...5000).contains(ms) else { throw PlanError.invalidCommand }
            return [OSEvent(.sleep, ms: ms)]
        case .openApp: return []
        }
    }
}
