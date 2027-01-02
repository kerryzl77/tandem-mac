#if DEBUG || CAPTURE_PROBE
import CoreGraphics
import CoreVideo
import Foundation
import ScreenCaptureKit
import TandemInput

extension CaptureProbe {
package struct Opened { let image:CVPixelBuffer, time:UInt64, sample:CMSampleBuffer? }

package struct Plan: Sendable {
    let name:String, subscriptions:Int, stills:Int, rest:Duration
    package init(name:String, subscriptions:Int, stills:Int, rest:Duration = .zero) {
        self.name = name; self.subscriptions = subscriptions; self.stills = stills; self.rest = rest
    }
    package static let full = [Plan(name:"main",subscriptions:100,stills:2),
                               Plan(name:"idle",subscriptions:1,stills:20,rest:.seconds(5))]
}

// Everything that touches the desktop comes in through these closures. The offline test supplies its own.
@MainActor package struct Environment {
    var open:(@escaping Gate) async throws -> Opened
    var read:() async -> Capture.Reading
    var stop:(@escaping Answer) -> Void        // Starts the stop now and calls back with whether it worked
    var loss:() -> Code?                       // What is lost right now. Synchronous, asked about every 20 ms
    var pointer:() -> CGPoint?
    var overlaps:() -> [Overlap] = { [] }      // Every other on-screen window crossing the receiver
    var rest:(Duration) async -> Void = { try? await Task.sleep(for:$0) }
    var closeLimit:() async -> Void = { try? await Task.sleep(for:.milliseconds(Limits.stop)) }
    var emit:(String) -> Void                  // Numbers and fixed codes only
    var mapping:Mapping
    var window:Int, bounds:CGRect              // The receiving window
    var windows:[UInt32]                       // Exactly what the filter must hold
    var button:CGRect?                         // Accessibility bounds, global points
    var matches:(Frame,CVPixelBuffer,CGRect,Mapping) -> Bool = {
        Capture.probeMatches($0.pixels,stride:$0.stride,current:$1,at:$2,mapping:$3)
    }
}

static func timePath(_ sample:CMSampleBuffer?, _ time:UInt64?) -> String {
    guard let sample else { return time == nil ? "none" : "given" }
    let box = CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary:false) as? [[SCStreamFrameInfo:Any]]
    if box?.first?[.displayTime] as? NSNumber != nil { return "attachment" }
    return time != nil ? "presentation" : sample.presentationTimeStamp.isNumeric ? "presentation-rejected" : "none"
}
// Standard code points and hashes. -1 is absent and 2 is unspecified.
static func colorTags(_ b:CVPixelBuffer) -> String {
    func value(_ k:CFString, _ f:(CFString) -> Int32) -> Int32 {
        guard let v = CVBufferCopyAttachment(b,k,nil), CFGetTypeID(v) == CFStringGetTypeID() else { return -1 }
        return f(v as! CFString)
    }
    var space = "none"
    if let s = CVImageBufferGetColorSpace(b)?.takeUnretainedValue() {
        let icc = s.copyICCData() as Data? ?? Data(), name = s.name as String?
        let known = [CGColorSpace.sRGB as String:"sRGB",CGColorSpace.displayP3 as String:"P3",CGColorSpace.itur_709 as String:"709"]
        space = "\(name.map { known[$0] ?? String(hash(Data($0.utf8)),radix:16) } ?? "unnamed") icc=\(icc.count)/\(String(hash(icc),radix:16))"
    }
    return "primaries=\(value(kCVImageBufferColorPrimariesKey,CVColorPrimariesGetIntegerCodePointForString)) transfer=\(value(kCVImageBufferTransferFunctionKey,CVTransferFunctionGetIntegerCodePointForString)) matrix=\(value(kCVImageBufferYCbCrMatrixKey,CVYCbCrMatrixGetIntegerCodePointForString)) space=\(space)"
}
static func box(_ r:CGRect) -> String { [r.minX,r.minY,r.width,r.height].map { String(format:"%.1f",Double($0)) }.joined(separator:",") }
static func scaling(_ sample:CMSampleBuffer?) -> String {
    guard let sample, let info = (CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary:false) as? [[SCStreamFrameInfo:Any]])?.first
    else { return "none" }
    let rect = (info[.contentRect] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation:$0) }
    func n(_ k:SCStreamFrameInfo) -> Double { (info[k] as? NSNumber)?.doubleValue ?? -1 }
    return "contentRect=\(rect.map(box) ?? "none") scaleFactor=\(n(.scaleFactor)) contentScale=\(n(.contentScale))"
}

