import Carbon.HIToolbox
import Foundation

/// Global hotkeys: ⌃⌥V = Mute conversation, ⌃⌥I = Toggle Mac software instruments (AU).
/// Reserved exclusively in macOS; fails if other apps (Rectangle, Hammerspoon, etc.) reserved them first → notify via 'taken'.
/// (⌃⌥V is easy to press and does not clash with other apps; ⌃⌥I toggles the AU instrument).
final class GlobalHotKey: ObservableObject {
    static let shared = GlobalHotKey()
    enum Key: UInt32, CaseIterable {
        case muteVoice = 1, toggleInstrument = 2
        var label: String { self == .muteVoice ? "⌃⌥V" : "⌃⌥I" }
        var code: Int { self == .muteVoice ? kVK_ANSI_V : kVK_ANSI_I }
    }
    @Published private(set) var taken: Set<Key> = []
    private var refs: [Key: EventHotKeyRef] = [:]
    private var handler: EventHandlerRef?
    private static var actions: [UInt32: () -> Void] = [:]

    func register(_ key: Key, _ action: @escaping () -> Void) {
        Self.actions[key.rawValue] = action
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, ev, _ in
                var hk = EventHotKeyID()
                GetEventParameter(ev, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
                DispatchQueue.main.async { GlobalHotKey.actions[hk.id]?() }
                return noErr
            }, 1, &spec, nil, &handler)
        }
        guard refs[key] == nil else { return }
        var ref: EventHotKeyRef?
        let st = RegisterEventHotKey(UInt32(key.code), UInt32(controlKey | optionKey),
                                     EventHotKeyID(signature: OSType(0x4C505258), id: key.rawValue),   // 'LPRX'
                                     GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
        if st == noErr, let ref { refs[key] = ref; taken.remove(key) } else { taken.insert(key) }
        AudioRouter.log("hotkey \(key.label): \(st == noErr ? "ok" : "taken (\(st))")")
    }
}
