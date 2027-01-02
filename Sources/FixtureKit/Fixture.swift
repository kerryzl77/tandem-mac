import AppKit

private final class TestWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class Button: NSButton {
    var received: ((NSEvent) -> Void)?
    override func mouseDown(with event: NSEvent) {
        received?(event)
        // No modal tracking loop. The spike posts the matching up on
        // the same main run loop as this button.
        performClick(nil)
    }
}

@MainActor
public final class Fixture: NSObject, NSTextFieldDelegate, NSTextViewDelegate, NSTableViewDataSource, NSTableViewDelegate {
    public static let size = CGSize(width: 512, height: 320)
    private let window: NSWindow
    private var buttons: [Button] = []
    private let message = NSTextField()
    private let receipt = NSTextField(labelWithString: "Local only · 0 posted")
    private var posts = 0
    private let field = NSTextField()
    private let area = NSTextView(frame: NSRect(x: 24, y: 24, width: 220, height: 300))
    private let list = NSTableView()
    private var monitor: Any?
    public private(set) var count = 0
    public var received: ((CGPoint, TimeInterval, Double) -> Void)?
    public var id: CGWindowID { CGWindowID(window.windowNumber) }
    public var scale: CGFloat { window.backingScaleFactor }
    public static let clickTag: Int64 = 0x54414E44454D