// Nil when the run was lost. The caller then reports only the abort.
@MainActor static func run(_ session:Session, _ plan:Plan) async -> (pass:Bool,line:String,tally:Tally)? {
    let env = session.env, total = plan.subscriptions*plan.stills, stillPairs = plan.subscriptions*(plan.stills-1), map = env.mapping
    let bounds = env.bounds, rect = windowRect(bounds,map)
    let button = env.button.map { pixelRect($0,map) }
    let d = map.display
    env.emit("display points=\(Int(d.widthPt))x\(Int(d.heightPt)) scale=\(d.scale) native=\(Int(d.widthPt*d.scale))x\(Int(d.heightPt*d.scale)) captured=\(map.shotW)x\(map.shotH)")
    env.emit("window number=\(env.window) points=\(box(bounds)) captured=\(box(rect)) button=\(button.map(box) ?? "none")")
    var tally = Tally(), previous:UInt64?, baseline:Frame?, stillBaseline:Frame?, last:(Frame,CVPixelBuffer,UInt64)?
    var streamPrev = Spread(), firstPrev = Spread(), streamCut = Spread(), stillCut = Spread(), stillDone = Spread()
    var ahead = [Double](), lateAhead = [Double](), late = 0, stillDrift = 0, baseDrift = 0, stillBaseDrift = 0
    var streamPaths = [String:Int](), stillPaths = [String:Int](), tagPairs = [String:Int](), scales = [String:Int]()
    var chosen = [String:Int](), chosenDiffers = 0, insideOnly = 0, partly = 0, outside = 0, differing = 0, nearPointer = 0
    var driftSubscriptions = 0, sets = [String:String]()
    func name(_ o:[Overlap]) -> String {
        let t = counts(o)
        if let n = sets[t] { return n }
        let n = "W\(sets.count+1)"; sets[t] = n; env.emit("overlapping windows \(n): \(t)"); return n
    }
    var old = ["first stream not after previous subscription's still":0,"first stream after cutoff":0,
               "still not after cutoff or missing":0,"still after completion":0]
    for s in 1...plan.subscriptions {
        let (opened,failure) = await session.open()
        guard session.lost == nil else { return nil }
        let base = opened.flatMap { Frame($0.image) }
        var baseText = "none"
        if let base, let first = baseline {
            let x = difference(first,base,rect); baseText = x?.text ?? "size-changed"
            if x?.same != true { baseDrift += 1 }
        } else if let base { baseline = base; baseText = "reference" }
        let colors = base.map { rect.isEmpty ? 0 : $0.colors(in:rect) } ?? 0
        let streamTags = opened.map { colorTags($0.image) } ?? "none", streamScale = scaling(opened?.sample)
        let streamPath = opened == nil ? "none" : timePath(opened?.sample,opened?.time)
        env.emit("subscription \(s) \(failure.map { "failed "+$0 } ?? "started") distinctColors=\(colors) versusFirstSubscription=\(baseText)")
        var stillBefore:Frame?, drifted = false
        for k in 1...plan.stills {
            await session.rest(plan.rest)
            guard session.check() else { return nil }
            var failed = Set<Condition>()
            let pointer = env.pointer(), windows = env.overlaps()
            var facts = [String]()
            if let pointer {
                let p = pixelRect(CGRect(origin:pointer,size:.zero),map).origin
                facts.append("pointer=\(Int(p.x-rect.minX)),\(Int(p.y-rect.minY))\(bounds.contains(pointer) ? "(inside window)" : "") windows=\(name(windows))")
            } else { facts.append("pointer=unknown windows=\(name(windows))") }
            if let opened, let base {
                // Checked before the request, about every 20 ms during it, and right after it.
                guard let r = await session.read() else { return nil }
                let after = env.overlaps(), moved = env.pointer()
                if after != windows { facts.append("windowsAfter=\(name(after))") }
                if moved != pointer { facts.append("pointerMoved") }
                if colors < 2 { failed.insert(.blank) }
                let path = r.image == nil ? "none" : timePath(r.sample,r.time)
                streamPaths[streamPath,default:0] += 1; stillPaths[path,default:0] += 1
                facts.append("path stream=\(streamPath) still=\(path)")
                let held = r.held ?? opened.time
                var t = [String]()
                if let previous {
                    let v = signed(held,previous); streamPrev.values.append(v); t.append("stream-prevStill=\(us(v))")
                    if k == 1 {
                        let f = signed(opened.time,previous); firstPrev.values.append(f)
                        if f <= 0 { old["first stream not after previous subscription's still"]! += 1 }
                    }
                } else { t.append("stream-prevStill=none") }
                let c = signed(held,r.cutoff); streamCut.values.append(c); t.append("stream-cutoff=\(us(c))")
                if k == 1, opened.time > r.cutoff { old["first stream after cutoff"]! += 1 }
                if c > 0 { ahead.append(c) }
                if let time = r.time {
                    stillCut.values.append(signed(time,r.cutoff)); stillDone.values.append(signed(time,r.done))
                    t.append("still-cutoff=\(us(signed(time,r.cutoff))) still-done=\(us(signed(time,r.done)))")
                    if time > r.done { old["still after completion"]! += 1 }
                    previous = time
                }
                facts.append("us "+t.joined(separator:" ")+" request=\(us(signed(r.done,r.cutoff)))")
                let arrived = (r.latest?.1 ?? held) > held
                if arrived { late += 1 }
                // Which image refresh(after:) would have installed for this cutoff.
                var use = "still"
                if Capture.newer(r.held,than:r.cutoff) { use = "held-stream" }
                else if let l = r.latest, Capture.newer(l.1,than:r.cutoff) { use = "late-stream"; lateAhead.append(signed(l.1,r.cutoff)) }
                chosen[use,default:0] += 1
                facts.append("laterStream=\(arrived ? 1 : 0) productUses=\(use)")
                if use != "still", let l = r.latest, let f = Frame(l.0) {
                    let x = difference(base,f,rect)
                    if x?.same != true { chosenDiffers += 1 }
                    facts.append("productStream=\(x?.text ?? "size-changed")")
                }
                if let error = r.error { failed.insert(.still); facts.append("error=\(error)") }
                if r.image != nil, let bad = clockFailure(r.time,cutoff:r.cutoff) {
                    failed.insert(bad); old["still not after cutoff or missing"]! += 1
                }
                if let image = r.image, let still = Frame(image) {
                    let x = difference(base,still,rect,button:button), equal = env.matches(base,image,bounds,map)
                    if !equal { failed.insert(.pixels) }
                    if equal != (x?.same == true) { failed.insert(.internalMismatch) }
                    var note = "pixels=\(x?.text ?? "size-changed")"
                    if let x, !x.same {
                        differing += 1; drifted = true
                        let patch = CGRect(x:map.display.x+(rect.minX+x.box.minX)*map.display.widthPt/Double(map.shotW),
                                           y:map.display.y+(rect.minY+x.box.minY)*map.display.heightPt/Double(map.shotH),
                                           width:x.box.width*map.display.widthPt/Double(map.shotW),height:x.box.height*map.display.heightPt/Double(map.shotH))
                        let crossing = (windows+after.filter { !windows.contains($0) }).filter { $0.above && $0.bounds.intersects(patch) }
                        note += " windowsAbovePatch=\(counts(crossing))"
                        if button == nil { note += " button=unknown" }
                        else if x.inButton == x.count { insideOnly += 1; note += " button=inside" }
                        else if x.inButton == 0 { outside += 1; note += " button=outside" }
                        else { partly += 1; note += " button=partly(\(x.inButton)/\(x.count))" }
                        if let pointer {
                            let p = pixelRect(CGRect(origin:pointer,size:.zero),map).origin
                            let q = CGPoint(x:p.x-rect.minX,y:p.y-rect.minY)
                            let near = x.box.insetBy(dx:-32,dy:-32).contains(q)
                            if near { nearPointer += 1 }
                            if near { note += " pointerNearPatch" }
                        }
                    }
                    facts.append(note)
                    if let stillBefore {
                        let y = difference(stillBefore,still,rect)
                        if y?.same != true { stillDrift += 1; failed.insert(.stillsDiffer) }
                        facts.append("previousStill=\(y?.text ?? "size-changed")")
                    }
                    if k == 1 {
                        if let stillBaseline { if difference(stillBaseline,still,rect)?.same != true { stillBaseDrift += 1 } }
                        else { stillBaseline = still }
                    }
                    stillBefore = still
                    tagPairs["stream{\(streamTags)} still{\(colorTags(image))}",default:0] += 1
                    scales["stream{\(streamScale)} still{\(scaling(r.sample))}",default:0] += 1
                    last = (still,image,r.cutoff)
                } else if r.image != nil { failed.insert(.pixels); facts.append("pixels=unreadable") }
                else { failed.insert(.still) }
            } else {
                failed.insert(.stream)
            }
            guard session.check() else { return nil }
            tally.add(failed); session.pairDone()
            let bad = failed.map(\.rawValue).sorted().joined(separator:",")
            env.emit("pair \(tally.pairs) (\(s).\(k)) "+facts.joined(separator:" | ")+(bad.isEmpty ? " | ok" : " | FAILED "+bad))
        }
        if drifted { driftSubscriptions += 1 }
        await session.close()
        guard session.lost == nil else { return nil }
    }
    env.emit("--- logged, not judged")
    env.emit("stream time path \(streamPaths) still time path \(stillPaths)")
    env.emit("us stream minus previous still, all pairs: \(streamPrev.text)")
    env.emit("us first stream minus previous subscription's still: \(firstPrev.text)")
    env.emit("us stream minus cutoff: \(streamCut.text)")
    env.emit("us still minus cutoff: \(stillCut.text)")
    env.emit("us still minus completion: \(stillDone.text)")
    env.emit("later stream frame arrived during \(late) requests")
    env.emit("FUTURE stream already later than the cutoff: \(ahead.count) pairs, us ahead \(Spread(values:ahead).text)")
    env.emit("stream frame that arrived in the request and is later than the cutoff: \(lateAhead.count) pairs, us ahead \(Spread(values:lateAhead).text)")
    env.emit("image refresh() would use \(chosen), differing from the first frame when that is a stream frame: \(chosenDiffers)")
    env.emit("stream to still: \(differing) differing pairs, in \(driftSubscriptions)/\(plan.subscriptions) subscriptions")
    env.emit("still to previous still: \(stillDrift)/\(stillPairs) differ")
    env.emit("across subscriptions, versus the first: stream frames that differ \(baseDrift), first stills that differ \(stillBaseDrift)")
    env.emit("differing pairs \(differing): inside button \(insideOnly), partly \(partly), outside \(outside), near pointer \(nearPointer)")
    for (k,v) in tagPairs.sorted(by:{ $0.key < $1.key }) { env.emit("color tags in \(v) pairs: \(k)") }
    for (k,v) in scales.sorted(by:{ $0.key < $1.key }) { env.emit("scaling in \(v) pairs: \(k)") }
    env.emit("old helper's combined time guard, by part: "+old.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator:"; "))
    // One deliberate wrong byte, and one time equal to its cutoff. Memory only.
    var control = [String]()
    if let (still,image,cutoff) = last, !rect.isEmpty {
        var bytes = still.pixels
        let at = Int(rect.midY)*still.stride + Int(rect.midX)*4
        if !env.matches(still,image,bounds,map) { control.append("identical image rejected") }
        bytes[bytes.startIndex+at] ^= 1
        if env.matches(Frame(pixels:bytes,like:still),image,bounds,map) { control.append("changed byte accepted") }
        if clockFailure(cutoff,cutoff:cutoff) != .timeNotLater { control.append("equal time accepted") }
        if clockFailure(cutoff+1,cutoff:cutoff) != nil { control.append("later time rejected") }
    } else { control.append("no still to test") }
    env.emit("control "+(control.isEmpty ? "ok: identical accepted, one changed byte rejected, equal time rejected, later time accepted" : "FAILED "+control.joined(separator:", ")))
    let v = tally.verdict(expected:total,stillPairs:stillPairs,control:control)
    return (v.pass,v.line,tally)
}

