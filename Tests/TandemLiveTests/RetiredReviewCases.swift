import ApplicationServices
@testable import TandemCore

// Nothing in the product has these any more. They only let tests that still name them compile.
// A refusal gets a value those tests will not see, and a hook does nothing. Delete each with its last use.
extension ToolBridge.Review.Change {
    static var stoppedBefore: Self { .countdown }
}
extension ToolBridge {
    struct RetiredWindow { var bounds: CGRect?, number: Int?, element: AXUIElement? }
    var windowAt: (CGPoint?) -> RetiredWindow { get { { _ in .init() } } set {} }
    var pressesPlainButton: (CGPoint?, Bool) -> Bool { get { { _,_ in false } } set {} }
    var writesMessages: (CGPoint?) -> Bool { get { { _ in false } } set {} }
    var readSites: (CGPoint?) -> Set<Int>? { get { { _ in nil } } set {} }
    var readText: (DesktopSafety.EditorIdentity?) -> String? { get { { _ in nil } } set {} }
}
