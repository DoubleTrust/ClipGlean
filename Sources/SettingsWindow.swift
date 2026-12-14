import AppKit
import ServiceManagement
import SwiftUI

@MainActor
final class LoginPreference: ObservableObject {
    @Published private(set) var status = SMAppService.mainApp.status
    @Published private(set) var message: String?

    var isRequested: Bool { status == .enabled || status == .requiresApproval }

    func refresh() {
        status = SMAppService.mainApp.status
    }

    func setEnabled(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
            message = nil
        } catch {
            message = "无法更改登录项。请确认应用位于「应用程序」中，再检查系统设置中的登录项。"
        }
        refresh()
    }
}

@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    private let shortcuts: ShortcutPreferences
    private let login = LoginPreference()
    private let window: NSPanel
    private var keyMonitor: Any?

    init(shortcuts: ShortcutPreferences, history: HistoryController, updates: AppUpdates) {
        self.shortcuts = shortcuts
        window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 490, height: 480),
            styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false
        )
        super.init()
        window.title = "\(ClipboardApplication.displayName) 设置"
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.delegate = self
        let view = SettingsView(shortcuts: shortcuts, login: login, history: history, updates: updates)
        window.contentView = NSHostingView(rootView: view.environment(\.locale, Locale(identifier: "zh-Hans")))
        window.center()
    }

    func show() {
        login.refresh()
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.window === self.window, self.shortcuts.isRecording else { return event }
                self.shortcuts.capture(event)
                return nil
            }
        }
        // Raise settings over existing panels only until the user moves focus elsewhere.
        window.level = .modalPanel
        window.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        login.refresh()
    }

    func windowDidResignKey(_ notification: Notification) {
        window.level = .normal
        shortcuts.isRecording = false
    }

    func windowWillClose(_ notification: Notification) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        shortcuts.isRecording = false
    }
}

private struct SettingsView: View {
    @ObservedObject var shortcuts: ShortcutPreferences
    @ObservedObject var login: LoginPreference
    @ObservedObject var history: HistoryController
    @ObservedObject var updates: AppUpdates

    var body: some View {
        ScrollView {
            settings
                .padding(23)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 470, minHeight: 440)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Label("浏览历史", systemImage: "keyboard").font(.headline)
                Spacer()
                Button(shortcuts.isRecording ? "请按下新快捷键…" : shortcuts.shortcut.display) {
                    shortcuts.isRecording.toggle()
                }
                .font(.system(.body, design: .monospaced))
                .help("点击后按下组合键")
                .accessibilityLabel(shortcuts.isRecording ? "录制快捷键" : "当前快捷键 \(shortcuts.shortcut.display)")
                Button("恢复默认") { shortcuts.reset() }
                    .disabled(shortcuts.shortcut == .initial && shortcuts.message == nil)
            }
            Text(shortcuts.message ?? "点击快捷键后按下新的组合键。按 Esc 取消。")
                .font(.callout)
                .foregroundStyle(shortcuts.message == nil ? Color.secondary : Color.orange)
                .fixedSize(horizontal: false, vertical: true)

            Divider()
            Toggle(isOn: Binding(
                get: { login.isRequested },
                set: { login.setEnabled($0) }
            )) {
                Label("登录时启动", systemImage: "power").font(.headline)
            }
            .toggleStyle(.switch)
            if let message = login.message {
                Text(message).font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if login.status == .requiresApproval {
                Button("在系统设置中允许登录时启动") {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }

            Divider()
            HStack {
                Label("历史保留", systemImage: "calendar").font(.headline)
                Spacer()
                Picker("历史保留", selection: Binding(
                    get: { history.retention },
                    set: { history.setRetention($0) }
                )) {
                    ForEach(HistoryRetention.allCases, id: \.self) { value in
                        Text("\(value.rawValue) 天").tag(value)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
            }
            Text("缩短保留时间会清理已超期的记录。")
                .font(.callout)
                .foregroundStyle(.secondary)

            Divider()
            Label("剪贴板访问", systemImage: "hand.raised").font(.headline)
            Text("历史保存在本机。macOS 询问粘贴板权限时，选择允许以记录后续复制。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()
            updateControls
        }
    }

    private var updateControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Label("软件更新", systemImage: "arrow.clockwise").font(.headline)
                    Text("当前版本 \(updates.currentVersion)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if updates.isBusy {
                    ProgressView().controlSize(.small)
                }
                Button(updates.actionTitle) {
                    Task { await updates.performAction() }
                }
                .disabled(updates.isBusy)
            }
            if let status = updates.statusText {
                Text(status)
                    .font(.callout)
                    .foregroundStyle(updates.errorMessage == nil ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
