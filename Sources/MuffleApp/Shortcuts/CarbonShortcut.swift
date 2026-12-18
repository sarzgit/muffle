import AppKit
import Carbon.HIToolbox

struct Shortcut: Hashable, Codable {
    let key: UInt32
    let modifiers: UInt32

    init(key: Int, flags: NSEvent.ModifierFlags = []) {
        self.key = UInt32(key)
        modifiers = Self.modifiers.reduce(0) { value, entry in
            flags.contains(entry.0) ? value | UInt32(entry.1) : value
        }
    }

    private static let modifiers: [(NSEvent.ModifierFlags, Int, String)] = [
        (.control, controlKey, "⌃"), (.option, optionKey, "⌥"),
        (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘"),
    ]
    private static let functions = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    ]
    private static let special = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "Home", kVK_End: "End", kVK_PageUp: "Page Up", kVK_PageDown: "Page Down",
        kVK_ANSI_KeypadEnter: "⌤",
    ]

    @MainActor private var keyName: String? {
        guard key <= 127 else { return nil }
        if let index = Self.functions.firstIndex(of: Int(key)) { return "F\(index + 1)" }
        if let name = Self.special[Int(key)] { return name }
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        var state: UInt32 = 0
        var length = 0
        var chars = [UniChar](repeating: 0, count: 8)
        let status = UCKeyTranslate(
            UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self),
            UInt16(key), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
            OptionBits(kUCKeyTranslateNoDeadKeysMask), &state, chars.count, &length, &chars)
        guard status == noErr, length > 0 else { return nil }
        let text = String(decoding: chars.prefix(length), as: UTF16.self)
        guard text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return text.uppercased()
    }

    @MainActor var label: String {
        Self.modifiers.compactMap { modifiers & UInt32($0.1) != 0 ? $0.2 : nil }.joined()
            + (keyName ?? "?")
    }

    @MainActor func problem(reserved: Set<Shortcut>) -> String? {
        guard key != kVK_Escape, let name = keyName,
              modifiers & ~UInt32(cmdKey | controlKey | optionKey | shiftKey) == 0,
              modifiers & UInt32(cmdKey | controlKey | optionKey) != 0 || Self.functions.contains(Int(key))
        else { return "Use ⌘, ⌃ or ⌥ with a key, or a function key." }

        let menuKeys = ["W", "Q", "N", "M", "H", ",", "Space", "⇥", "`", "A", "C", "V", "X", "Z"]
        let sessionKeys = [cmdKey | shiftKey, cmdKey | controlKey, cmdKey | shiftKey | optionKey]
        if reserved.contains(self)
            || (modifiers == cmdKey && (menuKeys.contains(name) || [kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_N].contains(Int(key))))
            || (key == kVK_Tab && modifiers & UInt32(cmdKey) != 0)
            || (name == "Q" && sessionKeys.contains(Int(modifiers))) {
            return "Reserved by macOS or Muffle. Try another shortcut."
        }
        return nil
    }

    @MainActor static func systemShortcuts() -> Set<Shortcut>? {
        var array: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&array) == noErr,
              let items = array?.takeRetainedValue() as? [[String: Any]] else { return nil }
        var result = Set<Shortcut>()
        for item in items where item[kHISymbolicHotKeyEnabled] as? Bool == true {
            guard let key = item[kHISymbolicHotKeyCode] as? Int, (0...127).contains(key),
                  let mask = item[kHISymbolicHotKeyModifiers] as? Int else { continue }
            let flags = Self.modifiers.reduce(into: NSEvent.ModifierFlags()) {
                if mask & $1.1 != 0 { $0.insert($1.0) }
            }
            result.insert(Shortcut(key: key, flags: flags))
        }
        return result
    }
}

@MainActor
protocol ShortcutRegistry {
    func reserved() -> Set<Shortcut>?
    func register(_ shortcut: Shortcut, event: @escaping (Bool) -> Void) -> (() -> Void)?
}

/// Carbon sends only registered combinations. Each registration gets a new ID so a queued
/// release from a removed binding cannot finish a later press of the same action.
@MainActor
enum CarbonShortcuts {
    private static let signature: OSType = 0x4D554646 // MUFF
    private static var handler: EventHandlerRef?
    private static var nextID: UInt32 = 0
    private static var callbacks: [UInt32: (Bool) -> Void] = [:]

    struct Registry: ShortcutRegistry {
        func reserved() -> Set<Shortcut>? { Shortcut.systemShortcuts() }

        func register(_ shortcut: Shortcut, event: @escaping (Bool) -> Void) -> (() -> Void)? {
            guard installHandler() else { return nil }
            nextID &+= 1
            let id = EventHotKeyID(signature: signature, id: nextID)
            var ref: EventHotKeyRef?
            guard RegisterEventHotKey(shortcut.key, shortcut.modifiers, id, GetApplicationEventTarget(),
                                      UInt32(kEventHotKeyExclusive), &ref) == noErr, let ref else {
                removeHandlerIfIdle()
                return nil
            }
            callbacks[id.id] = event
            return {
                callbacks.removeValue(forKey: id.id)
                UnregisterEventHotKey(ref)
                removeHandlerIfIdle()
            }
        }
    }

    private static func removeHandlerIfIdle() {
        if callbacks.isEmpty, let handler, RemoveEventHandler(handler) == noErr { self.handler = nil }
    }

    private static func installHandler() -> Bool {
        if handler != nil { return true }
        let types = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        return InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            guard let event,
                  GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr
            else { return OSStatus(eventNotHandledErr) }
            let down = GetEventKind(event) == kEventHotKeyPressed
            return MainActor.assumeIsolated {
                guard id.signature == CarbonShortcuts.signature, let callback = CarbonShortcuts.callbacks[id.id] else {
                    return OSStatus(eventNotHandledErr)
                }
                callback(down)
                return noErr
            }
        }, types.count, types, nil, &handler) == noErr
    }
}
