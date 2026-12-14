import AppKit
import Carbon.HIToolbox
import Combine
import ImageIO
import SwiftUI

private enum ShelfLayout {
    static let panelHeight: CGFloat = 320
    static let cardHeight: CGFloat = 196
    static let cardVerticalInset: CGFloat = 4
    static let cardSpacing: CGFloat = 12
    static let edgeInset: CGFloat = 20
    static let scrollSpace = "shelf-cards"

    static func cardWidth(in viewport: CGFloat) -> CGFloat {
        let count = max(1, ((viewport + cardSpacing) / (250 + cardSpacing)).rounded())
        return (viewport + cardSpacing) / count - cardSpacing
    }
}

private struct CardScrollMetrics: Equatable, Sendable {
    var contentWidth: CGFloat = 0
    var offset: CGFloat = 0
}

@MainActor
private final class ShelfSelection: ObservableObject {
    @Published private(set) var query = ""
    @Published private(set) var visibleEntries: [HistoryEntry] = []
    @Published var id: UUID?
    @Published var message: String?
    @Published var isConfirming = false

    var index: Int? { visibleEntries.firstIndex { $0.id == id } }

    func search(_ query: String, in entries: [HistoryEntry]) {
        self.query = query
        message = nil
        updateEntries(entries, selectFirst: true)
    }

    func updateEntries(_ entries: [HistoryEntry], selectFirst: Bool = false) {
        // Keep the chosen card under the pointer while the new record is inserted at the front.
        guard !isConfirming else { return }
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        visibleEntries = terms.isEmpty ? entries : entries.filter { $0.matches(searchTerms: terms) }
        if selectFirst || !visibleEntries.contains(where: { $0.id == id }) {
            id = visibleEntries.first?.id
        }
    }

    func move(by step: Int) {
        guard let index, visibleEntries.indices.contains(index + step) else { return }
        id = visibleEntries[index + step].id
        message = nil
    }
}

private final class ShelfPanel: NSPanel {
    var acceptsFocus = true
    override var canBecomeKey: Bool { acceptsFocus }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
final class ShelfWindow: NSObject, NSWindowDelegate {
    private let history: HistoryController
    private let selection = ShelfSelection()
    private let panel: ShelfPanel
    private var keyMonitor: Any?
    private var historyChanges: AnyCancellable?
    private var dismissTask: Task<Void, Never>?
    private var pasteDestination: PasteDestination = .copyOnly
    private let showSettings: () -> Void

    init(history: HistoryController, showSettings: @escaping () -> Void) {
        self.history = history
        self.showSettings = showSettings
        panel = ShelfPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: true
        )
        super.init()
        panel.delegate = self
        panel.title = ClipboardApplication.displayName
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
    }

    func toggle() {
        if panel.isVisible && !selection.isConfirming { hide() } else { show() }
    }

