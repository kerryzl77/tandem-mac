import AppKit
import TandemSession

// Geometry uses AppKit desktop points. A dragged card keeps its upper-left
// corner as its content grows. Exact requests take priority over spacing.
enum CardLayout {
    static func preferred(_ size: CGSize, in area: CGRect, anchor: ScratchpadAnchor, drag: CGPoint? = nil) -> CGRect {
        var origin = CGPoint(x:area.maxX-size.width-16,y:area.maxY-size.height-16)
        switch anchor {
        case .center:
            origin = CGPoint(x:area.midX-size.width/2,y:area.midY-size.height/2)
        case .topLeft, .bottomLeft: origin.x = area.minX+16
        case .custom:
            if let drag { origin = CGPoint(x:drag.x,y:drag.y-size.height) }
        default: break
        }
        if anchor == .bottomLeft || anchor == .bottomRight { origin.y = area.minY+16 }
        return CGRect(origin:origin,size:size)
    }

    static func frame(_ size: CGSize, in area: CGRect, anchor: ScratchpadAnchor = .automatic,
                      drag: CGPoint? = nil, avoiding obstacles: [CGRect]) -> CGRect? {
        let target = preferred(size,in:area,anchor:anchor,drag:drag)
        if anchor != .automatic, area.contains(target), !obstacles.contains(where:target.intersects) {
            return target
        }

        // At each obstacle edge, scan the vertical gaps. Prefer a full
        // viewport, then stack down the same column before switching sides.
        let blocked = obstacles.map { $0.insetBy(dx:-10,dy:-10) }.filter(area.intersects).sorted { $0.minY < $1.minY }
        let width = min(area.width,size.width)
        let xs = [target.minX,area.minX+16,area.maxX-width-16,area.minX,area.maxX-width] + blocked.flatMap { [$0.minX-width,$0.maxX] }
        var best: CGRect?
        func score(_ r: CGRect) -> (CGFloat,CGFloat,CGFloat) {
            let dx = abs(r.minX-target.minX), dy = abs(r.maxY-target.maxY)
            return (-r.height,anchor == .automatic ? dx : 0,dx+dy)
        }
        for x in xs where x >= area.minX && x+width <= area.maxX {
            var bottom = area.minY
            func consider(_ top: CGFloat) {
                let h = min(size.height,top-bottom)
                guard h >= min(size.height,50) else { return }
                let y = max(bottom,min(target.maxY-h,top-h))
                let frame = CGRect(x:x,y:y,width:width,height:h)
                if best.map({ score(frame) < score($0) }) ?? true { best = frame }
            }
            for item in blocked where item.maxX > x && item.minX < x+width {
                consider(item.minY)
                bottom = max(bottom,item.maxY)
            }
            consider(area.maxY)
        }
        return best
    }

    // A growing control can leave no room beside the other cards' old frames.
    // Plan the group together before changing any window. Preserve drags first,
    // then shorten scroll viewports until at least one line fits per card.
    @MainActor static func reflow(_ cards: [NoteCard], in area: CGRect,
                                  avoiding controls: [CGRect]) -> [(NoteCard,CGRect?)] {
        let ordered = cards.sorted { $0.drag != nil && $1.drag == nil }
        let sizes = ordered.map { $0.size($0.text,in:area) }
        var limit = sizes.map(\.height).max() ?? 50
        while true {
            var blocked = controls
            var plan = [(NoteCard,CGRect?)]()
            for (card,var size) in zip(ordered,sizes) {
                size.height = min(limit,size.height)
                let rect = frame(size,in:area,anchor:card.anchor,drag:card.drag,avoiding:blocked)
                plan.append((card,rect))
                if let rect { blocked.append(rect) }
            }
            if limit <= 50 || plan.allSatisfy({ $0.1 != nil }) { return plan }
            let tallest = plan.compactMap { $0.1?.height }.max() ?? 0
            limit = max(50,floor((tallest-10)/2))
        }
    }

    static func actual(_ frame: CGRect, in area: CGRect) -> ScratchpadAnchor {
        for anchor: ScratchpadAnchor in [.topRight,.topLeft,.bottomLeft,.bottomRight,.center] {
            let ideal = preferred(frame.size,in:area,anchor:anchor)
            if abs(ideal.minX-frame.minX) <= 0.5 && abs(ideal.minY-frame.minY) <= 0.5 { return anchor }
        }
        return .custom
    }
}

@MainActor final class NoteCard: NSObject {
    let id: String
    let panel = Panel(width:368,height:80)
    private let label = NSTextView()
    private let scroll = NSScrollView()
    var anchor: ScratchpadAnchor
    var drag: CGPoint?
    var parkedArea: CGRect?
    private(set) var placed = CGRect.zero
    private(set) var placing = false
    var dismiss: () -> Void = {}
    var text: String { label.string }

    init(id: String, anchor: ScratchpadAnchor) {
        self.id = id
        self.anchor = anchor
        super.init()
        let page = NSView()
        panel.contentView = page
        page.fill(NSColor.white,radius:16)
        panel.isMovableByWindowBackground = true
        page.addSubview(scroll)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        label.drawsBackground = false
        label.textColor = .ink
        label.font = .systemFont(ofSize:15,weight:.medium)
        label.isEditable = false
        label.isRichText = false
        label.isVerticallyResizable = true
        label.autoresizingMask = [.width]
        label.textContainer?.widthTracksTextView = true
        scroll.documentView = label
        let close = page.button("×",self,#selector(closeCard),332,44,28)
        close.frame.size.height = 28
        close.isBordered = false
        close.image = NSImage(systemSymbolName:"xmark",accessibilityDescription:"Dismiss")
        close.imagePosition = .imageOnly
        close.contentTintColor = .secondaryInk
        close.setAccessibilityLabel("Dismiss on-screen text")
        close.autoresizingMask = [.minXMargin,.minYMargin]
    }

    @objc private func closeCard() { dismiss() }

    func size(_ text: String, in area: CGRect) -> CGSize {
        let width = min(368,area.width)
        let height = Bubble.textHeight(text,width:width-58,font:label.font!,maxHeight:min(330,area.height*0.5))
        return CGSize(width:width,height:height+28)
    }

    func apply(_ frame: CGRect, text: String? = nil) {
        placing = true
        defer { placing = false }
        if panel.frame != frame { panel.setFrame(frame,display:true) }
        placed = panel.frame
        scroll.frame = NSRect(x:10,y:14,width:frame.width-48,height:frame.height-28)
        if let text, text != label.string {
            label.frame = scroll.contentView.bounds
            label.string = text
            label.scrollToBeginningOfDocument(nil)
        }
    }
}
