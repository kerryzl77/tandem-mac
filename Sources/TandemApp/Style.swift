import AppKit
extension NSColor {
    convenience init(rgb: Int) {
        self.init(srgbRed:CGFloat(rgb >> 16)/255, green:CGFloat((rgb >> 8)&255)/255, blue:CGFloat(rgb&255)/255, alpha:1)
    }
    static let tandem = NSColor(rgb:0x5144D8)
    static let ink = NSColor(rgb:0x1B2038)
    static let secondaryInk = NSColor(rgb:0x545C74)
}

final class ActionButton: NSButton {
    var held: (Bool) -> Void = { _ in }     // The mouse is down on it. The action comes in between.
    override var acceptsFirstResponder: Bool { isEnabled }
    override func mouseDown(with event: NSEvent) {
        held(true)
        super.mouseDown(with:event)         // Returns when the mouse is up.
        held(false)
    }
}

@MainActor extension NSView {
    @discardableResult func place<T: NSView>(_ view: T, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> T {
        view.frame = NSRect(x:x,y:y,width:w,height:h)
        addSubview(view)
        return view
    }
    func fill(_ color: NSColor, radius: CGFloat) {
        wantsLayer = true
        layer?.backgroundColor = color.cgColor
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
    }
    @discardableResult func label(_ title: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat,
                                  _ size: CGFloat = 13, _ weight: NSFont.Weight = .regular,
                                  _ color: NSColor = .ink) -> NSTextField {
        let field = NSTextField(labelWithString:title)
        field.font = .systemFont(ofSize:size,weight:weight)
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        return place(field,x,y,width,ceil(size*1.4))
    }
    @discardableResult func button(_ title: String, _ target: AnyObject, _ action: Selector,
                                   _ x: CGFloat, _ y: CGFloat, _ width: CGFloat) -> NSButton {
        let b = ActionButton(title:title,target:target,action:action)
        b.bezelStyle = .rounded
        b.controlSize = .large
        return place(b,x,y,width,38)
    }
    func symbol(_ name: String, x: CGFloat, y: CGFloat, size: CGFloat, color: NSColor) {
        let v = NSImageView()
        v.image = NSImage(systemSymbolName:name,accessibilityDescription:nil)
        v.symbolConfiguration = .init(pointSize:size * 0.78,weight:.medium)
        v.contentTintColor = color
        place(v,x,y,size,size)
    }
}
