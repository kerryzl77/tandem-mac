// Give callers a stable recovery category. Failure descriptions and server
// messages are diagnostics and cannot select a permission pane.
public enum SessionIssue: String, Error, CustomStringConvertible {
    case captureStart = "ScreenCaptureKit could not start"
    case screenPermission = "Missing Screen Recording permission"
    case microphonePermission = "Missing Microphone permission"
    case microphoneMissing = "No microphone connected"
    case oversized = "Full-resolution screenshot exceeds the data channel budget"
    case noFreshFrame = "No fresh screen after takeover"
    case staleTimestamp = "Missing or stale screen timestamp after takeover"
    case displayChanged = "Display layout changed"
    case recheck = "Couldn’t check the desktop"
    case credential = "An API key is needed."
    case quota = "API quota exhausted"
    case limited = "Request rate limited"
    case toolLimit = "Tool limit reached"
    case requestTooLong = "That request is too long to send in one piece"
    case speakerStart = "Speaker playback could not start."
    case audioStart = "The session audio track could not start."
    case unavailable = "The session is no longer available."
    case controls = "Pointer over controls. Move the bubble first."

    public var description: String { rawValue }
}
