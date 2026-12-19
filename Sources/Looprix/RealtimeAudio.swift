import AVFoundation
import CoreAudio
import Synchronization

// Components running in the audio thread. No memory allocation, locking, or waiting allowed here.

/// Single-writer, single-reader ring buffer (Input Engine → Output Engine).
final class RingBuffer: @unchecked Sendable {
    private let cap: Int
    private let buf: UnsafeMutablePointer<Float>
    private let w = Atomic<Int>(0)
    private let r = Atomic<Int>(0)
    /// Upper limit to drop audio if too much accumulates (prevents latency buildup). Approx 40ms at 48kHz.
    private let maxBuffered: Int
    /// Cushion: After an underrun, wait until this amount accumulates before resuming playback.
    /// ⭐ 2026-12-11 (crackling persisted after heavy memory pressure): previously, whatever had arrived
    /// was read right away even after running dry, so the fill level stuck near 0 and every jitter caused an underrun
    private let prime: Int
    private let starved = Atomic<Bool>(true)
    /// Total underrun count across all rings (logged to ~/Library/Logs/Looprix/underruns.log).
    static let underruns = Atomic<Int>(0)
    /// Underrun count and name for this specific ring (for logging which path failed).
    let count = Atomic<Int>(0)
    let label: String
    /// List of active rings. Rings are made on the audio build queue and read by the UI thread.
    nonisolated(unsafe) private static var all: [WeakRing] = []
    private static let allLock = NSLock()
    static var live: [RingBuffer] { allLock.withLock { all.compactMap { $0.ring } } }

    init(capacity: Int, maxBuffered: Int = 1920, label: String = "?") {
        self.label = label
        cap = capacity
        self.maxBuffered = maxBuffered
        prime = (maxBuffered / 3) & ~1   // Use even size to prevent L/R drift in interleaved rings.
        buf = .allocate(capacity: capacity)
        buf.initialize(repeating: 0, count: capacity)
        // Pin to physical memory to prevent audio path from being swapped out during memory pressure.
        mlock(UnsafeRawPointer(buf), capacity * MemoryLayout<Float>.size)
        RingBuffer.allLock.withLock {
            RingBuffer.all.removeAll { $0.ring == nil }
            RingBuffer.all.append(WeakRing(self))
        }
    }
    deinit {
        munlock(UnsafeRawPointer(buf), cap * MemoryLayout<Float>.size)
        buf.deallocate()
    }

    func reset() {
        r.store(w.load(ordering: .acquiring), ordering: .releasing)
        starved.store(true, ordering: .relaxed)
    }

    func write(_ p: UnsafePointer<Float>, _ n: Int) {
        let wi = w.load(ordering: .relaxed)
        let ri = r.load(ordering: .acquiring)
        let m = min(n, cap - (wi - ri))
        for i in 0..<m { buf[(wi + i) % cap] = p[i] }
        w.store(wi + m, ordering: .releasing)
    }

    func read(_ p: UnsafeMutablePointer<Float>, _ n: Int) {
        var ri = r.load(ordering: .relaxed)
        let wi = w.load(ordering: .acquiring)
        if wi - ri > maxBuffered + n { ri = wi - maxBuffered }
        let avail = wi - ri
        if starved.load(ordering: .relaxed) {
            // Silence until cushion is filled (accumulate without reading).
            if avail < n + prime { for i in 0..<n { p[i] = 0 }; r.store(ri, ordering: .releasing); return }
            starved.store(false, ordering: .relaxed)
        }
        let m = min(n, avail)
        for i in 0..<m { p[i] = buf[(ri + i) % cap] }
        for i in m..<n { p[i] = 0 }
        if m < n {
            starved.store(true, ordering: .relaxed)
            Self.underruns.add(1, ordering: .relaxed); count.add(1, ordering: .relaxed)
        }
        r.store(ri + m, ordering: .releasing)
    }
}

final class WeakRing { weak var ring: RingBuffer?; init(_ r: RingBuffer) { ring = r } }

final class RenderFlags: @unchecked Sendable {
    let muted = Atomic<Bool>(false)
    /// Routing table: Conversation mic to call / monitoring.
    let voiceCall = Atomic<Bool>(true)
    let voiceEars = Atomic<Bool>(false)
    /// Conversation mic gain (multiplier, Float bit pattern).
    let voiceGain = Atomic<UInt32>(Float(1).bitPattern)
    let tapFrames = Atomic<Int>(0)
    let renderFrames = Atomic<Int>(0)
    let peak = Atomic<Int>(0)
    let monFrames = Atomic<Int>(0)
    // Peaks for meters (integers, x10000). Audio thread writes max, UI thread reads and resets to 0.
    let pVoice = Atomic<Int>(0)
    let pInst = Atomic<Int>(0)
    let pMac = Atomic<Int>(0)
    let pMix = Atomic<Int>(0)      // Before limiter (mixed audio).
    let pOut = Atomic<Int>(0)      // After limiter (audio to Zoom).
    /// Conversation peaks for LOOPRIX_DEBUG logs (separate from UI meters).
    let dbgVoice = Atomic<Int>(0)
    let dbgEars = Atomic<Int>(0)

