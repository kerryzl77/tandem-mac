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

import ApplicationServices
import CoreGraphics
import Foundation

public enum PostError: Error, CustomStringConvertible, Equatable {
    case createFailed(String)
    case noPostAccess
    public var description: String {
        switch self {
        case .createFailed(let k): return "could not create \(k) event"
        case .noPostAccess: return "no permission to post events (Accessibility)"
        }
    }
}

@MainActor
public protocol EventPoster: AnyObject {
    func post(_ event: OSEvent) throws
}

/// The production sink is internal. Only Executor can enable it after
/// checking both permissions and installing a live input tap.
@MainActor
final class CGEventPoster: EventPoster {
    let source: CGEventSource?
    let target: pid_t?
    private var downStrokes: [String: KeyStroke] = [:]

    #if DEBUG
    var confinement: Confinement?
    // An offline test receives the finished event here and nothing reaches the system.
    private var sink: ((CGEvent) -> Void)?
    convenience init(sink: @escaping (CGEvent) -> Void) {
        self.init(target:nil)
        self.sink = sink
    }
    #endif

    init(target: pid_t?) {
        self.target = target
        source = CGEventSource(stateID: .privateState)
        source?.userData = InputTag.value
        source?.localEventsSuppressionInterval = 0
    }

    func post(_ e: OSEvent) throws {
        let point = CGPoint(x: e.x ?? 0, y: e.y ?? 0)
        var flags = e.flags
        let event: CGEvent?
        switch e.kind {
        case .sleep: return
        case .mouseMove, .mouseDown, .mouseUp:
            let left = e.button == .left
            let type: CGEventType
            switch e.kind {
            case .mouseDown: type = left ? .leftMouseDown : .rightMouseDown
            case .mouseUp: type = left ? .leftMouseUp : .rightMouseUp
            default: type = .mouseMoved
            }
            event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
                            mouseButton: left ? .left : .right)
            if e.kind != .mouseMove {
                event?.setIntegerValueField(.mouseEventClickState, value: Int64(e.clickState))
            }
        case .keyDown, .keyUp:
            guard let key = e.key else { throw PostError.createFailed("key") }
            let down = e.kind == .keyDown
            let stroke = e.text != nil ? KeyStroke(code: 0) : downStrokes[key] ?? KeyboardLayout.shared.resolveStroke(key)
            guard let stroke else { throw PostError.createFailed(key) }
            event = CGEvent(keyboardEventSource: source, virtualKey: stroke.code, keyDown: down)
            if let text = e.text {
                let units = Array(text.utf16)
                units.withUnsafeBufferPointer {
                    event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress)
                }
            }
            flags |= stroke.flags
            if event != nil { downStrokes[key] = down ? stroke : nil }
        case .scroll:
            event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                            wheel1: Int32(e.dy), wheel2: Int32(e.dx), wheel3: 0)
            event?.location = point
        }
        guard let event else { throw PostError.createFailed(e.kind.rawValue) }
        event.setIntegerValueField(.eventSourceUserData, value: InputTag.value)
        event.flags = CGEventFlags(rawValue: flags)
        #if DEBUG
        // The last step before the system call.
        if let confinement {
            do {
                if try confinement.admit(e,flags:flags) == .bare {
                    event.flags = []
                    // A key event carries its layout's letter even without text. An empty string leaves
                    // that in place. A single null replaces it.
                    if e.kind == .keyUp, let key = e.key, !Keys.isModifier(key) { event.keyboardSetUnicodeString(stringLength:1,unicodeString:[0]) }
                }
            } catch {
                if e.kind == .keyDown, let key = e.key { downStrokes[key] = nil }
                throw error
            }
        }
        if let sink { sink(event); return }
        #endif
        // Pin test clicks and keystrokes to the fixture process. The window
        // server routes movement and scroll at their checked screen point.
        if let target, e.kind != .mouseMove && e.kind != .scroll {
            event.postToPid(target)
        } else {
            event.post(tap: .cghidEventTap)
        }
    }
}
