import Foundation

/// The measured limit includes images sent as user messages and the
/// current tool frame. Older tool frames are replaced rather than accumulated.
/// Reserve headroom for framing and recover from remote rejection as well.
package struct BackendHistory {
    package struct Rollover: Error {}
    package private(set) var items = 0
    package private(set) var bytes = 0
    package private(set) var imageBytes = 0
    private var toolFrameBytes = 0
    private var estimate: Int { bytes + imageBytes + toolFrameBytes }
    package var due: Bool { items >= 96 || estimate >= 3 * 1024 * 1024 }
    package var urgent: Bool { items >= 112 || estimate >= 7 * 512 * 1024 }

    package mutating func record(_ event: Object) {
        guard event["type"] as? String == "response.item.create",
              let item = event["item"] as? Object else { return }
        items += 1
        toolFrameBytes = 0
        // Account for both plain function outputs and multipart screenshot results.
        for key in ["content", "output"] {
            if let text = item[key] as? String { bytes += text.utf8.count }
            if let parts = item[key] as? [Object] {
                for part in parts {
                    if let url = part["image_url"] as? String {
                        if item["role"] as? String == "user" { imageBytes += url.utf8.count }
                        else if key == "output" { toolFrameBytes += url.utf8.count }
                    }
                    bytes += (part["text"] as? String)?.utf8.count ?? 0
                }
            }
        }
    }

    package static func exhausted(_ error: Error) -> Bool {
        guard let error = error as? Failure else { return false }
        return error.description.hasPrefix("Backend response input history is limited to ")
    }
}