    func show() {
        if selection.isConfirming { hide() }
        pasteDestination = .capture()
        history.refresh()
        selection.search("", in: history.entries)
        let location = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(location) }) ?? NSScreen.main else {
            return
        }
        let safe = screen.visibleFrame
        let sideInset: CGFloat = 14
        let destination = NSRect(
            x: safe.minX + sideInset, y: safe.minY + 14,
            width: safe.width - 2 * sideInset, height: ShelfLayout.panelHeight
        )

        let view = ShelfView(
            history: history, selection: selection, destination: pasteDestination,
            choose: { [weak self] id in self?.choose(id) },
            close: { [weak self] in self?.hide() },
            settings: { [weak self] in
                self?.hide()
                self?.showSettings()
            }
        )
        panel.contentView = NSHostingView(rootView: view.environment(\.locale, Locale(identifier: "zh-Hans")))
        panel.setFrame(destination.offsetBy(dx: 0, dy: -44), display: false)
        historyChanges = history.$entries.dropFirst().sink { [weak self] entries in
            self?.selection.updateEntries(entries)
        }

        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = reduceMotion ? 1 : 0
        panel.makeKeyAndOrderFront(nil)
        if reduceMotion {
            panel.setFrame(destination, display: true)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                panel.animator().setFrame(destination, display: true)
                panel.animator().alphaValue = 1
            }
        }
    }

    func hide() {
        dismissTask?.cancel()
        dismissTask = nil
        pasteDestination = .copyOnly
        historyChanges = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        panel.orderOut(nil)
        panel.contentView = nil
        panel.acceptsFocus = true
        selection.isConfirming = false
        selection.search("", in: [])
    }

    func windowDidResignKey(_ notification: Notification) {
        if panel.isVisible && !selection.isConfirming { hide() }
    }

    private func choose(_ id: UUID) {
        guard !selection.isConfirming else { return }
        selection.isConfirming = true
        selection.id = id
        selection.message = nil
        let change: Int
        do {
            change = try history.restore(id)
        } catch {
            selection.isConfirming = false
            selection.updateEntries(history.entries)
            selection.message = error.localizedDescription
            return
        }

        // Give keyboard focus back while the selection feedback is visible.
        panel.acceptsFocus = false
        NSApp.deactivate()
        dismissTask = Task { [weak self, pasteDestination] in
            try? await Task.sleep(for: .milliseconds(pasteDestination.canPaste ? 120 : 260))
            guard !Task.isCancelled, let self else { return }
            self.hide()
            guard self.history.pasteboardChangeCount == change else { return }
            pasteDestination.pasteIfStillActive()
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard panel.isVisible, event.window === panel || panel.isKeyWindow else { return event }
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
            return event
        }
        let editor = panel.firstResponder as? NSTextView
        guard editor?.hasMarkedText() != true else { return event }

        let key = Int(event.keyCode)
        switch key {
        case kVK_Escape:
            hide()
        case kVK_LeftArrow, kVK_RightArrow:
            if editor?.isFieldEditor == true, !selection.query.isEmpty { return event }
            selection.move(by: key == kVK_LeftArrow ? -1 : 1)
        case kVK_UpArrow:
            selection.move(by: -1)
        case kVK_DownArrow:
            selection.move(by: 1)
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if let id = selection.id, !event.isARepeat { choose(id) }
        default:
            return event
        }
        return nil
    }
}

