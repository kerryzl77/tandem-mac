import AppKit
import Testing
@testable import TandemInput

@Test @MainActor func literalParagraphsPreserveClipboardAndNewCopies() throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let owner = NSPasteboardItem()
    owner.setString("previous",forType:.string)
    owner.setData(Data([1,2,3]),forType:.rtf)
    #expect(board.writeObjects([owner]))
    let text = String(repeating:"a",count:1391) + "\n\n" + String(repeating:"东",count:779)
    let paste = try #require(LiteralPaste(text,board:board))
    #expect(board.string(forType:.string) == text)
    #expect(LiteralPaste("nested",board:board) == nil)
    paste.restore()
    #expect(board.string(forType:.string) == "previous")
    #expect(board.data(forType:.rtf) == Data([1,2,3]))
    let next = try #require(LiteralPaste(text,board:board))
    board.clearContents()
    board.setString("user copy",forType:.string)
    #expect(!next.current)
    next.restore()
    #expect(board.string(forType:.string) == "user copy")
}
