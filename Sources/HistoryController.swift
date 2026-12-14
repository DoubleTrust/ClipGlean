import AppKit
import Combine
import Foundation

enum HistoryRetention: Int, CaseIterable {
    case threeDays = 3
    case sevenDays = 7
    case fourteenDays = 14

    var duration: TimeInterval { TimeInterval(rawValue * 24 * 60 * 60) }
}

@MainActor
final class HistoryController: ObservableObject {
    @Published private(set) var entries: [HistoryEntry] = []
    @Published private(set) var message: String?
    @Published private(set) var retention: HistoryRetention

    let store: HistoryStore
    private let pasteboard: NSPasteboard
    private let defaults: UserDefaults
    private let onRecord: () -> Void
    private static let retentionKey = "HistoryRetentionDays"
    private var observedChange: Int
    private var timer: Timer?
    private var pendingRemoval: Set<UUID> = []
    private var retryRemovalAt: Date = .distantPast

    init(
        store: HistoryStore, pasteboard: NSPasteboard, defaults: UserDefaults,
        onRecord: @escaping () -> Void
    ) {
        self.store = store
        self.pasteboard = pasteboard
        self.defaults = defaults
        self.onRecord = onRecord
        observedChange = pasteboard.changeCount
        retention = HistoryRetention(rawValue: defaults.integer(forKey: Self.retentionKey)) ?? .sevenDays
    }

    func start() {
        do {
            entries = try store.load()
            prune(now: Date())
        } catch {
            message = "无法打开剪贴板历史。请检查本机存储空间和目录权限。"
        }
        let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func setRetention(_ value: HistoryRetention) {
        guard value != retention else { return }
        defaults.set(value.rawValue, forKey: Self.retentionKey)
        retention = value
        prune(now: Date())
    }

    func refresh(now: Date = Date()) {
        prune(now: now)
        if #available(macOS 15.4, *), pasteboard.accessBehavior == .alwaysDeny {
            let blocked = "macOS 已关闭此应用的剪贴板访问。请在系统设置中允许访问。"
            if message != blocked { message = blocked }
            return
        }

        let change = pasteboard.changeCount
        guard change != observedChange else { return }
        observedChange = change
        guard let content = ClipboardTransfer.read(from: pasteboard),
              pasteboard.changeCount == change else { return }

        do {
            try record(content, at: now)
        } catch {
            message = "这次复制未记录。请检查本机存储空间和目录权限。"
        }
    }

    var pasteboardChangeCount: Int { pasteboard.changeCount }

    @discardableResult
    func restore(_ id: UUID) throws -> Int {
        refresh()
        guard let entry = entries.first(where: { $0.id == id }) else {
            throw ClipboardError.unavailable
        }
        let content = try store.content(for: entry)
        do {
            // Acknowledge our own write before disk I/O so polling won't record it twice.
            defer { observedChange = pasteboard.changeCount }
            try ClipboardTransfer.write(content, to: pasteboard)
        }
        let restoredChange = observedChange
        do {
            try record(content, at: Date())
        } catch {
            throw ClipboardError.historyWriteFailed
        }
        return restoredChange
    }

    private func record(_ content: ClipboardContent, at date: Date) throws {
        let entry = try store.insert(content, at: date)
        let index = entries.firstIndex { $0.copiedAt <= date } ?? entries.endIndex
        entries.insert(entry, at: index)
        message = nil
        onRecord()
    }

    private func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-retention.duration)
        if let oldest = entries.last, oldest.copiedAt <= cutoff,
           let firstExpired = entries.firstIndex(where: { $0.copiedAt <= cutoff }) {
            pendingRemoval.formUnion(entries[firstExpired...].map(\.id))
            entries.removeSubrange(firstExpired...)
            retryRemovalAt = .distantPast
        }
        guard !pendingRemoval.isEmpty, now >= retryRemovalAt else { return }
        for id in pendingRemoval {
            do {
                try store.remove(id)
                pendingRemoval.remove(id)
            } catch {
                message = "有过期记录暂时无法删除，应用会继续重试。"
            }
        }
        retryRemovalAt = now.addingTimeInterval(30)
    }
}