/// Runs every plan, stops everything, and returns the one final line.
@MainActor package static func measure(_ session:Session, plans:[Plan]) async -> Report {
    session.begin()
    var runs = [(name:String,pass:Bool,line:String)]()
    for plan in plans where session.lost == nil {
        session.env.emit("=== \(plan.name) run: \(plan.subscriptions) subscriptions, \(plan.stills) stills each")
        guard let r = await run(session,plan) else { break }
        runs.append((plan.name,r.pass,r.line))
    }
    session.check()
    await session.end()
    if let code = session.lost { return session.aborted(code) }
    return verdict(runs)
}
static func verdict(_ runs:[(name:String,pass:Bool,line:String)]) -> Report {
    let pass = !runs.isEmpty && runs.allSatisfy(\.pass)
    return Report(line:(pass ? "PASS " : "HOLD ")+runs.map { "\($0.name): \($0.pass && !pass ? "ok, " : "")\($0.line)" }.joined(separator:" || "),exit:pass ? 0 : 1,code:nil)
}

// A separate question: does a focused field return to exactly the same image? It never affects PASS or HOLD.
@MainActor package static func field(_ session:Session, seconds:Double = 10) async -> Report {
    session.begin()
    let r = await sampleField(session,seconds)
    session.check()
    await session.end()
    if let code = session.lost { return session.aborted(code) }
    return r
}
@MainActor private static func sampleField(_ session:Session, _ seconds:Double) async -> Report {
    let env = session.env, map = env.mapping, bounds = env.bounds, shown = windowRect(bounds,map)
    let rect = CGRect(origin:.zero,size:shown.size)
    let field = env.button.map { pixelRect($0,map).offsetBy(dx:-shown.minX,dy:-shown.minY) }
    func done(_ answer:String, _ why:String) -> Report { Report(line:"FIELD \(answer) \(why)",exit:["YES":0,"NO":1][answer] ?? 2,code:nil) }
    guard let field, !rect.isEmpty else { return done("VOID","needs the control bounds") }
    let (first,failure) = await session.open(), opened = first != nil
    if let failure { env.emit("start failed \(failure)") }
    var images = [Frame](), runs = [(image:Int,start:Double,count:Int)](), clock:UInt64?, end = 0.0
    var samples = 0, errors = 0, clocks = 0, outside = 0, windows = Set<String>(), pointers = Set<String>()
    while opened, session.lost == nil, samples+errors < 5000, errors < 50 {
        guard let r = await session.read() else { break }
        windows.insert(counts(env.overlaps())); if let p = env.pointer() { pointers.insert("\(Int(p.x)),\(Int(p.y))") }
        if clock == nil { clock = r.cutoff }
        end = signed(r.cutoff,clock!)/1000
        if end >= seconds*1000 { break }
        guard r.error == nil, let image = r.image, let f = Frame(image)?.cropped(shown) else { errors += 1; continue }
        if clockFailure(r.time,cutoff:r.cutoff) != nil { clocks += 1 }
        samples += 1
        var id = images.firstIndex { difference($0,f,rect)?.same == true }
        if id == nil {
            if let first = images.first {
                let d = difference(first,f,rect,button:field)
                if d == nil || d!.inButton != d!.count { outside += 1 }
                env.emit("image \(images.count+1) versus image 1: \(d?.text ?? "size-changed") inside field \(d?.inButton ?? 0)/\(d?.count ?? 0)")
            }
            images.append(f); id = images.count-1
        }
        if runs.last?.image == id { runs[runs.count-1].count += 1 } else { runs.append((id!,end,1)) }
    }
    await session.close()
    guard session.lost == nil else { return done("VOID","lost") }   // Replaced by the abort line.
    // A phase lasts from its first sample to the first sample of the next phase.
    func stop(_ i:Int) -> Double { i+1 < runs.count ? runs[i+1].start : end }
    env.emit("phases (image@startMs+lengthMs, first and last are cut short): "+runs.enumerated().map { "\($1.image+1)@\(Int($1.start))+\(Int(stop($0)-$1.start))" }.joined(separator:" "))
    var never = 0, unresolved = 0, worst = 0.0, transient = 0
    for n in images.indices {
        let mine = runs.indices.filter { runs[$0].image == n }
        let gaps = zip(mine,mine.dropFirst()).map { runs[$1].start-stop($0) }
        worst = max(worst,gaps.max() ?? 0)
        let single = mine.count == 1 && images.count > 1
        if single { if stop(mine[0]) > end-2000 { unresolved += 1 } else { never += 1; transient += runs[mine[0]].count } }
        env.emit("image \(n+1): phases=\(mine.count) lengthsMs=\(Spread(values:mine.map { stop($0)-runs[$0].start }).text) longestAbsenceMs=\(gaps.max().map(us) ?? "none")\(single ? (stop(mine[0]) > end-2000 ? " seen once near the end" : " NEVER RETURNED") : "")")
    }
    env.emit("samples \(samples), about \(us(samples > 1 ? end/Double(samples) : 0)) ms apart, capture errors \(errors), clock failures \(clocks), pointer positions \(pointers.count), overlapping windows \(windows.sorted().joined(separator:"; "))")
    if !opened || errors > 0 || clocks > 0 || samples < 20 {
        return done("VOID","capture errors \(errors), clock failures \(clocks), samples \(samples)")
    }
    if images.count == 1 { return done("VOID","only one image in \(samples) samples, so no cursor blink was seen") }
    let facts = "\(images.count) distinct images, \(never) never returned (\(transient)/\(samples) samples), \(unresolved) seen once near the end, longest absence \(us(worst)) ms, \(outside) differ outside the field"
    if outside > 0 || never > 0 { return done("NO",facts) }
    return unresolved > 0 ? done("VOID",facts) : done("YES",facts)
}
}
#endif
