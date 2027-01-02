import Foundation
import TandemCapture
import TandemCore
import TandemLive
import TandemInput

enum SessionNotice {
    private static let unfinished = "Tandem couldn’t finish. Try again after checking the last result."
    private static let connection = "Tandem couldn’t finish. Try again after checking your connection."
    private static let disabledTap = "Input monitoring stopped or timed out. Check Input Monitoring in Privacy & Security and reopen Tandem."
    private static let control = "Tandem can’t control the Mac. Check Accessibility in Welcome and reopen Tandem."
    private static let key = "Tandem can’t use this key. Test a key with Live access in Welcome."
    private static let limit = "This task reached its limit. Check the result and ask for a smaller step."
    private static let changed = "The screen changed. Bring the target window forward and try again."
    private static let takeover = "You took control. Check the result and start again when ready."

    // Only locally generated stop labels enter this switch.
    static func stop(_ reason: String) -> String {
        switch reason {
        case "Stopped": return "Stopped. Type a request, or press the mic to talk."
        case "Esc pressed twice", "Stopped by double Escape":
            return "Stopped by double Escape. Type a request, or press the mic to talk."
        case PanelKeys.periodStop, "Command-Shift-period":
            return "Stopped by ⌘⇧. Type a request, or press the mic to talk."
        case "REFUSED", "Declined. Nothing approved.":
            return "Nothing was approved. Start again if you want to retry."
        case "Idle session ended", "Paused session ended after five minutes":
            return "Five minutes passed without a request. Click the bubble to start again."
        case "Timeout": return limit
        case "User input or stop", "Interrupted by user input", "INTERRUPTED": return takeover
        case "Release failed": return "A key or button may still be down. Release it and reopen Tandem."
        case "Input tap disabled": return disabledTap
        default: return unfinished
        }
    }

    // Keep diagnostics and remote text out of recovery decisions.
    static func recheckFailure(_ error: Error) -> Error {
        switch error {
        case is SessionIssue, is InputFailure, is PostError: return error
        default: return SessionIssue.recheck
        }
    }

    static func failure(_ error: Error) -> String {
        if error is Vault.Status { return "Keychain didn't unlock. Start again to use the saved key." }
        if BackendHistory.exhausted(error) || error is BackendHistory.Rollover {
            return "Session history filled up. I couldn’t resume. Check the last result before retrying."
        }
        if let issue = error as? SessionIssue {
            switch issue {
            case .captureStart:
                return "Screen capture couldn’t start. In Screen Recording, remove Tandem (−), add this copy (+) and reopen it."
            case .screenPermission:
                return "This copy can’t access Screen Recording. Check the switch in Settings, then reopen Tandem."
            case .microphonePermission:
                return "Microphone access is off. Type a request or allow Microphone in Welcome."
            case .microphoneMissing:
                return "No microphone is connected. Connect one and try again, or type a request."
            case .oversized:
                return "The screen image is too large to send. Reduce the display resolution and try again."
            case .noFreshFrame:
                return "Tandem couldn’t get a fresh image. Bring the target window forward and try again."
            case .staleTimestamp:
                return "Tandem couldn’t verify the image time. Wait for the screen to update and try again."
            case .recheck:
                return "Tandem couldn’t recheck your work. Check the result and start again."
            case .displayChanged: return changed
            case .credential: return key
            case .quota: return "OpenAI API credits or quota ran out. Check billing and the last result before restarting."
            case .limited: return "OpenAI is limiting requests. Check your usage and try again later."
            case .toolLimit: return limit
            case .requestTooLong: return "That request is too long to send in one piece. Shorten it or send it in parts."
            case .speakerStart: return "Tandem couldn’t play audio. Check your sound output and try again."
            case .audioStart: return "Tandem couldn’t start session audio. Reopen Tandem and try again."
            case .unavailable: return "This session is unavailable. Start a new session and try again."
            case .controls: return "Tandem is covering the target. Move the bubble and try again."
            }
        }
        #if DEBUG
        if let refusal = error as? Confinement.Refusal { return refusal.description }
        if let stop = error as? RehearsalMeter.Stop { return stop.description }
        #endif
        switch error {
        case InputFailure.monitoring:
            return "Tandem can’t detect your input. Check Input Monitoring in Privacy & Security and reopen Tandem."
        case InputFailure.tap: return disabledTap
        case PostError.noPostAccess: return control
        case InputFailure.protectedField: return "Typing is protected. Leave the password field and try again."
        case InputFailure.stale: return changed
        case InputFailure.interrupted: return takeover
        case let network as URLError where [.notConnectedToInternet, .networkConnectionLost,
                .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(network.code):
            return connection
        case is Vault.Status: return key
        case is CaptureFailure: return "Tandem couldn’t prepare the screen image. Reopen Tandem and try again."
        default: return unfinished
        }
    }
}