private struct ShelfView: View {
    @ObservedObject var history: HistoryController
    @ObservedObject var selection: ShelfSelection
    let destination: PasteDestination
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var searchFocused: Bool
    @State private var scrollMetrics = CardScrollMetrics()
    @State private var indicatorVisible = false
    @State private var hideIndicatorTask: Task<Void, Never>?
    let choose: (UUID) -> Void
    let close: () -> Void
    let settings: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            header
            if selection.visibleEntries.isEmpty {
                emptyState
            } else {
                cardList
            }
            footer
        }
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .allowsHitTesting(!selection.isConfirming)
        .task { searchFocused = true }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image("MenuBarIcon")
                .resizable()
                .scaledToFit()
                .frame(width: 22, height: 22)
                .foregroundStyle(Color("IconBlue"))
                .accessibilityHidden(true)
            Text(ClipboardApplication.displayName)
                .font(.system(size: 18, weight: .semibold))
                .fixedSize()
            ViewThatFits(in: .horizontal) {
                Text(selection.query.isEmpty
                     ? "最近 \(history.retention.rawValue) 天"
                     : "\(selection.visibleEntries.count) 条匹配记录")
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Color.clear.frame(width: 0)
            }
            Spacer(minLength: 0)
            searchField
            toolbarButton("设置", icon: "gearshape", action: settings)
            toolbarButton("关闭", icon: "xmark", action: close)
        }
        .padding(.horizontal, ShelfLayout.edgeInset)
        .frame(height: 32)
    }

    private var emptyState: some View {
        let empty = history.entries.isEmpty
        return VStack(spacing: 8) {
            Image(systemName: empty ? "doc.on.clipboard" : "magnifyingglass")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)
                .accessibilityHidden(true)
            Text(empty ? "暂无复制记录" : "没有匹配的记录").font(.headline)
            Text(empty ? (history.message ?? "复制文字、图片或文件后，会在这里看到记录。") : "试试其他关键词，或清除搜索查看全部记录。")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, ShelfLayout.edgeInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 16) {
            if let message = selection.message ?? (history.entries.isEmpty ? nil : history.message) {
                Label(message, systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .help(message)
            } else if !selection.visibleEntries.isEmpty {
                let arrows = searchFocused && !selection.query.isEmpty ? "↑ ↓" : "← →"
                let action = destination.canPaste ? "粘贴到原应用" : "复制"
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) {
                        shortcutHint(arrows, "浏览")
                        shortcutHint("↩", action)
                        shortcutHint("Esc", "关闭")
                    }
                    shortcutHint("↩", action)
                }
            }
            if case .needsPermission = destination {
                Button("开启自动粘贴…") {
                    close()
                    PasteDestination.requestPermission()
                }
                .buttonStyle(.link)
                .help("在系统设置的「辅助功能」中允许来贴发送粘贴快捷键")
            }
            Spacer(minLength: 0)
            if let index = selection.index {
                HStack(spacing: 6) {
                    toolbarButton("上一条", icon: "chevron.left") { selection.move(by: -1) }
                        .disabled(index == 0)
                    Text("\(index + 1) / \(selection.visibleEntries.count)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    toolbarButton("下一条", icon: "chevron.right") { selection.move(by: 1) }
                        .disabled(index == selection.visibleEntries.count - 1)
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, ShelfLayout.edgeInset)
        .frame(height: 26)
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("搜索文字、文件名或路径", text: Binding(
                get: { selection.query },
                set: { selection.search($0, in: history.entries) }
            ))
            .textFieldStyle(.plain)
            .focused($searchFocused)
            .accessibilityLabel("搜索复制历史")

            if !selection.query.isEmpty {
                Button {
                    selection.search("", in: history.entries)
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
                .help("清除搜索")
            }
        }
        .padding(.horizontal, 11)
        .frame(minWidth: 80, maxWidth: 340)
        .frame(height: 32)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.8), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    searchFocused && !selection.isConfirming ? Color("IconBlue").opacity(0.75) : Color.primary.opacity(0.12),
                    lineWidth: 1
                )
                .allowsHitTesting(false)
        }
    }

    private var cardList: some View {
        GeometryReader { viewport in
            VStack(spacing: 4) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: ShelfLayout.cardSpacing) {
                            ForEach(selection.visibleEntries) { entry in
                                HistoryCard(
                                    entry: entry,
                                    imageURL: history.store.previewURL(for: entry),
                                    isSelected: selection.id == entry.id,
                                    isConfirmed: selection.isConfirming && selection.id == entry.id,
                                    canPaste: destination.canPaste,
                                    action: { choose(entry.id) }
                                )
                                .frame(width: ShelfLayout.cardWidth(in: viewport.size.width))
                                .id(entry.id)
                            }
                        }
                        .padding(.vertical, ShelfLayout.cardVerticalInset)
                        .onGeometryChange(for: CardScrollMetrics.self) { geometry in
                            CardScrollMetrics(
                                contentWidth: geometry.size.width,
                                offset: -geometry.frame(in: .named(ShelfLayout.scrollSpace)).minX
                            )
                        } action: { metrics in
                            updateScrollMetrics(metrics, viewportWidth: viewport.size.width)
                        }
                    }
                    .coordinateSpace(name: ShelfLayout.scrollSpace)
                    .scrollIndicators(.never, axes: .horizontal)
                    .onReceive(selection.$id.removeDuplicates().dropFirst()) { id in
                        guard let id, !selection.isConfirming else { return }
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.17)) { proxy.scrollTo(id) }
                    }
                    .id(selection.query)
                }
                .frame(height: ShelfLayout.cardHeight + 2 * ShelfLayout.cardVerticalInset)

                scrollIndicator(viewportWidth: viewport.size.width)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, ShelfLayout.edgeInset)
        .onDisappear { hideIndicatorTask?.cancel() }
    }

    private func scrollIndicator(viewportWidth: CGFloat) -> some View {
        GeometryReader { track in
            let overflow = scrollMetrics.contentWidth - viewportWidth
            if overflow > 0.5 {
                let proportionalWidth = track.size.width * viewportWidth / scrollMetrics.contentWidth
                let thumbWidth = min(track.size.width, max(28, proportionalWidth))
                let progress = min(max(scrollMetrics.offset / overflow, 0), 1)
                Capsule()
                    .fill(Color.secondary.opacity(0.45))
                    .frame(width: thumbWidth, height: 4)
                    .offset(x: (track.size.width - thumbWidth) * progress, y: 2)
            }
        }
        .frame(height: 8)
        .opacity(indicatorVisible ? 1 : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: indicatorVisible)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func updateScrollMetrics(_ metrics: CardScrollMetrics, viewportWidth: CGFloat) {
        let previous = scrollMetrics
        scrollMetrics = metrics
        let overflow = metrics.contentWidth - viewportWidth
        guard overflow > 0.5 else {
            hideIndicatorTask?.cancel()
            indicatorVisible = false
            return
        }
        // Changes to the history's width alone do not count as scrolling.
        guard abs(previous.contentWidth - metrics.contentWidth) < 0.5 else { return }
        let oldOffset = min(max(previous.offset, 0), overflow)
        let newOffset = min(max(metrics.offset, 0), overflow)
        guard abs(oldOffset - newOffset) > 0.05 else { return }

        indicatorVisible = true
        hideIndicatorTask?.cancel()
        hideIndicatorTask = Task {
            try? await Task.sleep(for: .milliseconds(550))
            guard !Task.isCancelled else { return }
            indicatorVisible = false
        }
    }

    private func toolbarButton(_ label: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 13, weight: .medium))
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
        .help(label)
    }

    private func shortcutHint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            Text(key).font(.system(.caption, design: .monospaced).weight(.medium))
                .padding(.horizontal, 6)
                .frame(minWidth: 23, minHeight: 19)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
            Text(label).foregroundStyle(.secondary)
        }
    }
}

