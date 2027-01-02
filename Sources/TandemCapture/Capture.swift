import AppKit
import TandemCore
import ScreenCaptureKit
import TandemInput

public struct CaptureFailure: Error, CustomStringConvertible {
    public let description: String
    init(_ message: String) { description = message }
}

/// ScreenCaptureKit produces frames on a private queue. Keep a reference to
/// the most recent complete frame for static scenes and explicit screenshots.
public final class Capture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var displayTime: UInt64?
    private var failure: String?
#if DEBUG || CAPTURE_PROBE
    // Observations of the unchanged product path, and two places where a test run can refuse to go on.
    struct Reading {
        var cutoff:UInt64 = 0, held:UInt64?, image:CVPixelBuffer?, time:UInt64?, sample:CMSampleBuffer?
        var done:UInt64 = 0, latest:(CVPixelBuffer,UInt64)?, error:String?
    }
    @MainActor package var probe: CaptureProbe.Gate?
    @MainActor package static var probeWindows = [UInt32:pid_t]()     // Used by the standalone copy only
    @MainActor private var probeFiltered = [UInt32]()
    @MainActor private var stillSample: CMSampleBuffer?
    @MainActor var probeFilter: SCContentFilter? { source?.0 }
    private var firstFrame: (CVPixelBuffer,UInt64,CMSampleBuffer)?
    private var stopCode: String?
    @MainActor private var probeAsked = false       // This stream is starting or has started.
    private func note(_ buffer:CVPixelBuffer, _ time:UInt64?, _ sample:CMSampleBuffer) {
        lock.withLock { if let time, firstFrame == nil { firstFrame = (buffer,time,sample) } }
    }
    func probeFirst() -> (CVPixelBuffer,UInt64,CMSampleBuffer)? { lock.withLock { firstFrame } }
    static func probeMatches(_ pixels:Data, stride:Int, current:CVPixelBuffer, at bounds:CGRect, mapping:Mapping) -> Bool {
        let rect = CaptureProbe.windowRect(bounds,mapping)
        guard !rect.isEmpty, CVPixelBufferGetPixelFormatType(current) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetWidth(current) == mapping.shotW, CVPixelBufferGetHeight(current) == mapping.shotH,
              CVPixelBufferLockBaseAddress(current,.readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(current,.readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(current) else { return false }
        return pixels.withUnsafeBytes { bytes in
            (Int(rect.minY)..<Int(rect.maxY)).allSatisfy { y in
                memcmp(bytes.baseAddress! + y*stride + Int(rect.minX)*4,
                       base + y*CVPixelBufferGetBytesPerRow(current) + Int(rect.minX)*4,Int(rect.width)*4) == 0
            }
        }
    }
    // Asks the system to stop in this turn, then drops every held image.
    // The answer is false if the system reports that the stop failed. A stream that never
    // started cannot stop either, and has nothing to stop.
    @MainActor func probeStop(_ done:@escaping CaptureProbe.Answer) {
        lock.withLock { firstFrame = nil; latest = nil; displayTime = nil }
        stillSample = nil
        guard let stream else { done(true); return }
        let asked = probeAsked
        stream.stopCapture { error in
            let stopped = error == nil || !asked
            Task { @MainActor in done(stopped) }
        }
    }
    // The same order as refresh(after:mach_absolute_time()), with nothing between
    // the cutoff and the request except the product's own locked time check.
    @MainActor func reading() async -> Reading {
        var r = Reading()
        r.cutoff = mach_absolute_time()
        r.held = lock.withLock { displayTime }
        do { (r.image,r.time) = try await freshSample() } catch { r.error = CaptureProbe.code(error) }
        r.done = mach_absolute_time()
        r.sample = stillSample; stillSample = nil
        lock.withLock {
            if let latest, let displayTime { r.latest = (latest,displayTime) }
            if failure != nil { r.error = stopCode ?? "0:1" }
        }
        return r
    }
#endif
    @MainActor private var stream: SCStream?
    @MainActor private var source: (SCContentFilter, SCStreamConfiguration)?
    private let context = CIContext()
    @MainActor public private(set) var width = 1024, height = 640

    #if DEBUG
    // A local receiver trial shares only the selected offline process.
    @MainActor package var receiverPID: pid_t?
    // A confined rehearsal shares only its listed windows. See Confinement.
    @MainActor package var confinement: Confinement?
    #endif

    @MainActor public func start(windowID: CGWindowID? = nil) async throws {
        try await Self.starting { try await self.startStream(windowID:windowID) }
    }

    @MainActor static func starting(_ operation: () async throws -> Void) async throws {
        do { try await operation() }
        catch is CancellationError { throw CancellationError() }
        catch let error as CaptureFailure { throw error }
        catch {
            #if DEBUG
            if error is Confinement.Refusal { throw error }
            #endif
            throw SessionIssue.captureStart
        }
    }

    @MainActor private func startStream(windowID: CGWindowID?) async throws {
        #if DEBUG
        try confinement?.checkCapture()
        #endif
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let filter: SCContentFilter
        if let windowID {
            guard let window = content.windows.first(where: {
                $0.windowID == windowID && $0.owningApplication?.processID == getpid()
            }) else { throw CaptureFailure("ScreenCaptureKit cannot find fixture") }
            filter = SCContentFilter(desktopIndependentWindow: window)
        } else {
            let main = Displays.main
            guard let display = content.displays.first(where: { $0.displayID == main.id })
            else { throw CaptureFailure("No main display") }
            func desktop() -> SCContentFilter {
                let own = content.applications.filter { $0.processID == getpid() }
                return SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
            }
            #if DEBUG
            if let confinement {
                let listed = try confinement.capturable(content.windows.map {
                    .init(number:$0.windowID,pid:$0.owningApplication?.processID ?? 0,layer:$0.windowLayer)
                })
                filter = SCContentFilter(display:display,including:content.windows.filter { listed.contains($0.windowID) })
                probeFiltered = content.windows.map(\.windowID).filter(listed.contains)
                if #available(macOS 14.2,*) { filter.includeMenuBar = false }
            } else if let receiverPID {
                guard let receiver = content.applications.first(where: {
                    $0.processID == receiverPID && $0.bundleIdentifier == "dev.tandem.localreceiver"
                }) else { throw CaptureFailure("The local receiver is unavailable") }
                filter = SCContentFilter(display:display,including:[receiver],exceptingWindows:[])
            } else { filter = desktop() }
            #else
            filter = desktop()
            #endif
            width = Int(main.widthPt)
            height = Int(main.heightPt)
            layout = Displays.all()
        }
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        #if DEBUG
        // A window attached to a listed one is still a window the list does not name.
        if confinement != nil, #available(macOS 14.2,*) { config.includeChildWindows = false }
        #endif
        source = (filter,config)
        #if DEBUG || CAPTURE_PROBE
        try probe?(.filter(windows:probeFiltered))
        #endif
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        self.stream = stream
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "tandem.frames"))
        #if DEBUG || CAPTURE_PROBE
        try probe?(.start)
        probeAsked = true
        do { try await stream.startCapture() } catch { probeAsked = false; throw error }
        #else
        try await stream.startCapture()
        #endif
        for _ in 0..<100 {
            if lock.withLock({ latest != nil }) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw SessionIssue.captureStart
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        #if DEBUG || CAPTURE_PROBE
        lock.withLock { stopCode = CaptureProbe.code(error) }
        #endif
        lock.withLock { failure = error.localizedDescription }
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let box = CMSampleBufferGetSampleAttachmentsArray(
            sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
            box.first?[.status] as? Int == SCFrameStatus.complete.rawValue,
            let buffer = sample.imageBuffer else { return }
        let time = (box.first?[.displayTime] as? NSNumber)?.uint64Value
        #if DEBUG || CAPTURE_PROBE
        note(buffer,time,sample)
        #endif
        receive(buffer,time:time)
    }

    func receive(_ buffer: CVPixelBuffer, time: UInt64?) {
        lock.withLock {
            guard let time, Self.newer(time,than:displayTime ?? 0) else { return }
            latest = buffer
            displayTime = time
        }
    }

    @MainActor public func stop() async throws { try await stream?.stopCapture() }

    // Compare the WindowServer display clock, not arrival time on the stream queue.
    static func newer(_ time: UInt64?, than release: UInt64) -> Bool {
        guard let time else { return false }
        return time > release
    }

    #if DEBUG
    // Tests only: the one-shot picture, and the state that a started or ended stream leaves.
    @MainActor var snapshot: (() -> (CVPixelBuffer, UInt64?))?, noStill = false
    @MainActor func begin(_ layout: [DisplayGeometry], width: Int = 1024, height: Int = 640) {
        self.layout = layout
        self.width = width
        self.height = height
        lock.withLock { latest = nil; displayTime = nil; failure = nil }
    }
    func fail(_ reason: String) { lock.withLock { failure = reason } }
    #endif
    @MainActor private func freshSample() async throws -> (CVPixelBuffer, UInt64?) {
        #if DEBUG
        try confinement?.checkCapture()
        if noStill { throw SessionIssue.noFreshFrame }
        if let snapshot { return snapshot() }
        #endif
        guard let (filter, config) = source else { throw SessionIssue.noFreshFrame }
        // A static screen can leave the stream with no subsequent complete frame.
        // Request a new snapshot with the same application exclusion and sizing.
        let sample: CMSampleBuffer
        do { sample = try await SCScreenshotManager.captureSampleBuffer(contentFilter:filter,configuration:config) }
        catch is CancellationError { throw CancellationError() }
        catch { throw SessionIssue.noFreshFrame }
        guard let image = sample.imageBuffer, CVPixelBufferGetWidth(image) == width,
              CVPixelBufferGetHeight(image) == height else { throw SessionIssue.noFreshFrame }
        #if DEBUG || CAPTURE_PROBE
        stillSample = sample
        #endif
        return (image,SnapshotClock.time(sample))
    }

    @MainActor public func refresh(after release: UInt64) async throws {
        if lock.withLock({ Self.newer(displayTime,than:release) }) { return }
        let (image,time) = try await freshSample()
        try lock.withLock {
            if Self.newer(displayTime,than:release) { return }
            // The newest picture there is, also when it is too old for the caller.
            if let time, Self.newer(time,than:displayTime ?? 0) { latest = image; displayTime = time }
            guard Self.newer(time,than:release) else { throw SessionIssue.staleTimestamp }
        }
    }

    // Tandem's own input ended at this moment, or the Mac woke. A picture displayed earlier says so.
    private var inputEnd: UInt64?
    @MainActor package func inputEnded() { lock.withLock { inputEnd = mach_absolute_time() } }
    // A screen that shows no change sends no picture. One still shows it as it is now. If none can be had, the
    // picture at hand goes out with its note.
    @MainActor package func catchUp() async throws {
        guard let end = lock.withLock({ failure == nil && latest != nil ? inputEnd : nil }) else { return }
        do { try await refresh(after:end) } catch is SessionIssue {}
    }
    @MainActor package private(set) var note: String?
    @MainActor package var permitted: () -> Bool = { CGPreflightScreenCaptureAccess() }

    // Why there is no new picture while the stream still delivers. Nil: the capture itself has ended.
    @MainActor package func missing(_ error: Error) -> String? {
        guard error is CaptureFailure || error is SessionIssue, lock.withLock({ failure == nil }), permitted() else { return nil }
        return String(describing:error)
    }

    #if DEBUG
    // Every image leaves through buffer or jpeg. A lost list also drops the held frame and the stream.
    @MainActor private func confinedFrame() throws {
        guard let confinement else { return }
        do { try confinement.checkCapture() }
        catch {
            source = nil
            lock.withLock { latest = nil; displayTime = nil }
            if let stream { self.stream = nil; Task { try? await stream.stopCapture() } }
            throw error
        }
    }
    #endif

    private func latestBuffer() throws -> CVPixelBuffer { try newest().0 }
    // The picture, and whether it was displayed before Tandem's last input ended.
    private func newest() throws -> (CVPixelBuffer, Bool) {
        try lock.withLock {
            if let failure { throw CaptureFailure(failure) }
            guard let latest else { throw CaptureFailure("Missing screen frame") }
            return (latest,inputEnd.map { !Self.newer(displayTime,than:$0) } ?? false)
        }
    }

    @MainActor private var layout: [DisplayGeometry] = []
    @MainActor package var displays: () -> [DisplayGeometry] = Displays.all
    @MainActor private var serial = 0
    @MainActor var settled: [UInt32]?                         // Last quiet sample, until a screenshot.
    @MainActor package private(set) var reference: [UInt32]?  // The last screenshot, if it was settled.

    /// A restricted run may reveal only an approved rectangle of the main
    /// display. An empty rectangle blacks out both media paths.
    @MainActor public func buffer(region: CGRect? = nil) throws -> CVPixelBuffer { try current(region).0 }
    @MainActor private func current(_ region: CGRect?) throws -> (CVPixelBuffer, Bool) {
        #if DEBUG
        try confinedFrame()
        #endif
        guard layout.isEmpty || layout == displays() else { throw SessionIssue.displayChanged }
        let (image,earlier) = try newest()
        return (try masked(image,region:region),earlier)
    }

    @MainActor private func masked(_ raw: CVPixelBuffer, region: CGRect?) throws -> CVPixelBuffer {
        guard let region else { return raw }
        var output: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &output) == 0,
              let output else { throw CaptureFailure("Cannot allocate masked frame") }
        let rect = CGRect(x: region.minX, y: CGFloat(height) - region.maxY,
                          width: region.width, height: region.height)
        var image = CIImage(color: .black)
        if !rect.isEmpty {
            image = CIImage(cvPixelBuffer: raw).cropped(to: rect).composited(over: image)
        }
        context.render(image, to: output)
        return output
    }

    @MainActor public func shot(bridge: ToolBridge, region: CGRect? = nil) throws -> (FrameRecord, Data, Int) {
        let (buffer, earlier) = try current(region)
        guard let display = layout.first else { throw CaptureFailure("Main display capture required") }
        let mapping = Mapping(shotW: width, shotH: height, display: display)
        serial += 1
        let record = FrameRecord(id: FrameRecord.name(serial), mapping: mapping, layout: layout)
        let mark = bridge.lastClick.flatMap { mapping.toShot($0.x, $0.y) }.map { CGPoint(x: $0.x, y: $0.y) }
        let data = try encode(buffer, mark)
        reference = settled == nil ? nil : shown(Self.sample(buffer))
        note = earlier ? "No change of the screen has arrived since the last input finished." : nil
        bridge.record(record)
        return (record, data, try Self.hash(buffer))
    }

    private static func hash(_ buffer:CVPixelBuffer) throws -> Int {
        guard CVPixelBufferLockBaseAddress(buffer,.readOnly) == kCVReturnSuccess else { throw SessionIssue.recheck }
        defer { CVPixelBufferUnlockBaseAddress(buffer,.readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw SessionIssue.recheck }
        var hash = Hasher()
        hash.combine(bytes:UnsafeRawBufferPointer(start:base,count:CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer)))
        return hash.finalize()
    }

    @MainActor public func jpeg(crosshair: CGPoint? = nil) throws -> Data {
        #if DEBUG
        try confinedFrame()
        #endif
        return try encode(latestBuffer(), crosshair)
    }

    private func encode(_ buffer: CVPixelBuffer, _ mark: CGPoint?) throws -> Data {
        let image = CIImage(cvPixelBuffer: buffer)
        guard let cg = context.createCGImage(image, from: image.extent) else { throw CaptureFailure("Screen conversion failed") }
        let result = try Self.draw(cg, crosshair: mark)
        return try Self.jpegForChannel(result)
    }

    // Leave room for base64 expansion and tool metadata in a 256 KiB
    // event. Keep the full pixel grid so the frame mapping stays valid.
    static func jpegForChannel(_ image: CGImage) throws -> Data {
        let bitmap = NSBitmapImageRep(cgImage: image)
        for quality in [0.8, 0.65, 0.5, 0.35, 0.2, 0.1, 0.05] {
            guard let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: quality])
            else { throw CaptureFailure("JPEG encoding failed") }
            if data.count <= 180 * 1024 { return data }
        }
        throw SessionIssue.oversized
    }

    public static func draw(_ image: CGImage, crosshair: CGPoint?) throws -> CGImage {
        guard let crosshair else { return image }
        let width = image.width, height = image.height
        guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw CaptureFailure("Screen conversion failed") }
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let x = crosshair.x, y = CGFloat(height) - crosshair.y
        canvas.setStrokeColor(red: 1, green: 0, blue: 0, alpha: 1)
        canvas.setLineWidth(3)
        canvas.move(to: CGPoint(x: x - 15, y: y))
        canvas.addLine(to: CGPoint(x: x + 15, y: y))
        canvas.move(to: CGPoint(x: x, y: y - 15))
        canvas.addLine(to: CGPoint(x: x, y: y + 15))
        canvas.strokePath()
        guard let result = canvas.makeImage() else { throw CaptureFailure("Crosshair failed") }
        return result
    }
}

