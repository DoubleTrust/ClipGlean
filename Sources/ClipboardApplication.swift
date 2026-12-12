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
    private var sound: NSSound?

    static func main() {
        let app = NSApplication.shared
        let delegate = ClipboardApplication()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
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
            settings = SettingsWindow(
                shortcuts: ShortcutPreferences(defaults: .standard, registration: shortcut), history: history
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

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        shelf?.show()
        return false
    }

    private func configureMenu() {
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.autosaveName = "ClipboardHistory.MenuBar"
        status.isVisible = true
        status.button?.image = Self.makeMenuBarIcon()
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

    private static func makeMenuBarIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.set()
            let board = NSBezierPath(roundedRect: NSRect(x: 3.5, y: 2, width: 11, height: 12),
                                     xRadius: 2, yRadius: 2)
            board.lineWidth = 1.5
            board.stroke()
            let clip = NSBezierPath(roundedRect: NSRect(x: 6, y: 12.5, width: 6, height: 3.5),
                                    xRadius: 1, yRadius: 1)
            clip.fill()

            let lines = NSBezierPath()
            lines.lineWidth = 1.25
            lines.lineCapStyle = .round
            lines.move(to: NSPoint(x: 6.5, y: 9))
            lines.line(to: NSPoint(x: 11.5, y: 9))
            lines.move(to: NSPoint(x: 6.5, y: 6))
            lines.line(to: NSPoint(x: 10, y: 6))
            lines.stroke()
            return true
        }
        image.isTemplate = true
        return image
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

    private func playConfirmation() {
        if sound?.isPlaying == true { sound?.stop() }
        sound?.play()
    }
}
