import AppKit
import Carbon.HIToolbox
import Combine

struct Shortcut: Codable, Equatable {
    let keyCode: UInt32
    let modifiers: UInt32
    let keyLabel: String

    static let initial = Shortcut(
        keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(cmdKey | shiftKey), keyLabel: "V"
    )

    var display: String {
        var parts = ""
        if modifiers & UInt32(controlKey) != 0 { parts += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { parts += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { parts += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { parts += "⌘" }
        return parts + keyLabel
    }

    func matches(_ other: Shortcut) -> Bool {
        keyCode == other.keyCode && modifiers == other.modifiers
    }

    init(keyCode: UInt32, modifiers: UInt32, keyLabel: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.keyLabel = keyLabel
    }

    init(event: NSEvent) throws {
        var modifiers: UInt32 = 0
        if event.modifierFlags.contains(.command) { modifiers |= UInt32(cmdKey) }
        if event.modifierFlags.contains(.control) { modifiers |= UInt32(controlKey) }
        if event.modifierFlags.contains(.option) { modifiers |= UInt32(optionKey) }
        if event.modifierFlags.contains(.shift) { modifiers |= UInt32(shiftKey) }

        let keyCode = UInt32(event.keyCode)
        let functionKeys = [
            kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
            kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
        ]
        let keys: [Int: String] = [
            kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
            kVK_Space: "空格", kVK_LeftArrow: "←", kVK_RightArrow: "→",
            kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘",
            kVK_PageUp: "⇞", kVK_PageDown: "⇟"
        ]
        let functionIndex = functionKeys.firstIndex(of: Int(keyCode))
        let label = functionIndex.map { "F\($0 + 1)" }
            ?? keys[Int(keyCode)] ?? event.charactersIgnoringModifiers?.uppercased() ?? ""
        if modifiers == UInt32(cmdKey), keyCode == UInt32(kVK_ANSI_C) || keyCode == UInt32(kVK_ANSI_V) {
            throw ShortcutError.reserved
        }
        let hasModifier = modifiers & UInt32(cmdKey | controlKey | optionKey) != 0
        guard !label.isEmpty, hasModifier || functionIndex != nil else {
            throw ShortcutError.needsModifier
        }
        self.init(keyCode: keyCode, modifiers: modifiers, keyLabel: label)
    }
}

enum ShortcutError: LocalizedError {
    case needsModifier
    case reserved
    case unavailable

    var errorDescription: String? {
        switch self {
        case .needsModifier: return "请使用带有 ⌘、⌥ 或 ⌃ 的组合键，或使用功能键。"
        case .reserved: return "⌘C 和 ⌘V 已用于系统复制和粘贴。"
        case .unavailable: return "这个快捷键无法注册，可能已被系统或其他应用占用。"
        }
    }
}

@MainActor
final class GlobalShortcut {
    private static let signature: OSType = 0x434C4950
    private let action: () -> Void
    private var registration: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    private var identifier: UInt32 = 0
    private(set) var activeShortcut: Shortcut?

    init(action: @escaping () -> Void) {
        self.action = action
    }

    func register(_ shortcut: Shortcut) throws {
        if activeShortcut?.matches(shortcut) == true { return }
        try installHandler()

        let id = identifier &+ 1
        var newRegistration: EventHotKeyRef?
        let status = RegisterEventHotKey(
            shortcut.keyCode, shortcut.modifiers,
            EventHotKeyID(signature: Self.signature, id: id),
            GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &newRegistration
        )
        guard status == noErr, let newRegistration else { throw ShortcutError.unavailable }
        if let registration { UnregisterEventHotKey(registration) }
        registration = newRegistration
        activeShortcut = shortcut
        identifier = id
    }

    func stop() {
        if let registration { UnregisterEventHotKey(registration) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
        registration = nil
        eventHandler = nil
        activeShortcut = nil
    }

    private func installHandler() throws {
        guard eventHandler == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &id
            )
            guard status == noErr else { return status }
            let shortcut = Unmanaged<GlobalShortcut>.fromOpaque(context).takeUnretainedValue()
            return MainActor.assumeIsolated { shortcut.handle(id) }
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
        guard status == noErr else { throw ShortcutError.unavailable }
    }

    private func handle(_ id: EventHotKeyID) -> OSStatus {
        guard id.signature == Self.signature, id.id == identifier,
              registration != nil else { return OSStatus(eventNotHandledErr) }
        action()
        return noErr
    }
}

@MainActor
final class ShortcutPreferences: ObservableObject {
    @Published private(set) var shortcut: Shortcut
    @Published private(set) var message: String?
    @Published var isRecording = false

    private let defaults: UserDefaults
    private let registration: GlobalShortcut
    private let key = "HistoryShortcut"

    init(defaults: UserDefaults, registration: GlobalShortcut) {
        self.defaults = defaults
        self.registration = registration
        let data = defaults.data(forKey: key)
        shortcut = data.flatMap { try? JSONDecoder().decode(Shortcut.self, from: $0) } ?? .initial
        do {
            try registration.register(shortcut)
        } catch {
            message = error.localizedDescription
        }
    }

    func capture(_ event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape) {
            isRecording = false
            return
        }
        guard !event.isARepeat else { return }
        do {
            try apply(Shortcut(event: event))
        } catch {
            message = error.localizedDescription
        }
    }

    func reset() {
        do {
            try apply(.initial)
        } catch {
            message = error.localizedDescription
        }
    }

    private func apply(_ newShortcut: Shortcut) throws {
        try registration.register(newShortcut)
        shortcut = newShortcut
        defaults.set(try JSONEncoder().encode(newShortcut), forKey: key)
        message = nil
        isRecording = false
    }
}
