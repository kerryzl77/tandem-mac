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
    private var keyTap: CFMachPort?
    private var keySource: CFRunLoopSource?
    private var reviewing = false
    private var forwarded: ObservedInput?
    var enabled: Bool {
        guard let tap, CGEvent.tapIsEnabled(tap:tap) else { return false }
        return !reviewing || keyTap.map { CGEvent.tapIsEnabled(tap:$0) } == true
    }

    static let observation: CGEventTapOptions = .listenOnly
    static let reviewMask = CGEventMask(1) << CGEventType.keyDown.rawValue
                         | CGEventMask(1) << CGEventType.keyUp.rawValue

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
        // The general monitor never blocks or swallows input. The separate
        // key filter runs ahead of it only while a review owns Escape.
        guard let t = CGEvent.tapCreate(tap:.cgSessionEventTap,place:.headInsertEventTap,
            options:Self.observation,eventsOfInterest:Self.mask,callback:inputCallback,userInfo:ref),
              let s = CFMachPortCreateRunLoopSource(nil,t,0) else { throw InputFailure.monitoring }
        tap = t
        source = s
        CFRunLoopAddSource(CFRunLoopGetMain(),s,.commonModes)
        CGEvent.tapEnable(tap:t,enable:true)
        guard enabled else { throw InputFailure.tap }
    }

    func setReviewKeys(_ active: Bool) {
        guard active != reviewing else { return }
        if active && keyTap == nil {
            let ref = Unmanaged.passUnretained(self).toOpaque()
            guard let t = CGEvent.tapCreate(tap:.cgSessionEventTap,place:.headInsertEventTap,
                options:.defaultTap,eventsOfInterest:Self.reviewMask,callback:reviewCallback,userInfo:ref),
                  let s = CFMachPortCreateRunLoopSource(nil,t,0) else {
                executor?.stop("Input tap disabled")
                return
            }
            keyTap = t
            keySource = s
            CFRunLoopAddSource(CFRunLoopGetMain(),s,.commonModes)
        }
        reviewing = active
        if let keyTap { CGEvent.tapEnable(tap:keyTap,enable:active) }
        if active && !enabled { executor?.stop("Input tap disabled") }
    }

    /// macOS also reports the key filter as disabled when setReviewKeys turns it off. By the time
    /// that report arrives the filter is off on purpose, or a newer review has turned it on again.
    /// A timeout, any report from the general monitor and a filter that is off during a review end the session.
    static func lost(_ type: CGEventType, filter: Bool, reviewing: Bool, filterOn: Bool) -> Bool {
        !(filter && type == .tapDisabledByUserInput && (!reviewing || filterOn))
    }

    func disabled(_ type: CGEventType, filter: Bool) {
        let on = keyTap.map { CGEvent.tapIsEnabled(tap:$0) } == true
        if Self.lost(type,filter:filter,reviewing:reviewing,filterOn:on) { executor?.stop("Input tap disabled") }
    }

    func route(_ input: ObservedInput, filter: Bool) -> Bool {
        if filter {
            guard let executor, executor.ownsReviewKey(input) else { return false }
            if executor.consumeReviewEscape(input) { return true }
            // A disappearing panel can decline the key. Let it reach the
            // front app, but don't process that press again as double Escape.
            forwarded = input
        } else if forwarded == input {
            forwarded = nil
        } else {
            executor?.observe(input)
        }
        return false
    }

    isolated deinit {
        if let keyTap { CFMachPortInvalidate(keyTap) }
        if let keySource { CFRunLoopRemoveSource(CFRunLoopGetMain(), keySource, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    }
}

func inputCallback(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent,
                           _ context: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    _ = routeEvent(type,event,context,filter:false)
    return Unmanaged.passUnretained(event)
}

func reviewCallback(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent,
                            _ context: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    routeEvent(type,event,context,filter:true) ? nil : Unmanaged.passUnretained(event)
}

private func routeEvent(_ type: CGEventType, _ event: CGEvent, _ context: UnsafeMutableRawPointer?,
                        filter: Bool) -> Bool {
    guard let context else { return false }
    let tap = Unmanaged<UserInputTap>.fromOpaque(context).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        MainActor.assumeIsolated { tap.disabled(type,filter:filter) }
        return false
    }
    guard var input = UserInputTap.observe(type,event,time:Double(event.timestamp)/1e9) else { return false }
    input.flags = event.flags.rawValue
    input.repeated = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
    return MainActor.assumeIsolated { tap.route(input,filter:filter) }
}
