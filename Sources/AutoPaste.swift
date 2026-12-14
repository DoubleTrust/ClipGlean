import AppKit
import Carbon.HIToolbox

@MainActor
enum PasteDestination {
    case application(NSRunningApplication)
    case needsPermission
    case copyOnly

    static func capture() -> Self {
        guard CGPreflightPostEventAccess() else { return .needsPermission }
        guard let app = NSWorkspace.shared.frontmostApplication, app != .current else {
            return .copyOnly
        }
        return .application(app)
    }

    static func requestPermission() {
        guard !CGRequestPostEventAccess() else { return }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    var canPaste: Bool {
        if case .application = self { return true }
        return false
    }

    func pasteIfStillActive() {
        // Target the original process even if focus moves between checking it and posting the shortcut.
        guard case .application(let app) = self, !app.isTerminated,
              NSWorkspace.shared.frontmostApplication == app, CGPreflightPostEventAccess(),
              let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        else { return }

        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(app.processIdentifier)
        up.postToPid(app.processIdentifier)
    }
}
