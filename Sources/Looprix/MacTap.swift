import AppKit
import AudioToolbox
import CoreAudio
import Foundation

/// Captures Mac audio via Core Audio Process Tap. Excludes specific apps and Looprix itself.
/// Writes captured audio to ring as stereo (interleaved).
final class MacTap {
    private(set) var excludedCount = 0
    private(set) var sampleRate: Double = 0
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "looprix.tap", qos: .userInteractive)

    /// Currently running processes matching excluded bundle IDs (prefix match including helper processes).
    /// Apps currently outputting sound (bundle ID → display name). Group helpers (e.g., ...Chrome.helper) under parent app.
    static func appsPlayingNow() -> [(id: String, name: String)] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        var out: [String: String] = [:]
        for obj in ids where pid(of: obj) != getpid() {
            var ra = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningOutput,
                                                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var running: UInt32 = 0; var sz = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(obj, &ra, 0, nil, &sz, &running) == noErr, running != 0,
                  let b = AudioDevices.string(obj, kAudioProcessPropertyBundleID), !b.isEmpty else { continue }
            // Among visible apps, match bundle ID or identify parent app if it's a helper.
            if let app = apps.first(where: { guard let a = $0.bundleIdentifier else { return false }
                                              return b == a || b.hasPrefix(a + ".") }),
               let id = app.bundleIdentifier {
                out[id] = app.localizedName ?? id
            }
        }
        return out.map { ($0.key, $0.value) }.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    /// Prefix for music software (DAW) bundle IDs.
    static let daws: [String] = (ProcessInfo.processInfo.environment["LOOPRIX_TEST_DAW"].map { [$0] } ?? []) + ["com.apple.logic", "com.apple.garageband", "com.ableton.live", "com.image-line.flstudio",
                                 "com.presonus.studioone", "com.steinberg.cubase", "com.cockos.reaper",
                                 "com.bitwig.BitwigStudio", "com.avid.ProTools", "com.motu.DigitalPerformer"]

    /// Names of DAWs that have inputs open while outputting sound. Excludes apps in the exclusion list.
    static func dawsUsingInput(excluding excluded: Set<String>) -> [String] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        func flag(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> Bool {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var v: UInt32 = 0; var sz = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(obj, &a, 0, nil, &sz, &v) == noErr && v != 0
        }
        var names: Set<String> = []
        for obj in ids {
            guard let b = AudioDevices.string(obj, kAudioProcessPropertyBundleID),
                  daws.contains(where: { b.lowercased().hasPrefix($0.lowercased()) }),
                  !excluded.contains(where: { b == $0 || b.hasPrefix($0 + ".") }),
                  flag(obj, kAudioProcessPropertyIsRunningInput), flag(obj, kAudioProcessPropertyIsRunningOutput) else { continue }
            let app = NSRunningApplication(processIdentifier: pid(of: obj))
            names.insert(app?.localizedName ?? b)
        }
        return names.sorted()
    }

    static func processObjects(matching bundleIDs: Set<String>) -> [AudioObjectID] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        let me = getpid()
        return ids.filter { obj in
            if pid(of: obj) == me { return true }   // Capturing own output (to Looprix driver) creates a loop.
            guard let b = AudioDevices.string(obj, kAudioProcessPropertyBundleID), !b.isEmpty else { return false }
            return bundleIDs.contains { b == $0 || b.hasPrefix($0 + ".") }
        }
    }

    static func pid(of obj: AudioObjectID) -> pid_t {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var p: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &p)
        return p
    }

    func start(excluding bundleIDs: Set<String>, into ring: RingBuffer) throws {
        stop()
        let procs = Self.processObjects(matching: bundleIDs)
        excludedCount = procs.count
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: procs)
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .unmuted   // Audio still reaches monitoring as usual.
        var tap = AudioObjectID(kAudioObjectUnknown)
        var st = AudioHardwareCreateProcessTap(desc, &tap)
        guard st == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(st), userInfo: [NSLocalizedDescriptionKey: "Process tap failed (\(st))"]) }
        tapID = tap

        // Attach Tap to a private aggregate device using the current default output as the clock.
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var outDev = AudioDeviceID(0); var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &outDev)
        let outUID = AudioDevices.string(outDev, kAudioDevicePropertyDeviceUID) ?? ""
        let agg: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Looprix Tap",
            kAudioAggregateDeviceUIDKey: "org.g-yu.looprix.tap." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        var a = AudioObjectID(kAudioObjectUnknown)
        st = AudioHardwareCreateAggregateDevice(agg as CFDictionary, &a)
        guard st == noErr else { stop(); throw NSError(domain: NSOSStatusErrorDomain, code: Int(st), userInfo: [NSLocalizedDescriptionKey: "Aggregate device failed (\(st))"]) }
        aggID = a

        // Tap format (interleaved or separate).
        var fmtAddr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription(); size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        AudioObjectGetPropertyData(tap, &fmtAddr, 0, nil, &size, &asbd)
        sampleRate = asbd.mSampleRate

        var pid: AudioDeviceIOProcID?
        st = AudioDeviceCreateIOProcIDWithBlock(&pid, a, queue) { _, inData, _, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            guard list.count > 0 else { return }
            if list.count == 1 {   // Interleaved (2ch) or 1ch.
                let b = list[0]
                guard let p = b.mData?.assumingMemoryBound(to: Float.self) else { return }
                let n = Int(b.mDataByteSize) / MemoryLayout<Float>.size
                if b.mNumberChannels == 2 { ring.write(p, n) }
                else { var tmp = [Float](repeating: 0, count: n * 2)
                       for i in 0..<n { tmp[2*i] = p[i]; tmp[2*i+1] = p[i] }
                       tmp.withUnsafeBufferPointer { ring.write($0.baseAddress!, n * 2) } }
            } else {               // Separate buffers for left and right.
                guard let l = list[0].mData?.assumingMemoryBound(to: Float.self),
                      let r = list[1].mData?.assumingMemoryBound(to: Float.self) else { return }
                let n = Int(list[0].mDataByteSize) / MemoryLayout<Float>.size
                var tmp = [Float](repeating: 0, count: n * 2)
                for i in 0..<n { tmp[2*i] = l[i]; tmp[2*i+1] = r[i] }
                tmp.withUnsafeBufferPointer { ring.write($0.baseAddress!, n * 2) }
            }
        }
        guard st == noErr, let pid else { stop(); throw NSError(domain: NSOSStatusErrorDomain, code: Int(st), userInfo: [NSLocalizedDescriptionKey: "IOProc failed (\(st))"]) }
        procID = pid
        st = AudioDeviceStart(a, pid)
        guard st == noErr else { stop(); throw NSError(domain: NSOSStatusErrorDomain, code: Int(st), userInfo: [NSLocalizedDescriptionKey: "Tap start failed (\(st))"]) }
    }

    func stop() {
        if aggID != kAudioObjectUnknown {
            if let procID { AudioDeviceStop(aggID, procID); AudioDeviceDestroyIOProcID(aggID, procID) }
            AudioHardwareDestroyAggregateDevice(aggID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil; aggID = AudioObjectID(kAudioObjectUnknown); tapID = AudioObjectID(kAudioObjectUnknown)
    }
}
