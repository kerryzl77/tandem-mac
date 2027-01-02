#if DEBUG || CAPTURE_PROBE
import CoreGraphics
import Foundation
import ScreenCaptureKit
import TandemInput

extension CaptureProbe {
    /// The real capture behind an Environment. The caller supplies what only it can see.
    @MainActor static func live(_ launch:Launch, make:@escaping () -> Capture, loss:@escaping () -> Code?, pointer:@escaping () -> CGPoint?,
                                overlaps:@escaping () -> [Overlap], emit:@escaping (String) -> Void, mapping:Mapping) -> Environment {
        var capture:Capture?, described = false
        let stopping = Stopping()
        return Environment(open:{ gate in
            let c = make(); capture = c
            c.probe = gate
            stopping.begin()
            do { try await c.start() } catch { stopping.started(c.probeStop); throw error }
            stopping.started(c.probeStop)
            try gate(.start)
            if !described, let f = c.probeFilter {
                described = true
                emit("filter contentRect=\(box(f.contentRect)) pointPixelScale=\(f.pointPixelScale)")
            }
            guard let (image,time,sample) = c.probeFirst() else { throw CocoaError(.fileNoSuchFile) }
            return Opened(image:image,time:time,sample:sample)
        },read:{
            if let c = capture { return await c.reading() }
            var r = Capture.Reading(); r.error = "0:0"; return r
        },stop:{ done in
            guard let c = capture else { done(true); return }
            capture = nil
            stopping.stop(c.probeStop,done)
        },loss:loss,pointer:pointer,overlaps:overlaps,emit:emit,mapping:mapping,window:launch.target.window,
          bounds:launch.targetBounds,windows:Array(launch.captured.keys),button:launch.target.control)
    }
}
#endif
