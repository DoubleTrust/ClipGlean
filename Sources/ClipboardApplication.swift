import AppKit

@main
@MainActor
final class ClipboardApplication: NSObject, NSApplicationDelegate {
    static let displayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "ClipGlean"

    private var statusItem: NSStatusItem?
    private var history: HistoryController?
    private var shelf: ShelfWindow?
    private var settings: SettingsWindow?
    private var shortcut: GlobalShortcut?
    private var updates: AppUpdates?
    private var sound: NSSound?

    static func main() {
        let app = NSApplication.shared
        let delegate = ClipboardApplication()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.mainMenu = makeMainMenu()
        withExtendedLifetime(delegate) { app.run() }
    }

    static func makeMainMenu() -> NSMenu {
        let menu = NSMenu()
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        menu.addItem(withTitle: "编辑", action: nil, keyEquivalent: "").submenu = edit
        return menu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        configureMenu()
        do {
            let history = HistoryController(store: try .local(), pasteboard: .general, defaults: .standard) { [weak self] in
                self?.playConfirmation()
            }
            self.history = history
            shelf = ShelfWindow(history: history) { [weak self] in self?.showSettings() }
            let shortcut = GlobalShortcut { [weak self] in self?.shelf?.toggle() }
            self.shortcut = shortcut
            let updates = AppUpdates { [weak self] app in
                guard let self else { throw AppUpdateError.launchFailed }
                try await self.openUpdatedApp(at: app)
            }
            self.updates = updates
            settings = SettingsWindow(
                shortcuts: ShortcutPreferences(defaults: .standard, registration: shortcut),
                history: history, updates: updates
            )

            if let url = Bundle.main.url(forResource: "Recorded", withExtension: "wav") {
                sound = NSSound(contentsOf: url, byReference: true)
            }
            history.start()
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法启动 \(Self.displayName)"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        shelf?.hide()
        history?.stop()
        shortcut?.stop()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        updates?.isInstalling == true ? .terminateCancel : .terminateNow
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        shelf?.show()
        return false
    }

    private func configureMenu() {
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.autosaveName = "ClipboardHistory.MenuBar"
        status.isVisible = true
        status.button?.image = NSImage(named: "MenuBarIcon")
        status.button?.imagePosition = .imageOnly
        status.button?.toolTip = Self.displayName
        status.button?.setAccessibilityLabel(Self.displayName)

        let menu = NSMenu()
        menu.addItem(menuItem("显示历史", action: #selector(showHistory)))
        menu.addItem(menuItem("设置…", action: #selector(showSettings)))
        menu.addItem(.separator())
        menu.addItem(menuItem("退出 \(Self.displayName)", action: #selector(quit)))
        status.menu = menu
        statusItem = status
    }

    private func menuItem(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func showHistory() { shelf?.show() }
    @objc private func showSettings() {
        shelf?.hide()
        settings?.show()
    }
    @objc private func quit() { NSApp.terminate(nil) }

    private func openUpdatedApp(at app: URL) async throws {
        let previousShortcut = shortcut?.activeShortcut
        shelf?.hide()
        history?.stop()
        shortcut?.stop()

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        do {
            _ = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
        } catch {
            if let previousShortcut { try? shortcut?.register(previousShortcut) }
            history?.start()
            throw error
        }
    }

    private func playConfirmation() {
        if sound?.isPlaying == true { sound?.stop() }
        sound?.play()
    }
}
