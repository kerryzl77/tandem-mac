import CoreGraphics
import Foundation
@testable import TandemCore
import TandemInput

// ToolBridge reads a button's name from the clicked control itself (targetAt in tests). Older tests and the acceptance files still pass
// `sendLike: { _ in false }`. This keeps them compiling. A test that needs a card declares the act.
extension ToolBridge {
    convenience init(executor: TandemInput.Executor, layout: @escaping () -> [DisplayGeometry] = Displays.all,
                     front: @escaping () -> pid_t? = { nil }, appName: (() -> String)? = nil,
                     targetAt: ((CGPoint) -> ClickTarget?)? = nil, messageField: ((CGPoint?) -> Bool)? = nil,
                     focus: (() -> Focus)? = nil, draft: (() -> String?)? = nil,
                     sendLike: (CGPoint) -> Bool, validate: @escaping (OSEvent) throws -> Void = { _ in }) {
        precondition(!sendLike(.zero),"Name the clicked button through targetAt, or declare the act.")
        self.init(executor:executor,layout:layout,front:front,appName:appName,targetAt:targetAt,
                  messageField:messageField,focus:focus,draft:draft,validate:validate)
    }
}
