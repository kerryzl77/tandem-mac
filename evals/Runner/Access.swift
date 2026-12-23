import AppKit
import TandemLive

extension AXUIElement {
    func value(_ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, key as CFString, &result) == .success else { return nil }
        return result
    }
    func element(_ key: String) -> AXUIElement? {
        guard let value = value(key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    func elements(_ key: String) -> [AXUIElement] { value(key) as? [AXUIElement] ?? [] }
    var children: [AXUIElement] { elements("AXChildren") }
    var windows: [AXUIElement] { elements("AXWindows").filter { $0.role == "AXWindow" } }
    var window: AXUIElement? { element("AXFocusedWindow") }
    var focus: AXUIElement? { element("AXFocusedUIElement") }
    var role: String { value("AXRole") as? String ?? "" }
    var title: String { value("AXTitle") as? String ?? "" }
    var content: String { value("AXValue") as? String ?? "" }
    var label: String { [title, content, value("AXDescription") as? String ?? ""].joined(separator: " ") }
    var selected: AXUIElement? {
        let rows = elements("AXSelectedRows")
        return rows.count == 1 ? rows[0] : nil
    }
    @discardableResult func press() -> Bool {
        AXUIElementPerformAction(self, kAXPressAction as CFString) == .success
    }
    func first(_ kind: String, title: String? = nil, depth: Int = 8) -> AXUIElement? {
        if role == kind, title == nil || self.title == title { return self }
        guard depth > 0, !["AXTextArea","AXTable","AXOutline","AXWebArea"].contains(role) else { return nil }
        for child in children {
            if let result = child.first(kind, title: title, depth: depth - 1) { return result }
        }
        return nil
    }
    // Bound the traversal, and never store page text or user data on disk.
    func strings(limit: Int = 900) -> String {
        var nodes = [self], parts: [String] = []
        let deadline = ContinuousClock.now + .seconds(4)
        while let node = nodes.popLast(), parts.count < limit, ContinuousClock.now < deadline {
            parts.append(node.label)
            if !["AXToolbar","AXMenuBar","AXTextArea"].contains(node.role) {
                nodes.append(contentsOf: node.children.prefix(limit).reversed())
            }
        }
        return parts.joined(separator: "\n")
    }
    func range(_ attribute: String, length: Int) -> CFTypeRef? {
        var range = CFRange(location: 0, length: length)
        var result: CFTypeRef?
        guard let parameter = AXValueCreate(.cfRange, &range),
              AXUIElementCopyParameterizedAttributeValue(self, attribute as CFString, parameter, &result) == .success
        else { return nil }
        return result
    }
    func matchesText(_ expected: String) -> Bool {
        guard value("AXNumberOfCharacters") as? Int == expected.utf16.count else { return false }
        return range("AXStringForRange", length: expected.utf16.count) as? String == expected
    }
    var isPrivate: Bool { title.contains("Private Browsing") || title.contains("Private Window") || title.contains("Incognito") }
    func menu(_ name: String) -> AXUIElement? {
        element("AXMenuBar")?.first("AXMenuItem", title: name, depth: 4)
    }
}

@MainActor func application(_ pid: pid_t) -> AXUIElement {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.25)
    return app
}

@MainActor func pause(_ milliseconds: Int = 300) async throws {
    try await Task.sleep(for: .milliseconds(milliseconds))
}

// Safari's CG title can omit the private marker present on the AX window.
// Match by owner and geometry while the verified private window is focused.
extension AXUIElement {
    func visibleID(pid: pid_t) -> Int? {
        guard let p = value("AXPosition"), let s = value("AXSize"),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as? [Object] ?? []
        for row in rows where row[kCGWindowOwnerPID as String] as? pid_t == pid {
            guard let bounds = row[kCGWindowBounds as String] as? Object,
                  CGRect(dictionaryRepresentation: bounds as CFDictionary) == CGRect(origin: origin, size: size)
            else { continue }
            return row[kCGWindowNumber as String] as? Int
        }
        return nil
    }
}

extension AXUIElement {
    func firstHeading() -> String? {
        var stack = [self], budget = 800
        while let node = stack.popLast(), budget > 0 {
            budget -= 1
            if node.role == "AXHeading" {
                let words = node.label.trimmingCharacters(in: .whitespacesAndNewlines)
                return words.isEmpty ? node.strings(limit: 10) : words
            }
            stack.append(contentsOf: node.children.prefix(budget).reversed())
        }
        return nil
    }
}

func checklistShape(_ text: String) -> Bool {
    (3...4).contains(shoppingList(text).count)
}

func insideTaskWindow(front: pid_t, hit: pid_t?, owner: String, accessibilityOwner: pid_t?) -> Bool {
    // A separate process can draw a panel or popover belonging to the front app.
    hit == front || accessibilityOwner == front || owner == "Window Server" || owner.contains("Open and Save")
}

func ownerAt(x: Double, y: Double) -> pid_t? {
    var element: AXUIElement?, pid: pid_t = 0
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(x), Float(y), &element) == .success,
          let element, AXUIElementGetPid(element.element("AXWindow") ?? element, &pid) == .success else { return nil }
    return pid
}

func quietInput(_ times: [Double]) -> Bool {
    !times.isEmpty && times.allSatisfy { $0 >= 2 }
}

func waitForQuietInput() async throws {
    let kinds: [CGEventType] = [.keyDown,.keyUp,.flagsChanged,.mouseMoved,.leftMouseDown,.leftMouseUp,
        .rightMouseDown,.rightMouseUp,.otherMouseDown,.otherMouseUp,.leftMouseDragged,.rightMouseDragged,
        .otherMouseDragged,.scrollWheel]
    while !quietInput(kinds.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }) {
        try await Task.sleep(for: .milliseconds(250))
    }
}

// The system find pasteboard persists even when the editor quits.
// Preserve the user's original value in memory and leave the general clipboard alone.
@MainActor struct FindState {
    let board: NSPasteboard
    let items: [NSPasteboardItem]
    init(board: NSPasteboard = .init(name: .find)) {
        self.board = board
        items = (board.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        board.clearContents()
    }
    func restore() {
        board.clearContents()
        if !items.isEmpty { board.writeObjects(items) }
    }
}
