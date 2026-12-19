import Combine
import CoreAudio
import Foundation

/// Keeps every audio device of this Mac at the sample rate chosen in the settings.
/// Otherwise any app can switch a device under us, and each switch means rebuilding the audio paths.
/// Left alone: devices that do not offer the rate, Bluetooth (the radio link decides), and aggregates (they follow their members).
final class SampleRateKeeper {
    static let shared = SampleRateKeeper()
    static let choices: [Double] = [44100, 48000, 88200, 96000]

    /// All state below is used on this queue only. Setting a rate can block, so it is neither main nor the listener queue.
    private let q = DispatchQueue(label: "org.g-yu.looprix.samplerate")
    private var target = 48000.0
    private var watched = [AudioDeviceID: AudioObjectPropertyListenerBlock]()
    private var checks = [AudioDeviceID: DispatchWorkItem]()
    private var corrections = [AudioDeviceID: [Date]]()
    /// Devices some other app keeps changing. Not touched again until the setting changes or they are reconnected.
    private var givenUp = Set<AudioDeviceID>()
    private var rebuild: () -> Void = {}
    private var bag = Set<AnyCancellable>()
    private var listListener: AudioObjectPropertyListenerBlock?

    /// Main thread, once. `rebuild` is called on main after a device the paths run on has changed its rate.
    func start(_ settings: LooprixSettings, rebuild: @escaping () -> Void) {
        q.async { self.rebuild = rebuild }
        settings.$sampleRate.removeDuplicates().sink { [weak self] rate in
            self?.q.async { self?.setTarget(rate) }
        }.store(in: &bag)
        var a = Self.address(kAudioHardwarePropertyDevices)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.q.asyncAfter(deadline: .now() + 0.3) { self?.scan() }
        }
        listListener = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, AudioRouter.listenerQueue, block)
    }

    private func setTarget(_ rate: Double) {
        target = rate
        corrections = [:]
        givenUp = []
        scan()
        for id in watched.keys { check(id) }
    }

    /// Start watching devices that appeared, forget those that went away.
    private func scan() {
        let now = Set(AudioDevices.allDeviceIDs().filter(Self.isManageable))
        for id in watched.keys where !now.contains(id) {
            checks[id]?.cancel()
            watched[id] = nil; checks[id] = nil; corrections[id] = nil; givenUp.remove(id)
        }
        for id in now where watched[id] == nil {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.q.async { self?.checkLater(id, 0.3) }
            }
            var a = Self.address(kAudioDevicePropertyNominalSampleRate)
            guard AudioObjectAddPropertyListenerBlock(id, &a, AudioRouter.listenerQueue, block) == noErr else { continue }
            watched[id] = block
            check(id)
        }
    }

    private func checkLater(_ id: AudioDeviceID, _ delay: Double) {
        guard watched[id] != nil else { return }
        checks[id]?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.check(id, changed: true) }
        checks[id] = w
        q.asyncAfter(deadline: .now() + delay, execute: w)
    }

    /// `changed`: the rate has moved since the paths were built, so they need a rebuild once it has settled.
    private func check(_ id: AudioDeviceID, changed: Bool = false) {
        let rate = DeviceSettle.value(id, kAudioDevicePropertyNominalSampleRate, 0.0)
        guard rate > 0 else { return }
        guard rate != target, !givenUp.contains(id), Self.offers(id, target) else {
            if changed { requestRebuild(id) }
            return
        }
        let name = AudioDevices.string(id, kAudioObjectPropertyName) ?? "?"
        let recent = (corrections[id] ?? []).filter { Date().timeIntervalSince($0) < 20 }
        guard recent.count < 3 else {
            givenUp.insert(id)
            AudioRouter.note("samplerate.log", "\(name): still \(Int(rate)) after 3 corrections, leaving it alone")
            requestRebuild(id)
            return
        }
        corrections[id] = recent + [Date()]
        var a = Self.address(kAudioDevicePropertyNominalSampleRate)
        var v = target
        let st = AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<Double>.size), &v)
        AudioRouter.note("samplerate.log", "\(name): \(Int(rate)) → \(Int(target))" + (st == noErr ? "" : " failed (\(st))"))
        checkLater(id, 1)   // The change notice normally replaces this with an earlier check.
    }

    /// The mic watches its own rate (DeviceInput); the call device and the outputs are covered here.
    private func requestRebuild(_ id: AudioDeviceID) {
        guard id == SystemAudio.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
                || id == SystemAudio.defaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice)   // Clocks the Mac audio tap.
                || AudioDevices.string(id, kAudioDevicePropertyDeviceUID) == AudioDevices.driverUID else { return }
        let f = rebuild
        DispatchQueue.main.async { f() }
    }

    private static func isManageable(_ id: AudioDeviceID) -> Bool {
        let t = DeviceSettle.value(id, kAudioDevicePropertyTransportType, UInt32(0))
        return !DeviceSettle.isBluetooth(id) && t != kAudioDeviceTransportTypeAggregate && t != kAudioDeviceTransportTypeAutoAggregate
    }

    private static func offers(_ id: AudioDeviceID, _ rate: Double) -> Bool {
        var a = address(kAudioDevicePropertyAvailableNominalSampleRates)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return false }
        var r = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &r) == noErr else { return false }
        return r.contains { $0.mMinimum <= rate && rate <= $0.mMaximum }
    }

    private static func address(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
}
