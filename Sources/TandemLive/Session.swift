import Foundation
import TandemCore
import CoreVideo
@preconcurrency import LiveKitWebRTC

public enum TransportLink: Sendable { case up, wavering, down }

@MainActor
public protocol Brain {
    var events: AsyncStream<Data> { get }
    func connect(key: String) async throws
    func send(_ event: Object) throws
    func close()
}

private final class Channel: NSObject, LKRTCDataChannelDelegate {
    let (events, continuation) = AsyncStream<Data>.makeStream()
    func dataChannelDidChangeState(_ dataChannel: LKRTCDataChannel) {
        if dataChannel.readyState == .closed { continuation.finish() }
    }
    func dataChannel(_ dataChannel: LKRTCDataChannel, didReceiveMessageWith buffer: LKRTCDataBuffer) {
        continuation.yield(buffer.data)
    }
}

// WebRTC can return the same cached report more than once. Re-reading a quiet
// sample must not extend the time it counts as evidence that the mic is live.
struct ReviewSamples {
    private var timestamp: Double?
    private var duration: Double?
    mutating func fresh(_ level: Double, timestamp: Double, duration: Double?) -> Double? {
        guard (0...1).contains(level), timestamp.isFinite,
              self.timestamp.map({ timestamp > $0 }) ?? true else { return nil }
        if let duration {
            guard duration.isFinite, self.duration.map({ duration > $0 }) ?? true else { return nil }
            self.duration = duration
        }
        self.timestamp = timestamp
        return level
    }
}

@MainActor
public final class Session: Brain {
    private var reviewSamples = ReviewSamples()
    private let model: Model
    private let log: any SessionLog
    private let configurationOverride: Object?
    private let baseURL: URL
    private let factory: LKRTCPeerConnectionFactory
    private let peer: LKRTCPeerConnection
    private let channel: LKRTCDataChannel
    private let receiver = Channel()
    private let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    private let source: LKRTCVideoSource
    private let capturer: LKRTCVideoCapturer
    public var events: AsyncStream<Data> { receiver.events }

    nonisolated static func requireAudioTrack(_ added: Bool) throws {
        guard added else { throw SessionIssue.audioStart }
    }

    public init(model: Model, wave: WaveDevice?, log: any SessionLog, config: Object? = nil,
                baseURL: URL = URL(string: "https://api.openai.com/v1/")!) throws {
        self.model = model
        self.configurationOverride = config
        self.log = log
        self.baseURL = baseURL
        factory = LKRTCPeerConnectionFactory(encoderFactory: LKRTCDefaultVideoEncoderFactory(),
            decoderFactory: LKRTCDefaultVideoDecoderFactory(), audioDevice: wave)
        source = factory.videoSource(forScreenCast: true)
        capturer = LKRTCVideoCapturer(delegate: source)
        let configuration = LKRTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        guard let connection = factory.peerConnection(with: configuration, constraints: constraints, delegate: nil)
        else { throw Failure("WebRTC peer creation failed") }
        peer = connection
        try Self.requireAudioTrack(peer.add(factory.audioTrack(withTrackId: "voice"), streamIds: ["tandem"]) != nil)
        if model == .live {
            let options = LKRTCRtpTransceiverInit()
            options.direction = .sendOnly
            let video = factory.videoTrack(with: source, trackId: "screen")
            let h264 = factory.rtpSenderCapabilities(forKind: "video").codecs.filter { $0.name == "H264" }
            guard let tx = peer.addTransceiver(with: video, init: options), !h264.isEmpty
            else { throw Failure("No H.264 transceiver") }
            try tx.setCodecPreferences(h264, error: ())
        }
        guard let dc = peer.dataChannel(forLabel: "oai-events", configuration: LKRTCDataChannelConfiguration())
        else { throw Failure("WebRTC data channel failed") }
        channel = dc
        channel.delegate = receiver
    }

    public func video(_ buffer: CVPixelBuffer) {
        guard model == .live else { return }
        let frame = LKRTCVideoFrame(buffer: LKRTCCVPixelBuffer(pixelBuffer: buffer), rotation: ._0,
                                   timeStampNs: Int64(DispatchTime.now().uptimeNanoseconds))
        source.capturer(capturer, didCapture: frame)
    }

    public func makeOffer() async throws -> String {
        let offer = try await peer.offer(for: constraints)
        try await peer.setLocalDescription(offer)
        return offer.sdp
    }

