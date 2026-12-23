import AVFoundation
import TandemCore
@preconcurrency import LiveKitWebRTC

/// A clocked WebRTC audio device. Speaker output is optional.
/// One dedicated thread owns both 10 ms callbacks.
public final class WaveDevice: NSObject, LKRTCAudioDevice, @unchecked Sendable {
    public let deviceInputSampleRate = 48000.0, deviceOutputSampleRate = 48000.0
    public let inputIOBufferDuration = 0.01, outputIOBufferDuration = 0.01
    public let inputLatency = 0.0, outputLatency = 0.0
    public let inputNumberOfChannels = 1, outputNumberOfChannels = 1

    private let lock = NSLock()
    private var speaker: Speaker?
    public var renderedBuffers: Int { lock.withLock { speaker?.rendered ?? 0 } }
    static func startSpeaker(_ start: () throws -> Void) throws {
        do { try start() } catch { throw SessionIssue.speakerStart }
    }
    public func enableOutput() throws { try lock.withLock { speaker = try Speaker() } }
    private var sink: LKRTCAudioDeviceDelegate?
    private var playing = false, recording = false
    private var samples = [Int16]()
    private var cursor = 0
    private var ended: TimeInterval?
    public var speechEnd: TimeInterval? { lock.withLock { ended } }

    public static func load(_ url: URL) throws -> [Int16] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        let format = file.processingFormat
        guard format.channelCount == 1, format.sampleRate == 48000,
              file.length > 0, file.length <= 48000 * 30,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(file.length))
        else { throw Failure("Expected 48 kHz mono WAV, at most 30 s") }
        try file.read(into: buffer)
        let pcm = UnsafeBufferPointer(start: buffer.int16ChannelData![0], count: Int(buffer.frameLength))
        guard let last = pcm.lastIndex(where: { abs(Int($0)) > 100 }) else { throw Failure("Silent WAV") }
        return Array(pcm[...last])
    }

    public func enqueue(_ pcm: [Int16]) {
        lock.withLock {
            samples = pcm
            cursor = 0
            ended = nil
        }
    }

    // WebRTC serializes device lifecycle calls. Only the shared flags and
    // sample queue cross over to the audio thread.
    public private(set) var isInitialized = false
    public private(set) var isPlayoutInitialized = false
    public private(set) var isRecordingInitialized = false
    public var isPlaying: Bool { lock.withLock { playing } }
    public var isRecording: Bool { lock.withLock { recording } }

    public func initialize(with delegate: LKRTCAudioDeviceDelegate) -> Bool {
        lock.withLock { sink = delegate }
        isInitialized = true
        Thread.detachNewThread { [weak self] in
            var deadline = ProcessInfo.processInfo.systemUptime
            while self?.tick() == true {
                let now = ProcessInfo.processInfo.systemUptime
                deadline = max(now, deadline + 0.01)
                Thread.sleep(forTimeInterval: deadline - now)
            }
        }
        return true
    }

    public func terminateDevice() -> Bool {
        lock.withLock { sink = nil; recording = false; playing = false }
        isInitialized = false
        isRecordingInitialized = false
        isPlayoutInitialized = false
        return true
    }
    public func initializePlayout() -> Bool { isPlayoutInitialized = true; return true }
    public func initializeRecording() -> Bool { isRecordingInitialized = true; return true }
    public func startPlayout() -> Bool { lock.withLock { playing = true }; return true }
    public func startRecording() -> Bool { lock.withLock { recording = true }; return true }
    public func stopPlayout() -> Bool { lock.withLock { playing = false }; return true }
    public func stopRecording() -> Bool { lock.withLock { recording = false }; return true }

    private func tick() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let sink else { return false }
        var flags = AudioUnitRenderActionFlags()
        var time = AudioTimeStamp()
        time.mHostTime = mach_absolute_time()
        time.mFlags = .hostTimeValid
        var block = [Int16](repeating: 0, count: 480)
        block.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            if playing, sink.getPlayoutData(&flags, &time, 0, 480, &list) == noErr {
                speaker?.play(UnsafeRawBufferPointer(bytes))
            }
            guard recording else { return }
            bytes.initializeMemory(as: Int16.self, repeating: 0)
            let count = min(480, samples.count - cursor)
            if count > 0 {
                samples.withUnsafeBytes { src in
                    bytes.copyMemory(from: UnsafeRawBufferPointer(rebasing: src[(cursor*2)..<((cursor+count)*2)]))
                }
                cursor += count
            }
            let status = sink.deliverRecordedData(&flags, &time, 0, 480, &list, nil, nil)
            if status == noErr && count > 0 && cursor == samples.count {
                ended = ProcessInfo.processInfo.systemUptime
            }
        }
        return true
    }
}

/// The native WebRTC device handles mic sessions. The WAV device supplies
/// mono PCM itself, so route its remote channel to the default output here.
private final class Speaker: @unchecked Sendable {
    private let lock = NSLock()
    private var completions = 0
    var rendered: Int { lock.withLock { completions } }
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!

    init() throws {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try WaveDevice.startSpeaker { try engine.start() }
        player.play()
    }

    func play(_ bytes: UnsafeRawBufferPointer) {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480) else { return }
        buffer.frameLength = 480
        for (index, sample) in bytes.bindMemory(to: Int16.self).enumerated() {
            buffer.floatChannelData![0][index] = Float(sample) / 32768
        }
        let audible = bytes.bindMemory(to: Int16.self).contains { abs(Int($0)) > 100 }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self, audible else { return }
            self.lock.withLock { self.completions += 1 }
        }
    }
}
