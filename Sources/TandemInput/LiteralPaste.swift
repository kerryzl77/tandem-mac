import AppKit

/// A temporary local plain-text paste. Only restore our own pasteboard
/// generation. A later Copy always belongs to the user.
@MainActor final class LiteralPaste {
    private let board: NSPasteboard
    private let original: [NSPasteboardItem]
    private let version: Int

    init?(_ text: String, board: NSPasteboard) {
        let start = board.changeCount
        var items: [NSPasteboardItem] = []
        let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        guard let old = board.pasteboardItems ?? (board.types?.isEmpty == true ? [] : nil) else { return nil }
        for item in old {
            guard !item.types.contains(concealed), !item.types.contains(transient),
                  !item.types.contains(where:{ $0.rawValue.contains("filepromise") }) else { return nil }
            let saved = NSPasteboardItem()
            for type in item.types {
                // AppKit advertises a synthesized UTF-16 flavor even when
                // its converter returns nil. The original UTF-8 is lossless.
                if type.rawValue == "public.utf16-external-plain-text", item.types.contains(.string),
                   item.data(forType:type) == nil { continue }
                guard let data = item.data(forType:type), saved.setData(data,forType:type) else { return nil }
            }
            items.append(saved)
        }
        let draft = NSPasteboardItem()
        guard draft.setString(text,forType:.string), draft.setData(Data(),forType:transient),
              draft.setData(Data(),forType:concealed), board.changeCount == start else { return nil }
        self.board = board
        original = items
        let empty = board.prepareForNewContents(with:.currentHostOnly)
        guard board.writeObjects([draft]) else {
            if board.changeCount == empty && !items.isEmpty { board.writeObjects(items) }
            return nil
        }
        version = board.changeCount
    }
    var current: Bool { board.changeCount == version }
    func restore() {
        guard current else { return }
        board.prepareForNewContents(with:.currentHostOnly)
        if !original.isEmpty { board.writeObjects(original) }
    }
}