/// A readiness hint only. Ignore isolated caret blinks and clock ticks.
/// Motion never invalidates a click or changes the coordinate mapping.
struct QuietFrames {
    private var previous: [UInt32] = []
    private var quiet = 0
    // A delayed first update still gets the original observation window.
    // After visible feedback we can sample the 30 fps stream more often.
    private(set) var cadence = Duration.milliseconds(100)
    mutating func observe(_ pixels: [UInt32]) -> Bool {
        defer { previous = pixels }
        let changed = Self.differ(previous,pixels)
        if changed && !previous.isEmpty { cadence = .milliseconds(50) }
        quiet = changed ? 0 : quiet + 1
        return quiet >= 3
    }
    static func differ(_ old: [UInt32], _ new: [UInt32]) -> Bool {
        guard !new.isEmpty, old.count == new.count else { return true }
        let limit = new.count / 1000
        var changes = 0
        for index in new.indices where new[index] != old[index] {
            changes += 1
            if changes > limit { return true }
        }
        return false
    }
}

extension Capture {
    // A coarse sample of the current screen, for noticing that something changed.
    @MainActor package func fingerprint(region: CGRect? = nil) throws -> [UInt32] { Self.sample(try buffer(region:region)) }
    package static func differs(_ old: [UInt32], _ new: [UInt32]) -> Bool { QuietFrames.differ(old,new) }
    static func sample(_ buffer: CVPixelBuffer) -> [UInt32] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return [] }
        var pixels: [UInt32] = []
        for y in stride(from: 0, to: CVPixelBufferGetHeight(buffer), by: 8) {
            let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt32.self)
            for x in stride(from: 0, to: CVPixelBufferGetWidth(buffer), by: 8) { pixels.append(row[x]) }
        }
        return pixels
    }

    // Wait until a screen that differs from the baseline has settled. The
    // baseline is the prior settled image, or else the first one to settle here.
    // Nothing extends the deadline, which counts from start. Only a comparison
    // with a baseline gives timeout, and a flash that goes back is ignored.
    // proceed runs every 20 ms, apart from the samples. False ends the watch.
    @MainActor package static func watch(_ milliseconds: Int, prior: [UInt32]? = nil, since: ContinuousClock.Instant? = nil,
                                         clock: any SessionClock, proceed: () throws -> Bool,
                                         sample: () throws -> [UInt32]) async throws -> ScreenChange {
        let start = since ?? clock.now, deadline = start + .milliseconds(min(max(milliseconds,0),5000))
        let cadence = Duration.milliseconds(180)
        var tracker = QuietFrames(), baseline = prior, usesPrior = prior != nil
        var settled = start, changed: ContinuousClock.Instant?
        func ms(_ duration: Duration) -> Int { Int(duration / .milliseconds(1)) }
        func result(_ outcome: ScreenChange.Outcome) -> ScreenChange {
            ScreenChange(outcome,changeMs:changed.map { ms($0 - settled) },totalMs:ms(clock.now - start),prior:usesPrior)
        }
        func reach(_ time: ContinuousClock.Instant) async throws -> Bool {
            while clock.now < time {
                guard try proceed() else { return false }
                try await clock.sleep(until:min(time,clock.now + .milliseconds(20)))
            }
            return try proceed()
        }
        var due = usesPrior ? clock.now : clock.now + cadence
        while true {
            // A short last interval can show a change, but cannot prove quiet.
            let short = due > deadline
            guard try await reach(min(due,deadline)) else { return result(.cancelled) }
            if short && (baseline == nil || changed != nil) { return result(.changing) }
            let pixels = try sample()
            if let old = baseline, old.count != pixels.count { baseline = nil; usesPrior = false }
            if let old = baseline {
                if changed == nil, QuietFrames.differ(old,pixels) { changed = clock.now; tracker = QuietFrames() }
                if changed != nil, !short, tracker.observe(pixels) {
                    if QuietFrames.differ(old,pixels) { return result(.changed) }
                    changed = nil
                }
            } else if tracker.observe(pixels) { baseline = pixels; settled = clock.now }
            if clock.now >= deadline { return result(baseline == nil || changed != nil ? .changing : .timeout) }
            due = clock.now + cadence
        }
    }

    @MainActor package func watch(_ milliseconds: Int, region: CGRect?, prior: [UInt32]?, since: ContinuousClock.Instant,
                                  clock: any SessionClock, proceed: () throws -> Bool) async throws -> ScreenChange {
        settled = nil
        var last = [UInt32]()
        let seen = try await Self.watch(milliseconds,prior:prior,since:since,clock:clock,proceed:proceed) {
            last = Self.sample(try buffer(region:region))
            return last
        }
        if seen.settled { settled = last }
        return seen
    }

    // The settled image, once, if the screenshot just taken still shows it.
    @MainActor func shown(_ pixels: [UInt32]) -> [UInt32]? {
        defer { settled = nil }
        return settled.flatMap { QuietFrames.differ($0,pixels) ? nil : pixels }
    }

    // Ordinary input needs a frame displayed after execution, even when
    // the stream is idle. A repaint is a hint for the next decision. Neither
    // changed nor unchanged pixels establish that the receiver acted.
    @MainActor package func afterAction(region: CGRect?) async throws -> Bool {
        settled = nil
        try Task.checkCancellation()
        let finished = mach_absolute_time()
        let before = try fingerprint(region:region)
        try await refresh(after:finished)
        try Task.checkCancellation()
        let current = try fingerprint(region:region)
        guard !Self.differs(before,current) else { return false }
        settled = current
        return true
    }

    @MainActor public func settle(region: CGRect?) async throws -> Bool {
        var tracker = QuietFrames()
        settled = nil
        // Four matching observations still establish quiet. Start with the frame
        // already available. The first changed sample resets the quiet count.
        var remaining = Duration.milliseconds(700)
        while true {
            let pixels = Self.sample(try buffer(region: region))
            if tracker.observe(pixels) { settled = pixels; return true }
            guard remaining >= tracker.cadence else { return false }
            remaining -= tracker.cadence
            try await Task.sleep(for:tracker.cadence)
        }
    }
}
