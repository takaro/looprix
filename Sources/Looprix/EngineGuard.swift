import AVFoundation
import CoreAudio
import LooprixObjC

/// An Objective-C exception raised by AVAudioEngine, turned into a normal error.
struct EngineException: LocalizedError {
    let what: String
    let reason: String
    var errorDescription: String? { "\(what): \(reason)" }
}

/// Run an AVAudioEngine call that may raise an Objective-C exception. Keep the body down to the framework call:
/// Swift code that an exception passes through does not release what it holds.
/// After a failure, throw the engine away rather than continuing to use it.
@discardableResult
func guarded<T>(_ what: String, _ body: () throws -> T) throws -> T {
    var result: Result<T, Error>?
    if let e = LooprixCatch({ result = Result(catching: body) }) {
        throw EngineException(what: what, reason: e.reason ?? e.name.rawValue)
    }
    return try result!.get()
}

extension AVAudioEngine {
    /// connect(_:to:format:) that throws instead of crashing.
    func link(_ a: AVAudioNode, to b: AVAudioNode, format: AVAudioFormat?) throws {
        try guarded("connect \(type(of: a)) → \(type(of: b))") { connect(a, to: b, format: format) }
    }
    /// prepare + start that throws instead of crashing.
    func launch(_ name: String) throws {
        try guarded("start \(name)") { prepare(); try start() }
    }
}

extension AVAudioNode {
    func tap(_ frames: AVAudioFrameCount, _ format: AVAudioFormat?, _ block: @escaping AVAudioNodeTapBlock) throws {
        try guarded("tap \(type(of: self))") { installTap(onBus: 0, bufferSize: frames, format: format, block: block) }
    }
}

/// Waiting for devices to finish switching. When AirPods connect, macOS changes the default output first and then
/// takes up to a few seconds to settle on a format; paths built in the middle of that fail or end up silent.
enum DeviceSettle {
    static func value<T: BitwiseCopyable>(_ id: AudioDeviceID, _ sel: AudioObjectPropertySelector, _ initial: T) -> T {
        var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var v = initial
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : initial
    }

    static func isBluetooth(_ id: AudioDeviceID) -> Bool {
        let t = value(id, kAudioDevicePropertyTransportType, UInt32(0))
        return t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE
    }

    private struct State: Equatable {
        let id: AudioDeviceID, rate: Double, inputs: Int, outputs: Int
    }

    private static func look(_ ids: [AudioDeviceID]) -> [State] {
        (ids + [SystemAudio.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice),
                SystemAudio.defaultDevice(kAudioHardwarePropertyDefaultInputDevice)]).map {
            State(id: $0, rate: value($0, kAudioDevicePropertyNominalSampleRate, 0.0),
                  inputs: AudioDevices.channelCount($0, kAudioDevicePropertyScopeInput),
                  outputs: AudioDevices.channelCount($0, kAudioDevicePropertyScopeOutput))
        }
    }

    /// If a Bluetooth device is involved, wait until nothing has changed for 0.8 s (5 s at most). Returns seconds waited.
    static func wait(_ ids: [AudioDeviceID], giveUp: () -> Bool) -> Double {
        let t0 = Date()
        var last = look(ids)
        guard last.contains(where: { isBluetooth($0.id) }) else { return 0 }
        var since = Date()
        while Date().timeIntervalSince(since) < 0.8, Date().timeIntervalSince(t0) < 5, !giveUp() {
            Thread.sleep(forTimeInterval: 0.1)
            let now = look(ids)
            if now != last { last = now; since = Date() }
        }
        return Date().timeIntervalSince(t0)
    }

    /// Sample rate and the number of channels in each input stream.
    static func readInput(_ id: AudioDeviceID) -> (rate: Double, streams: [Int]) {
        (value(id, kAudioDevicePropertyNominalSampleRate, 0.0), AudioDevices.streamChannels(id, kAudioDevicePropertyScopeInput))
    }

    /// The input format of a device, once two readings in a row agree.
    static func inputFormat(_ id: AudioDeviceID) throws -> (rate: Double, streams: [Int]) {
        let t0 = Date()
        var last = readInput(id)
        while Date().timeIntervalSince(t0) < 3 {
            Thread.sleep(forTimeInterval: 0.02)
            let now = readInput(id)
            if now == last, now.rate > 0, now.streams.contains(where: { $0 > 0 }) { return now }
            last = now
        }
        throw EngineException(what: "input format", reason: "did not settle (\(last))")
    }
}
