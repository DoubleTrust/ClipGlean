import AppKit
import Carbon.HIToolbox
import Combine
import ImageIO
import SwiftUI

private enum ShelfLayout {
    static let panelHeight: CGFloat = 326
    static let cardHeight: CGFloat = 198
    static let cardVerticalInset: CGFloat = 3
    static let cardHorizontalInset: CGFloat = 2
    static let edgeInset: CGFloat = 20
    static let scrollSpace = "shelf-cards"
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

    func search(_ query: String, in entries: [HistoryEntry]) {
        self.query = query
        message = nil
        updateEntries(entries, selectFirst: true)
    }

    func updateEntries(_ entries: [HistoryEntry], selectFirst: Bool = false) {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        visibleEntries = terms.isEmpty ? entries : entries.filter { $0.matches(searchTerms: terms) }
        if selectFirst || !visibleEntries.contains(where: { $0.id == id }) {
            id = visibleEntries.first?.id
        }
    }
}

private final class ShelfPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
final class ShelfWindow: NSObject, NSWindowDelegate {
    private let history: HistoryController
    private let selection = ShelfSelection()
    private let panel: NSPanel
    private var keyMonitor: Any?
    private var historyChanges: AnyCancellable?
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
        if panel.isVisible { hide() } else { show() }
    }

    func show() {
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
            history: history, selection: selection,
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
        historyChanges = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        panel.orderOut(nil)
        panel.contentView = nil
        selection.search("", in: [])
    }

    func windowDidResignKey(_ notification: Notification) {
        if panel.isVisible { hide() }
    }

    private func choose(_ id: UUID) {
        do {
            try history.restore(id)
            hide()
        } catch {
            selection.message = error.localizedDescription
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
            move(by: key == kVK_LeftArrow ? -1 : 1)
        case kVK_UpArrow:
            move(by: -1)
        case kVK_DownArrow:
            move(by: 1)
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if let id = selection.id, !event.isARepeat { choose(id) }
        default:
            return event
        }
        return nil
    }

    private func move(by step: Int) {
        let entries = selection.visibleEntries
        guard !entries.isEmpty else { return }
        let current = entries.firstIndex { $0.id == selection.id } ?? (step > 0 ? -1 : 0)
        let index = min(max(current + step, 0), entries.count - 1)
        selection.id = entries[index].id
        selection.message = nil
    }
}

private struct ShelfView: View {
    @ObservedObject var history: HistoryController
    @ObservedObject var selection: ShelfSelection
    @FocusState private var searchFocused: Bool
    @State private var scrollMetrics = CardScrollMetrics()
    @State private var indicatorVisible = false
    @State private var hideIndicatorTask: Task<Void, Never>?
    let choose: (UUID) -> Void
    let close: () -> Void
    let settings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image("MenuBarIcon")
                    .foregroundStyle(Color("IconBlue"))
                    .accessibilityHidden(true)
                Text(ClipboardApplication.displayName).font(.system(size: 18, weight: .semibold))
                Text("最近 \(history.retention.rawValue) 天").font(.callout).foregroundStyle(.secondary)
                Spacer()
                searchField
                toolbarButton("设置", icon: "gearshape", action: settings)
                toolbarButton("关闭", icon: "xmark", action: close)
            }
            .padding(.horizontal, ShelfLayout.edgeInset)
            .frame(height: 32)

            if selection.visibleEntries.isEmpty {
                VStack(spacing: 8) {
                    if history.entries.isEmpty {
                        Text("暂无复制记录").font(.headline)
                        Text(history.message ?? "复制文字、图片或文件后，会在这里看到记录。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("没有匹配的记录").font(.headline)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                cardList
                    .frame(maxHeight: .infinity)
            }

            HStack(spacing: 14) {
                if let message = selection.message ?? (history.entries.isEmpty ? nil : history.message) {
                    Label(message, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                } else if !selection.visibleEntries.isEmpty {
                    shortcutHint(searchFocused && !selection.query.isEmpty ? "↑ ↓" : "← →", "浏览")
                    shortcutHint("↩", "选用")
                    shortcutHint("⌘V", "在原应用粘贴")
                }
                Spacer()
                shortcutHint("Esc", "关闭")
            }
            .font(.caption)
            .padding(.horizontal, ShelfLayout.edgeInset)
            .frame(height: 24)
        }
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 21))
        .overlay {
            RoundedRectangle(cornerRadius: 21)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 21))
        .task { searchFocused = true }
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("搜索复制历史", text: Binding(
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
        .padding(.horizontal, 9)
        .frame(minWidth: 114, maxWidth: 330)
        .frame(height: 28)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(
                    searchFocused ? Color("IconBlue") : Color.primary.opacity(0.12),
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
                        LazyHStack(spacing: 8) {
                            ForEach(selection.visibleEntries) { entry in
                                HistoryCard(
                                    entry: entry,
                                    imageURL: history.store.previewURL(for: entry),
                                    isSelected: selection.id == entry.id,
                                    action: { choose(entry.id) }
                                )
                                .padding(.horizontal, ShelfLayout.cardHorizontalInset)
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
                        guard let id else { return }
                        withAnimation(.easeOut(duration: 0.17)) { proxy.scrollTo(id) }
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
        .animation(.easeOut(duration: 0.15), value: indicatorVisible)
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
                .frame(width: 29, height: 28)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }

    private func shortcutHint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            Text(key).font(.system(.caption, design: .monospaced).weight(.medium))
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 4))
            Text(label).foregroundStyle(.secondary)
        }
    }
}

private struct HistoryCard: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let entry: HistoryEntry
    let imageURL: URL
    let isSelected: Bool
    let action: () -> Void

    private var kind: (name: String, symbol: String) {
        switch entry.content {
        case .text: return ("文字", "text.alignleft")
        case .images(let types): return (types.count == 1 ? "图片" : "\(types.count) 张图片", "photo")
        case .files(let urls): return (urls.count == 1 ? "文件" : "\(urls.count) 个文件", "doc")
        }
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(kind.name, systemImage: kind.symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isSelected ? Color("IconBlue") : Color.primary)
                    Spacer(minLength: 5)
                    Text(entry.copiedAt, style: .relative)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Divider()
                preview
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(13)
            .frame(width: 248, height: ShelfLayout.cardHeight)
            .background(
                Color(nsColor: .controlBackgroundColor).opacity(reduceTransparency ? 1 : 0.55),
                in: RoundedRectangle(cornerRadius: 12)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(isSelected ? Color("IconBlue") : Color.primary.opacity(0.11),
                                  lineWidth: isSelected ? 2 : 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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
                    if let only = urls.first, urls.count == 1 {
                        Text(verbatim: only.lastPathComponent.isEmpty ? only.path : only.lastPathComponent)
                            .font(.system(size: 13, weight: .semibold))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(urls.indices, id: \.self) { index in
                        Text(verbatim: urls[index].path)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(urls[index].path)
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
