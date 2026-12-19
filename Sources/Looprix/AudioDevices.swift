import CoreAudio
import Foundation

struct InputDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let channels: Int
}

/// List of input devices recognized by Mac. Follows plug/unplug events.
final class AudioDevices: ObservableObject {
    static let shared = AudioDevices()
    @Published private(set) var inputs: [InputDevice] = []
    private var listener: AudioObjectPropertyListenerBlock?

    init() {
        refresh()
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in DispatchQueue.main.async { self?.refresh() } }
        listener = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, AudioRouter.listenerQueue, block)
    }

    /// Device used as the path to Zoom (Looprix driver). Do not use BlackHole (keep it to one to avoid confusion).
    static let driverUID = "Looprix_UID"
    static func callDevice() -> (id: AudioDeviceID, name: String)? {
        for id in allDeviceIDs() where channelCount(id, kAudioDevicePropertyScopeOutput) > 0 {
            if string(id, kAudioDevicePropertyDeviceUID) == driverUID, let n = string(id, kAudioObjectPropertyName) { return (id, n) }
        }
        return nil
    }

    func name(forUID uid: String?) -> String? {
        guard let uid else { return nil }
        return inputs.first { $0.uid == uid }?.name
    }

    func refresh() {
        inputs = Self.allDeviceIDs().compactMap { id in
            let ch = Self.channelCount(id, kAudioDevicePropertyScopeInput)
            guard ch > 0, let uid = Self.string(id, kAudioDevicePropertyDeviceUID),
                  let name = Self.string(id, kAudioObjectPropertyName) else { return nil }
            // Do not show the path (Looprix driver) (selecting it creates a loop where audio sent to Zoom returns to the input).
            if uid == Self.driverUID { return nil }
            // Do not show temporary aggregate devices created by AVAudioEngine (CADefaultDeviceAggregate-...).
            if name.hasPrefix("CADefaultDeviceAggregate") || uid.hasPrefix("CADefaultDeviceAggregate") { return nil }
            // Do not show temporary devices created by Looprix to capture Mac audio (UID changes on each recreation, causing infinite restart loops).
            if uid.hasPrefix("org.g-yu.looprix.") { return nil }
            // Do not show virtual devices (CASTER, Loopback, etc.) to avoid confusing students and preventing audio feedback in conversations.
            if SystemAudio.isVirtual(id) { return nil }
            return InputDevice(id: id, uid: uid, name: name, channels: ch)
        }
        // Remember the names of visible devices to identify which one was unplugged.
        var known = Self.knownNames
        for i in inputs { known[i.uid] = i.name }
        UserDefaults.standard.set(known, forKey: "knownDeviceNames")
    }

    static var knownNames: [String: String] {
        UserDefaults.standard.dictionary(forKey: "knownDeviceNames") as? [String: String] ?? [:]
    }

    static func allDeviceIDs() -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func string(_ id: AudioDeviceID, _ sel: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }

    static func channelCount(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Int {
        streamChannels(id, scope).reduce(0, +)
    }

    /// Channels in each stream, in the order an I/O proc receives them.
    static func streamChannels(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> [Int] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                              mScope: scope,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return [] }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.map { Int($0.mNumberChannels) }
    }
}
