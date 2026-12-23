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

import CoreGraphics
import Foundation

@MainActor
final class UserInputTap {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    weak var executor: Executor?
    var enabled: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    public static let mask: CGEventMask = {
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                    .leftMouseUp, .rightMouseUp, .otherMouseUp, .otherMouseDragged, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .scrollWheel]
        return types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
    }()

    /// Reduce a CGEvent to what the arbiter needs. Pure; tests feed synthetic events.
    nonisolated static func observe(_ type: CGEventType, _ event: CGEvent, time: Double) -> ObservedInput? {
        let kind: ObservedInput.Kind
        switch type {
        case .keyDown: kind = .keyDown
        case .keyUp: kind = .keyUp
        case .flagsChanged: kind = .flagsChanged
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: kind = .mouseDown
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: kind = .mouseUp
        case .mouseMoved: kind = .mouseMove
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: kind = .mouseDrag
        case .scrollWheel: kind = .scroll
        default: return nil
        }
        let isKey = kind == .keyDown || kind == .keyUp || kind == .flagsChanged
        let code = (kind == .keyDown || kind == .keyUp) ? UInt16(event.getIntegerValueField(.keyboardEventKeycode)) : nil
        let p = isKey ? nil : Optional(event.location)
        return ObservedInput(kind: kind, keyCode: code, userData: event.getIntegerValueField(.eventSourceUserData), time: time,
                             x: p.map { Double($0.x) }, y: p.map { Double($0.y) })
    }

    func start() throws {
        let ref = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .listenOnly, eventsOfInterest: Self.mask, callback: inputCallback, userInfo: ref),
              let s = CFMachPortCreateRunLoopSource(nil, t, 0) else {
            throw InputFailure.monitoring
        }
        tap = t
        source = s
        CFRunLoopAddSource(CFRunLoopGetMain(), s, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        guard enabled else { throw InputFailure.tap }
    }

    isolated deinit {
        if let tap { CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    }
}

private func inputCallback(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent,
                           _ context: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let context else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<UserInputTap>.fromOpaque(context).takeUnretainedValue()
    // This source runs exclusively on the main run loop. Reduce Quartz
    // objects to value types before entering the main actor.
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        MainActor.assumeIsolated { tap.executor?.stop("Input tap disabled") }
    } else if var input = UserInputTap.observe(type, event, time: Double(event.timestamp) / 1e9) {
        input.flags = event.flags.rawValue
        input.repeated = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        MainActor.assumeIsolated { tap.executor?.observe(input) }
    }
    return Unmanaged.passUnretained(event)
}