    public init(expanded: Bool = false, messaging: Bool = false) {
        let app = NSApplication.shared
        app.setActivationPolicy(messaging ? .regular : .accessory)
        let size = expanded ? CGSize(width: 512, height: 520) : Self.size
        window = TestWindow(contentRect: CGRect(origin: .zero, size: size),
                            styleMask: [.borderless], backing: .buffered, defer: false)
        super.init()
        window.title = "Tandem Fixture"
        window.backgroundColor = .white
        window.hasShadow = false
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.isMovable = false
        window.acceptsMouseMovedEvents = true
        if messaging {
            window.appearance = NSAppearance(named:.aqua)
            let heading = NSTextField(labelWithString:"Tandem Fixture")
            heading.font = .systemFont(ofSize:24,weight:.bold)
            heading.textColor = .black
            heading.frame = NSRect(x:28,y:227,width:450,height:36)
            message.frame = NSRect(x:28,y:146,width:322,height:34)
            message.identifier = .init("message")
            message.setAccessibilityLabel("Message")
            message.placeholderString = "Message"
            message.stringValue = "Hello"
            message.cell?.sendsActionOnEndEditing = false
            message.target = self
            message.action = #selector(acceptReturn)
            let send = NSButton(title:"Send",target:self,action:#selector(acceptClick))
            send.setAccessibilityLabel("Send")
            send.bezelStyle = .rounded
            send.controlSize = .large
            send.bezelColor = .systemBlue
            send.frame = NSRect(x:365,y:141,width:118,height:43)
            receipt.frame = NSRect(x:28,y:89,width:420,height:24)
            receipt.textColor = .darkGray
            for view in [heading,message,send,receipt] { window.contentView?.addSubview(view) }
            window.initialFirstResponder = message
        } else if expanded {
            addButton("large", NSRect(x: 24, y: 406, width: 220, height: 88))
            addButton("medium", NSRect(x: 292, y: 430, width: 120, height: 40))
            addButton("small", NSRect(x: 480, y: 488, width: 24, height: 24))
            addEditors()
        } else {
            addButton("large", NSRect(x: 116, y: 100, width: 280, height: 120))
        }
        window.center()
        if let screen = NSScreen.screens.first?.visibleFrame, screen.width >= 1200 {
            window.setFrameOrigin(CGPoint(x: screen.minX + 24, y: screen.midY - size.height / 2))
        }
        app.activate()
        window.makeKeyAndOrderFront(nil)
        Task { @MainActor [window] in
            NSApplication.shared.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            if messaging { window.makeFirstResponder(self.message) }
        }
        if messaging { window.makeFirstResponder(message) }
        var targets: [String: [Int]] = [:]
        for view in (buttons as [NSView]) + (expanded ? [field, area, list.enclosingScrollView!] : []) {
            let rect = view.convert(view.bounds, to: nil)
            targets[view.identifier!.rawValue] = [Int(rect.midX), Int(size.height - rect.midY)]
        }
        emit(["type": "fixture.ready", "pid": getpid(), "window": id, "scale": scale,
              "center_x": bounds.midX, "center_y": bounds.midY, "targets": targets])
    }

    @objc private func acceptReturn() { recordPost("return") }
    @objc private func acceptClick() { recordPost("click") }
    private func recordPost(_ method: String) {
        posts += 1
        receipt.stringValue = "Local only · \(posts) posted"
        emit(["type":"fixture.post","method":method,"count":posts,"text":message.stringValue])
    }

    private func addButton(_ name: String, _ rect: CGRect) {
        let button = Button(frame: rect)
        button.identifier = .init(name)
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.backgroundColor = NSColor.systemBlue.cgColor
        button.layer?.cornerRadius = min(12, rect.height / 4)
        button.received = { [weak self, weak button] event in
            if let button { self?.record(event, button) }
        }
        buttons.append(button)
        window.contentView?.addSubview(button)
        updateTitle(button)
    }

    private func updateTitle(_ button: Button) {
        let name = button.identifier?.rawValue
        let title = name == "small" ? "+" : name == "medium" ? "Medium" : "Click me  ·  \(count)"
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: name == "large" ? 24 : 16, weight: .semibold),
            .foregroundColor: NSColor.white,
        ])
    }

    private func addEditors() {
        field.frame = CGRect(x: 24, y: 348, width: 464, height: 32)
        field.identifier = .init("field")
        field.placeholderString = "Single line"
        field.delegate = self
        window.contentView?.addSubview(field)
        area.minSize = CGSize(width: 220, height: 300)
        area.isVerticallyResizable = false
        area.textContainer?.widthTracksTextView = true
        area.identifier = .init("area")
        area.isRichText = false
        area.backgroundColor = .textBackgroundColor
        area.isAutomaticSpellingCorrectionEnabled = false
        area.delegate = self
        window.contentView?.addSubview(area)
        let scroll = NSScrollView(frame: CGRect(x: 268, y: 24, width: 220, height: 300))
        scroll.identifier = .init("list")
        scroll.hasVerticalScroller = true
        let column = NSTableColumn(identifier: .init("rows"))
        column.width = 195
        list.addTableColumn(column)
        list.headerView = nil
        list.rowHeight = 22
        list.delegate = self
        list.dataSource = self
        scroll.documentView = list
        window.contentView?.addSubview(scroll)
        list.reloadData()
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        scrolled()
    }

    public func numberOfRows(in tableView: NSTableView) -> Int { 200 }
    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        NSTextField(labelWithString: "Row \(row + 1)")
    }
    @objc private func scrolled() {
        let rows = list.rows(in: list.visibleRect)
        emit(["type": "fixture.scroll", "row": rows.location, "lastRow": NSMaxRange(rows),
              "row60Visible": NSLocationInRange(59, rows), "total": list.numberOfRows])
    }
    public func controlTextDidChange(_ notification: Notification) {
        emit(["type": "fixture.field", "text": field.stringValue])
    }
    public func textDidChange(_ notification: Notification) {
        emit(["type": "fixture.area", "text": area.string])
    }

    public func routeProcessClicks() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .any) { [weak self] event in
            guard let self else { return event }
            self.emit(["type": "fixture.event", "kind": event.type.rawValue, "uptime": event.timestamp,
                       "window": event.windowNumber])
            // PID-targeted mouse events can arrive with window number zero.
            // Route only our tagged events, using their actual screen position.
            guard [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp].contains(event.type),
                  event.windowNumber == 0,
                  event.cgEvent?.getIntegerValueField(.eventSourceUserData) == Self.clickTag else { return event }
            let local = self.window.convertPoint(fromScreen: event.locationInWindow)
            if event.type == .leftMouseDown {
                let hit = self.window.contentView?.hitTest(local)
                self.emit(["type": "fixture.hit", "target": hit?.identifier?.rawValue ?? "other", "x": local.x, "y": local.y])
            }
            guard self.window.contentView?.bounds.contains(local) == true else { return nil }
            return NSEvent.mouseEvent(with: event.type, location: local, modifierFlags: event.modifierFlags,
                                      timestamp: event.timestamp, windowNumber: self.window.windowNumber,
                                      context: nil, eventNumber: event.eventNumber, clickCount: event.clickCount,
                                      pressure: event.pressure)
        }
    }

    private func emit(_ event: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: event) {
            FileHandle.standardOutput.write(data + Data([10]))
        }
    }

    private func record(_ event: NSEvent, _ button: Button) {
        let local = event.locationInWindow
        let p = CGPoint(x: bounds.minX + local.x, y: bounds.maxY - local.y)
        let error = hypot(local.x - button.frame.midX, local.y - button.frame.midY)
        count += 1
        updateTitle(button)
        emit(["type": "fixture.click", "button": button.identifier!.rawValue, "n": count,
              "at": Date().timeIntervalSince1970, "uptime": event.timestamp, "x": p.x, "y": p.y, "error_pt": error])
        received?(p, event.timestamp, error)
    }

    public var bounds: CGRect {
        CGRect(x: window.frame.minX, y: CGDisplayBounds(CGMainDisplayID()).height - window.frame.maxY,
               width: window.frame.width, height: window.frame.height)
    }

    public func ownsButton(at point: CGPoint) -> Bool {
        let cocoa = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
        let local = window.convertPoint(fromScreen: cocoa)
        return window.isVisible && window.isKeyWindow && window.occlusionState.contains(.visible)
            && buttons.contains { $0.frame.insetBy(dx: 2, dy: 2).contains(local) }
            && NSWindow.windowNumber(at: cocoa, belowWindowWithWindowNumber: 0) == window.windowNumber
    }
}