    package static func httpIssue(status: Int, error: Object?) -> SessionIssue? {
        if status == 401 || status == 403 { return .credential }
        guard status == 429 else { return nil }
        // Live can send an exhausted balance as a message without a quota code.
        if error?["code"] as? String == "insufficient_quota" ||
            error?["type"] as? String == "insufficient_quota" ||
            (error?["message"] as? String)?.hasPrefix("You have no credits remaining.") == true {
            return .quota
        }
        return .limited
    }

    public func connect(key: String) async throws {
        let sdp = try await makeOffer()
        let path = model == .live ? "live/sessions" : "realtime/calls"
        var request = URLRequest(url: baseURL.appendingPathComponent(path), timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        var offer = model.offer(sdp)
        if let configurationOverride { offer["session"] = configurationOverride }
        if model == .live {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: offer)
        } else {
            let boundary = UUID().uuidString
            let json = String(decoding: try JSONSerialization.data(withJSONObject: model.config), as: UTF8.self)
            request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
            var body = ""
            for (name, text) in [("sdp", sdp), ("session", json)] {
                body += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(text)\r\n"
            }
            request.httpBody = Data((body + "--\(boundary)--\r\n").utf8)
        }
        log.write("send", ["type": "POST", "path": path, "offer": offer])
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        let (data, response) = try await client.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data) as? Object
        guard (200..<300).contains(status) else {
            let error = json?["error"] as? Object
            let message = error?["message"] as? String ?? "unrecognized response"
            log.write("receive", ["type": "HTTP error", "status": status, "message": message])
            if let issue = Self.httpIssue(status: status, error: error) { throw issue }
            throw Failure(log.safe("HTTP \(status) \(message)"))
        }
        let answer = model == .live ? (json?["transport"] as? Object)?["sdp"] as? String
                                    : String(data: data, encoding: .utf8)
        guard let answer else { throw Failure("Missing SDP answer") }
        let media = answer.components(separatedBy: .newlines).filter {
            $0.hasPrefix("m=") || $0 == "a=recvonly" || $0.contains("H264/") || $0.hasPrefix("a=max-message-size")
        }
        log.write("receive", ["type": "answer", "status": status, "media": media, "sdp": answer,
                              "session": json?["session"] ?? Object()])
        try await peer.setRemoteDescription(LKRTCSessionDescription(type: .answer, sdp: answer))
    }

    public func send(_ event: Object) throws {
        let data = try JSONSerialization.data(withJSONObject: event, options: [.withoutEscapingSlashes])
        guard channel.readyState == .open, channel.sendData(LKRTCDataBuffer(data: data, isBinary: false))
        else {
            // A tool result can race the end of the receive stream. Only a
            // confirmed disconnect should follow the stream's reconnect path.
            if link == .down { throw Failure(LiveBrain.closedMessage) }
            throw Failure("Data channel send failed (\(data.count) bytes)")
        }
        log.write("send", event)
    }

    public func setAudio(input: Bool, output: Bool) {
        for track in peer.senders.compactMap(\.track) where track.kind == "audio" {
            track.isEnabled = input
        }
        for track in peer.receivers.compactMap(\.track) where track.kind == "audio" {
            track.isEnabled = output
        }
    }

    // Read the existing outgoing track. A user can interrupt the review before
    // the network transcript arrives. Never open a second microphone here.
    public func inputLevel() async -> Double? {
        let report = await peer.statistics()
        for row in report.statistics.values where row.type == "media-source" {
            if let level = row.values["audioLevel"] as? NSNumber {
                return reviewSamples.fresh(level.doubleValue, timestamp:row.timestamp_us,
                    duration:(row.values["totalSamplesDuration"] as? NSNumber)?.doubleValue)
            }
        }
        return nil
    }

    public func logStats() async {
        let report = await peer.statistics()
        for row in report.statistics.values where ["outbound-rtp", "remote-inbound-rtp", "inbound-rtp"].contains(row.type) {
            log.write("local", ["type": row.type, "values": row.values])
        }
    }

    // What the transport itself reports. Read by the app to notice a dead connection.
    public var link: TransportLink {
        if channel.readyState == .closed || channel.readyState == .closing { return .down }
        switch peer.connectionState {
        case .failed, .closed: return .down
        case .disconnected: return .wavering
        default: return .up
        }
    }

    public func close() {
        channel.close()
        peer.close()
        receiver.continuation.finish()
    }
}