    static func peak(_ p: UnsafePointer<Float>, _ n: Int) -> Int {
        var pk: Float = 0; for i in 0..<n { pk = max(pk, abs(p[i])) }
        return Int(min(pk, 100) * 10000)
    }
    static func bump(_ a: borrowing Atomic<Int>, _ v: Int) {
        var cur = a.load(ordering: .relaxed)
        while v > cur {
            let (ok, now) = a.compareExchange(expected: cur, desired: v, ordering: .relaxed)
            if ok { return }; cur = now
        }
    }
    /// Copy peaks of all buffer channels to 'a' (for tapping).
    static func bumpPeak(_ a: borrowing Atomic<Int>, _ buf: AVAudioPCMBuffer) {
        guard let d = buf.floatChannelData else { return }
        for c in 0..<Int(buf.format.channelCount) { bump(a, peak(d[c], Int(buf.frameLength))) }
    }
    /// Max value since last read (Float approx 0-1).
    static func take(_ a: borrowing Atomic<Int>) -> Float { Float(a.exchange(0, ordering: .relaxed)) / 10000 }
}

/// Working memory for audio thread. Returned when the using closure (owner node) is destroyed.
final class Scratch: @unchecked Sendable {
    let p: UnsafeMutablePointer<Float>
    let count: Int
    init(_ count: Int) {
        self.count = count
        p = .allocate(capacity: count)
        p.initialize(repeating: 0, count: count)
        mlock(UnsafeRawPointer(p), count * MemoryLayout<Float>.size)
    }
    deinit { munlock(UnsafeRawPointer(p), count * MemoryLayout<Float>.size); p.deallocate() }
}

/// Node that reads from ring and plays.
enum RingSource {
    /// 1ch: Call 'then' (gain, meter, etc.) after reading from ring.
    static func mono(_ ring: RingBuffer, format: AVAudioFormat,
                     then: @escaping (UnsafeMutablePointer<Float>, Int) -> Void) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { _, _, frames, abl in
            let list = UnsafeMutableAudioBufferListPointer(abl)
            guard let p = list[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let n = Int(frames)
            ring.read(p, n)
            then(p, n)
            return noErr
        }
    }

    /// 2ch: Interleaved ring → separate L/R buffers. Pass interleaved (n*2) to meter.
    static func stereo(_ ring: RingBuffer, format: AVAudioFormat,
                       meter: @escaping (UnsafePointer<Float>, Int) -> Void) -> AVAudioSourceNode {
        let scratch = Scratch(8192)
        return AVAudioSourceNode(format: format) { _, _, frames, abl in
            let list = UnsafeMutableAudioBufferListPointer(abl)
            let n = min(Int(frames), scratch.count / 2)
            ring.read(scratch.p, n * 2)
            guard list.count >= 2,
                  let l = list[0].mData?.assumingMemoryBound(to: Float.self),
                  let r = list[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            for i in 0..<n { l[i] = scratch.p[2*i]; r[i] = scratch.p[2*i+1] }
            meter(UnsafePointer(scratch.p), n * 2)
            return noErr
        }
    }
}

/// Destination per instrument ch (bit k = k-th ch of instChs). Read by audio thread every cycle.
final class ChannelMasks: Sendable {
    let call = Atomic<UInt64>(~0)
    let ears = Atomic<UInt64>(~0)
}

/// Per input device. Distributes conversation/instrument channels to rings every I/O cycle.
/// Reads the device directly instead of through AVAudioEngine: an engine's input node opens the *default* input first
/// and follows it when it changes, so connecting AirPods opened their microphone and put them in call mode.
final class DeviceInput {
    let rate: Double
    let uid: String
    /// Instrument ch (1-indexed). Bit order of masks.
    let instChs: [Int]
    let masks: ChannelMasks
    private let device: AudioDeviceID
    private var procID: AudioDeviceIOProcID?
    private var listener: AudioObjectPropertyListenerBlock?
    private static let watched = [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyStreamConfiguration]

