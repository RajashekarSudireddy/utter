import AppKit
import Testing
@testable import Utter

@MainActor struct PasteboardTests {
    @Test func restoresAllItemsAndTypes() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let first = NSPasteboardItem()
        first.setString("original", forType: .string)
        first.setData(Data([1, 2, 3]), forType: .init("com.utter.test.binary"))
        let second = NSPasteboardItem()
        second.setString("second", forType: .string)
        pasteboard.writeObjects([first, second])
        let snapshot = try PasteboardSnapshot(pasteboard: pasteboard)
        pasteboard.clearContents()
        pasteboard.setString("dictation", forType: .string)
        #expect(snapshot.restore(to: pasteboard, ifUnchanged: pasteboard.changeCount))
        #expect(try PasteboardSnapshot(pasteboard: pasteboard) == snapshot)
        #expect(pasteboard.pasteboardItems?.count == 2)
    }
    @Test func doesNotOverwriteANewCopy() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let snapshot = try PasteboardSnapshot(pasteboard: pasteboard)
        pasteboard.setString("dictation", forType: .string)
        let count = pasteboard.changeCount
        pasteboard.clearContents()
        pasteboard.setString("new user copy", forType: .string)
        #expect(!snapshot.restore(to: pasteboard, ifUnchanged: count))
        #expect(pasteboard.string(forType: .string) == "new user copy")
    }
    @Test func restoresEmptyClipboard() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        let snapshot = try PasteboardSnapshot(pasteboard: pasteboard)
        pasteboard.setString("dictation", forType: .string)
        #expect(snapshot.restore(to: pasteboard, ifUnchanged: pasteboard.changeCount))
        #expect(pasteboard.string(forType: .string) == nil)
    }
}
