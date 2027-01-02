#if DEBUG || CAPTURE_PROBE
import CoreGraphics
import CoreVideo
import Foundation
import TandemInput

// Pure logic. Nothing in this file captures, or reads the desktop.
extension CaptureProbe {
enum Condition: String, CaseIterable {
    case stream = "stream-frame-missing", still = "still-failed", timeMissing = "still-time-missing"
    case timeNotLater = "still-time-not-after-cutoff", pixels = "stream-and-still-differ"
    case stillsDiffer = "consecutive-stills-differ"
    // Validity of the test itself. Either of these also blocks a PASS.
    case blank = "window-is-one-color", internalMismatch = "comparisons-disagree"
}

struct Frame {
    let pixels:Data, stride:Int, width:Int, height:Int
    // The same whole-buffer copy that the product's bind() keeps.
    init?(_ buffer:CVPixelBuffer) {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer,.readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer,.readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        stride = CVPixelBufferGetBytesPerRow(buffer)
        width = CVPixelBufferGetWidth(buffer); height = CVPixelBufferGetHeight(buffer)
        pixels = Data(bytes:base,count:stride*height)
    }
    init(pixels:Data, like f:Frame) { self.pixels = pixels; stride = f.stride; width = f.width; height = f.height }
    // Only the window's own pixels, so a long sample keeps little in memory.
    func cropped(_ r:CGRect) -> Frame {
        var out = Data(capacity:Int(r.width*r.height)*4)
        for y in Int(r.minY)..<Int(r.maxY) { let i = pixels.startIndex+y*stride+Int(r.minX)*4; out.append(pixels[i..<i+Int(r.width)*4]) }
        return Frame(pixels:out,stride:Int(r.width)*4,width:Int(r.width),height:Int(r.height))
    }
    private init(pixels:Data, stride:Int, width:Int, height:Int) { self.pixels = pixels; self.stride = stride; self.width = width; self.height = height }
    func colors(in r:CGRect, limit:Int = 64) -> Int {
        var seen = Set<UInt32>()
        pixels.withUnsafeBytes { p in
            for y in Int(r.minY)..<Int(r.maxY) { for x in Int(r.minX)..<Int(r.maxX) where seen.count < limit {
                seen.insert(p.loadUnaligned(fromByteOffset:y*stride+x*4,as:UInt32.self))
            } }
        }
        return seen.count
    }
}

// The product's rounding: global points to captured pixels, integral, then the visible part.
static func pixelRect(_ area:CGRect, _ m:Mapping) -> CGRect {
    let sx = Double(m.shotW)/m.display.widthPt, sy = Double(m.shotH)/m.display.heightPt
    return CGRect(x:(area.minX-m.display.x)*sx,y:(area.minY-m.display.y)*sy,
                  width:area.width*sx,height:area.height*sy).integral
}
static func windowRect(_ area:CGRect, _ m:Mapping) -> CGRect {
    pixelRect(area,m).intersection(CGRect(x:0,y:0,width:m.shotW,height:m.shotH))
}

struct Difference: Equatable {
    var count = 0, inButton = 0, box = CGRect.null, step = [0,0,0,0]   // step is B, G, R, A
    var same:Bool { count == 0 }
    var text:String {
        same ? "same" : "differ(n=\(count) box=\(Int(box.minX)),\(Int(box.minY)),\(Int(box.width))x\(Int(box.height)) maxstepBGRA=\(step.map(String.init).joined(separator:"/")))"
    }
}
// The box is in captured pixels from the window's top left corner.
static func difference(_ a:Frame, _ b:Frame, _ rect:CGRect, button:CGRect? = nil) -> Difference? {
    guard a.width == b.width, a.height == b.height, !rect.isEmpty,
          CGRect(x:0,y:0,width:a.width,height:a.height).contains(rect) else { return nil }
    var d = Difference(), x0 = Int.max, x1 = -1, y0 = Int.max, y1 = -1
    let left = Int(rect.minX), right = Int(rect.maxX), top = Int(rect.minY)
    a.pixels.withUnsafeBytes { p in b.pixels.withUnsafeBytes { q in
        for y in top..<Int(rect.maxY) {
            let i = y*a.stride, j = y*b.stride
            if memcmp(p.baseAddress!+i+left*4,q.baseAddress!+j+left*4,(right-left)*4) == 0 { continue }
            for x in left..<right {
                var changed = false
                for c in 0..<4 {
                    let s = abs(Int(p[i+x*4+c])-Int(q[j+x*4+c]))
                    if s > 0 { changed = true; d.step[c] = max(d.step[c],s) }
                }
                guard changed else { continue }
                d.count += 1
                if button?.contains(CGPoint(x:Double(x)+0.5,y:Double(y)+0.5)) == true { d.inButton += 1 }
                x0 = min(x0,x); x1 = max(x1,x); y0 = min(y0,y); y1 = max(y1,y)
            }
        }
    } }
    if d.count > 0 { d.box = CGRect(x:x0-left,y:y0-top,width:x1-x0+1,height:y1-y0+1) }
    return d
}

static func signed(_ a:UInt64, _ b:UInt64) -> Double {
    var t = mach_timebase_info_data_t(); mach_timebase_info(&t)
    return Double(Int64(bitPattern:a &- b)) * Double(t.numer) / Double(t.denom) / 1000
}
// Present and strictly later, by the product's own comparison.
static func clockFailure(_ time:UInt64?, cutoff:UInt64) -> Condition? {
    guard let time else { return .timeMissing }
    return Capture.newer(time,than:cutoff) ? nil : .timeNotLater
}

struct Tally {
    var pairs = 0, clean = 0
    var counts = [Condition:Int](), first = [Condition:Int]()
    mutating func add(_ failed:Set<Condition>) {
        pairs += 1
        if failed.isEmpty { clean += 1 }
        for c in failed { counts[c,default:0] += 1; if first[c] == nil { first[c] = pairs } }
    }
    // Stills are compared with each other once less than they are taken in each subscription.
    func verdict(expected:Int, stillPairs:Int, control:[String]) -> (pass:Bool,line:String) {
        var why = Condition.allCases.compactMap { c in counts[c].map {
            "\(c.rawValue) \($0)/\(c == .stillsDiffer ? stillPairs : expected) (first at pair \(first[c]!))" } }
        if pairs != expected { why.append("incomplete-run \(pairs)/\(expected)") }
        if !control.isEmpty { why.append("control-failed: "+control.joined(separator:", ")) }
        return why.isEmpty && clean == expected ? (true,"\(clean)/\(expected) stream-to-still and \(stillPairs)/\(stillPairs) still-to-still exact, every condition met")
            : (false,why.joined(separator:"; "))
    }
}

// A window is only a layer, a side and whether it is our own cover.
package struct Overlap: Equatable, Sendable {
    let layer:Int, bounds:CGRect, above:Bool, cover:Bool
    package init(layer:Int, bounds:CGRect, above:Bool, cover:Bool) { self.layer = layer; self.bounds = bounds; self.above = above; self.cover = cover }
}
static func counts(_ o:[Overlap]) -> String {
    func side(_ above:Bool) -> String {
        Dictionary(grouping:o.filter { $0.above == above }) { $0.layer }.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value.count)" }.joined(separator:",")
    }
    return "above[\(side(true))] below[\(side(false))] covers=\(o.filter(\.cover).count)"
}

struct Spread {
    var values = [Double]()
    var text:String {
        guard !values.isEmpty else { return "none" }
        let s = values.sorted()
        return "n=\(s.count) min=\(us(s[0])) median=\(us(s[s.count/2])) max=\(us(s[s.count-1])) at-or-below-zero=\(s.filter { $0 <= 0 }.count)"
    }
}
static func us(_ v:Double) -> String { String(format:"%.1f",v) }
}
#endif