    /// onChange: the device no longer has the rate or channels read here (called on the listener queue).
    init(device: AudioDeviceID, uid: String, voiceCh: Int?, instChs: [Int], voiceRing: RingBuffer?,
         instRing: RingBuffer?, monRing: RingBuffer?, flags: RenderFlags, onChange: @escaping () -> Void) throws {
        self.uid = uid
        self.instChs = instChs
        self.device = device
        let masks = ChannelMasks()
        self.masks = masks
        AudioRouter.setBufferFrames(device, 128)
        let format = try DeviceSettle.inputFormat(device)
        rate = format.rate
        // Device ch → (stream buffer, position in its interleaved frame).
        let map = format.streams.enumerated().flatMap { b, n in (0..<n).map { (buffer: b, offset: $0) } }
        let v = voiceCh.map { map[max(0, min($0, map.count) - 1)] }
        let insts = instChs.map { map[max(0, min($0, map.count) - 1)] }
        let voice = Scratch(8192), mix = Scratch(8192), mon = Scratch(8192)

        // No queue: runs on the device's own I/O thread.
        let st = AudioDeviceCreateIOProcIDWithBlock(&procID, device, nil) { _, inData, _, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            /// Add one ch to a buffer. Returns the number of frames.
            func add(_ c: (buffer: Int, offset: Int), to out: Scratch) -> Int {
                guard c.buffer < list.count, let p = list[c.buffer].mData?.assumingMemoryBound(to: Float.self) else { return 0 }
                let step = Int(list[c.buffer].mNumberChannels)
                guard c.offset < step else { return 0 }
                let n = min(Int(list[c.buffer].mDataByteSize) / (MemoryLayout<Float>.size * step), out.count)
                for i in 0..<n { out.p[i] += p[i * step + c.offset] }
                return n
            }
            if let v, let voiceRing {
                for i in 0..<voice.count { voice.p[i] = 0 }
                let n = add(v, to: voice)
                voiceRing.write(voice.p, n)
                flags.tapFrames.add(n, ordering: .relaxed)
                flags.peak.store(RenderFlags.peak(voice.p, n), ordering: .relaxed)
            }
            if !insts.isEmpty {
                let cm = masks.call.load(ordering: .relaxed)
                let em = masks.ears.load(ordering: .relaxed)
                for i in 0..<mix.count { mix.p[i] = 0; mon.p[i] = 0 }
                var n = 0
                if let b = insts.first?.buffer, b < list.count, list[b].mNumberChannels > 0 {
                    n = min(Int(list[b].mDataByteSize) / (MemoryLayout<Float>.size * Int(list[b].mNumberChannels)), mix.count)
                }
                for k in 0..<min(insts.count, 64) {
                    if (cm >> UInt64(k)) & 1 == 1 { _ = add(insts[k], to: mix) }
                    if (em >> UInt64(k)) & 1 == 1 { _ = add(insts[k], to: mon) }
                }
                instRing?.write(mix.p, n)
                monRing?.write(mon.p, n)
            }
        }
        guard st == noErr, procID != nil else { throw EngineException(what: "open input", reason: "error \(st)") }

        let streams = format.streams, rate = format.rate
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            let now = DeviceSettle.readInput(device)
            if now.rate != rate || now.streams != streams { onChange() }
        }
        listener = block
        for sel in Self.watched {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(device, &a, AudioRouter.listenerQueue, block)
        }
    }

    func start() throws {
        let st = AudioDeviceStart(device, procID)
        guard st == noErr else { throw EngineException(what: "start input", reason: "error \(st)") }
    }

    /// Running in this process.
    var isRunning: Bool {
        guard procID != nil else { return false }
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunning, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var on: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &a, 0, nil, &size, &on) == noErr && on != 0
    }

    func stop() {
        if let listener {
            for sel in Self.watched {
                var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
                AudioObjectRemovePropertyListenerBlock(device, &a, AudioRouter.listenerQueue, listener)
            }
        }
        listener = nil
        if let procID { AudioDeviceStop(device, procID); AudioDeviceDestroyIOProcID(device, procID) }
        procID = nil
    }

    deinit { stop() }
}

/// Copy audio after conversation mic effects to monitoring ring (called during playback).
/// Triggered by 'write end' notification of the bypass EQ at the end of the chain.
final class VoicePostTap: @unchecked Sendable {
    let ring: RingBuffer
    let flags: RenderFlags
    private let mono = Scratch(8192)
    init(ring: RingBuffer, flags: RenderFlags) { self.ring = ring; self.flags = flags }

    func attach(to unit: AudioUnit) -> OSStatus {
        AudioUnitAddRenderNotify(unit, { refCon, actionFlags, _, bus, frames, io in
            guard actionFlags.pointee.contains(.unitRenderAction_PostRender),
                  !actionFlags.pointee.contains(.unitRenderAction_PostRenderError), bus == 0, let io else { return noErr }
            let t = Unmanaged<VoicePostTap>.fromOpaque(refCon).takeUnretainedValue()
            guard t.flags.voiceEars.load(ordering: .relaxed) else { return noErr }
            let list = UnsafeMutableAudioBufferListPointer(io)
            guard let l = list[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let n = min(Int(frames), t.mono.count)
            if list.count > 1, let r = list[1].mData?.assumingMemoryBound(to: Float.self) {
                for i in 0..<n { t.mono.p[i] = 0.5 * (l[i] + r[i]) }   // Merge stereo effects (e.g., reverb) into one.
                t.ring.write(t.mono.p, n)
            } else {
                t.ring.write(l, n)
            }
            return noErr
        }, Unmanaged.passUnretained(self).toOpaque())
    }
}
