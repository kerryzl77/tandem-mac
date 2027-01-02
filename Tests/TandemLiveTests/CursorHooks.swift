@testable import TandemCore

#if DEBUG
// The hooks that differ between revisions. A comparison against an earlier one replaces only this file.
@MainActor enum CursorHooks {
    static func install(_ bridge:ToolBridge, refused:@escaping (String) -> Void) {
        bridge.onRefusedCheck = { refused($0.rawValue + " " + $1) }
    }
    static func show(_ frame:FrameRecord, _ bridge:ToolBridge) { bridge.record(frame) }
}
#endif
