import AppKit

struct PasteboardSnapshot: Equatable {
    let items: [[String: Data]]
    init(pasteboard: NSPasteboard) throws {
        items = try (pasteboard.pasteboardItems ?? []).map { item in
            var saved: [String: Data] = [:]
            for type in item.types {
                guard let data = item.data(forType: type) else {
                    throw UtterError.message("The clipboard contains data Utter cannot preserve. Copy the transcript from Utter's menu.")
                }
                saved[type.rawValue] = data
            }
            return saved
        }
    }
    @discardableResult func restore(to pasteboard: NSPasteboard, ifUnchanged changeCount: Int) -> Bool {
        guard pasteboard.changeCount == changeCount else { return false }
        pasteboard.clearContents()
        let restored = items.map { types in
            let item = NSPasteboardItem()
            for (type, data) in types { item.setData(data, forType: .init(type)) }
            return item
        }
        if !restored.isEmpty { pasteboard.writeObjects(restored) }
        return true
    }
}

@MainActor protocol TextInserting {
    func insert(_ text: String, into app: DictationContext, onPaste: () -> Void) async throws
}

@MainActor final class TextInserter: TextInserting {
    private let pasteboard: NSPasteboard
    init(pasteboard: NSPasteboard = .general) { self.pasteboard = pasteboard }

    func insert(_ text: String, into app: DictationContext, onPaste: () -> Void) async throws {
        guard AXIsProcessTrusted() else { throw UtterError.message("Allow Accessibility access in Permissions to paste text.") }
        guard let target = NSRunningApplication(processIdentifier: app.processID), !target.isTerminated else {
            throw UtterError.message("The original app has closed. Copy the transcript from Utter's menu.")
        }
        target.activate()
        // Allow the window server to finish activation before sending the paste.
        try await Task.sleep(for: .milliseconds(200))
        try Task.checkCancellation()
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processID else {
            throw UtterError.message("Could not focus \(app.appName). Copy the transcript from Utter's menu.")
        }
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else {
            throw UtterError.message("Could not send the paste shortcut. Copy the transcript from Utter's menu.")
        }
        try await pasteAndRestore(text) {
            down.flags = .maskCommand; up.flags = .maskCommand
            down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
            onPaste()
        }
    }

    /// Kept separate from app activation so restoration can be tested without global keystrokes.
    func pasteAndRestore(_ text: String, postPaste: () -> Void) async throws {
        try Task.checkCancellation()
        let snapshot = try PasteboardSnapshot(pasteboard: pasteboard)
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            snapshot.restore(to: pasteboard, ifUnchanged: pasteboard.changeCount)
            throw UtterError.message("Could not write the transcript to the clipboard.")
        }
        let changeCount = pasteboard.changeCount
        postPaste()
        // Restoration must finish even when the pipeline is cancelled during this delay.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { continuation.resume() }
        }
        snapshot.restore(to: pasteboard, ifUnchanged: changeCount)
    }
}
