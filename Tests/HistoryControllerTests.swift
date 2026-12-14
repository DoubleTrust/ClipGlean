import AppKit

// Run with the swiftc command in README.md. Never touch the user's pasteboard or history.
@main
@MainActor
struct HistoryControllerTests {
    static func main() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = HistoryStore(directory: root)
        let board = NSPasteboard.withUniqueName()
        let suite = "ClipGlean.Tests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        var confirmations = 0
        let history = HistoryController(store: store, pasteboard: board, defaults: defaults) {
            confirmations += 1
        }
        defer {
            history.stop()
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? files.removeItem(at: root)
        }

        let text = "周末计划"
        let urls = ["一.txt", "二.txt"].map { root.appendingPathComponent($0) }
        let images = [1, 2].map { CapturedImage(type: .png, data: Data([UInt8($0)])) }
        let original = try store.insert(.text(text), at: Date().addingTimeInterval(-120))
        let group = try store.insert(.files(urls), at: Date().addingTimeInterval(-40))
        let pair = try store.insert(.images(images), at: Date().addingTimeInterval(-20))
        history.start()
        precondition(history.entries.count == 3 && confirmations == 0)

        func recopy(_ entry: HistoryEntry) throws -> HistoryEntry {
            let previous = history.entries.map(\.id)
            let count = confirmations
            let restoredChange = try history.restore(entry.id)
            history.refresh()
            history.refresh()
            precondition(history.pasteboardChangeCount == restoredChange, "Restored clipboard changed during refresh")
            let updated = history.entries.map(\.id)
            precondition(updated.count == previous.count + 1, "Expected exactly one new card")
            precondition(Array(updated.dropFirst()) == previous && !previous.contains(updated[0]))
            precondition(history.entries[0].copiedAt > entry.copiedAt)
            precondition(confirmations == count + 1)
            let stored = try store.load()
            precondition(stored.map(\.id) == updated)
            return history.entries[0]
        }

        let latest = try recopy(original)
        precondition(board.string(forType: .string) == text)
        _ = try recopy(latest)
        let newGroup = try recopy(group)
        guard case .files(let paths) = newGroup.content, paths == urls,
              case .files(let pasted) = ClipboardTransfer.read(from: board), pasted == urls else {
            fatalError("File order or paths changed")
        }
        let newPair = try recopy(pair)
        try store.remove(pair.id)
        guard case .images(let saved) = try store.content(for: newPair),
              saved.map(\.data) == images.map(\.data),
              case .images(let pasted) = ClipboardTransfer.read(from: board),
              pasted.map(\.data) == images.map(\.data) else {
            fatalError("Missing image data")
        }

        let change = board.changeCount
        do {
            try history.restore(pair.id)
            fatalError("An unreadable image should fail")
        } catch {
            precondition(confirmations == 4 && history.entries.count == 7 && board.changeCount == change)
        }

        // A pending external copy must be captured before the restore replaces it.
        let beforeExternalCopy = history.pasteboardChangeCount
        try ClipboardTransfer.write(.text("外部复制"), to: board)
        precondition(history.pasteboardChangeCount != beforeExternalCopy, "A newer copy must cancel pending paste before polling")
        try history.restore(original.id)
        history.refresh()
        guard case .text(text) = history.entries[0].content,
              case .text("外部复制") = history.entries[1].content else {
            fatalError("Lost a copy")
        }
        precondition(confirmations == 6 && history.entries.count == 9)

        // The original can expire without taking its more recent copy with it.
        history.refresh(now: Date().addingTimeInterval(history.retention.duration - 90))
        precondition(!history.entries.contains { $0.id == original.id })
        precondition(history.entries.contains { $0.id == latest.id })

        // Replace the temporary folder with a file to simulate a failed disk write.
        try files.removeItem(at: root)
        try Data().write(to: root)
        do {
            try history.restore(latest.id)
            fatalError("A failed save should be reported")
        } catch ClipboardError.historyWriteFailed {
            precondition(board.string(forType: .string) == text)
            history.refresh()
            precondition(confirmations == 6 && history.entries.count == 8 && history.message == nil)
        }
        print("HistoryControllerTests passed")
    }
}