private struct HistoryCard: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var hovering = false

    let entry: HistoryEntry
    let imageURL: URL
    let isSelected: Bool
    let isConfirmed: Bool
    let canPaste: Bool
    let action: () -> Void

    private var kind: (name: String, symbol: String, color: Color) {
        switch entry.content {
        case .text:
            return ("文字", "text.alignleft", Color("IconBlue"))
        case .images(let types):
            return (types.count == 1 ? "图片" : "\(types.count) 张图片", "photo", .teal)
        case .files(let urls):
            return (urls.count == 1 ? "文件" : "\(urls.count) 个文件", "folder.fill", .orange)
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14)
        let accent = Color("IconBlue")
        Button(action: action) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: kind.symbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(kind.color)
                        .frame(width: 26, height: 26)
                        .background(kind.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                        .accessibilityHidden(true)
                    Text(kind.name)
                        .font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 4)
                    if isConfirmed {
                        Label(canPaste ? "正在粘贴" : "已复制", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(accent)
                    } else if hovering {
                        Label(canPaste ? "粘贴" : "复制", systemImage: canPaste ? "doc.on.clipboard" : "doc.on.doc")
                            .font(.callout)
                            .foregroundStyle(accent)
                    } else {
                        timestamp
                    }
                }
                .lineLimit(1)
                .help(entry.copiedAt.formatted(date: .abbreviated, time: .standard))
                preview
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(14)
            .frame(maxWidth: .infinity)
            .frame(height: ShelfLayout.cardHeight)
            .background(accent.opacity(isConfirmed ? 0.16 : isSelected ? 0.06 : 0))
            .background(Color(nsColor: .controlBackgroundColor).opacity(reduceTransparency ? 1 : 0.64))
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    isSelected ? accent : Color.primary.opacity(hovering ? 0.26 : 0.10),
                    lineWidth: isSelected ? 2 : 1
                )
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(canPaste ? "粘贴到原应用" : "复制到剪贴板")
    }

    private var timestamp: some View {
        TimelineView(.everyMinute) { context in
            if context.date.timeIntervalSince(entry.copiedAt) < 60 {
                Text("刚刚")
            } else {
                Text(entry.copiedAt.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)
                    .locale(Locale(identifier: "zh-Hans"))))
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var preview: some View {
        switch entry.content {
        case .text(let text):
            Text(verbatim: String(text.prefix(900)))
                .font(.system(size: 14))
                .lineSpacing(2)
                .lineLimit(7)
        case .images:
            ImagePreview(url: imageURL)
        case .files(let urls):
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 9) {
                    ForEach(urls.indices, id: \.self) { index in
                        let url = urls[index]
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent)
                                .font(.system(size: 13, weight: .semibold))
                            Text(verbatim: url.deletingLastPathComponent().path)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .help(url.path)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct ImagePreview: View {
    let url: URL
    @State private var thumbnail: CGImage?
    @State private var unavailable = false

    var body: some View {
        Group {
            if let thumbnail {
                Image(decorative: thumbnail, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .accessibilityLabel("复制的图片")
            } else if unavailable {
                Label("无法生成预览", systemImage: "photo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("正在加载图片")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 6))
        .task(id: url) {
            let image = await Task.detached(priority: .utility) { Self.readThumbnail(url) }.value
            if !Task.isCancelled {
                thumbnail = image
                unavailable = image == nil
            }
        }
    }

    private nonisolated static func readThumbnail(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 480
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
