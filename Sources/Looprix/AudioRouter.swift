import AppKit
import AVFoundation
import Combine
import CoreAudio
import Synchronization

/// Audio paths:
/// - Conversation ch → Looprix driver (to Zoom)
/// - Instrument ch → Looprix driver and default output (monitoring). Returns to ears with buffer 128.
/// - Mac audio (Tap, excluding specific apps) → Looprix driver. OS handles monitoring.
///
/// Reconfiguration (restart) order: Determine connections (makePlan) → Create input ports (buildInputs)
/// → Mac audio (attachMacAudio) → Monitoring engine (buildMonitor) → Limiter and meters (attachOutputStage) → Start
final class AudioRouter: ObservableObject {
    static let shared = AudioRouter()

    /// Mute Mac software instruments (AU). Keeps them loaded but sets output volume to 0 for instant switching (⌃⌥I).
    @Published var instrumentOff = false {
        didSet { auGate?.outputVolume = instrumentOff ? 0 : 1; Self.log("instrumentOff=\(instrumentOff)") }
    }
    private weak var auGate: AVAudioMixerNode?
    // Routing table destination (AVAudioMixing volume = input volume at the connected mixer).
    private var auCallNode: AVAudioMixing?
    private var auEarNode: AVAudioMixing?
    private var macNode: AVAudioMixing?
    /// Monitoring loop for conversation mic (writes audio after effects only when 'to ears' is enabled in the table).
    private var voiceMon: (RingBuffer, Double)?
    private var voiceTap: VoicePostTap?
    private var voiceCallNode: AVAudioMixing?
    private var restartForRoutes: (() -> Void)?
    @Published var muted = false { didSet { flags.muted.store(muted, ordering: .relaxed); Self.log("muted=\(muted)") } }
    @Published private(set) var voiceName: String?
    @Published private(set) var usingFallback = false
    /// Names of devices selected in settings but currently disconnected (both conversation and instruments).
    @Published private(set) var missingDevices: [String] = []
    /// DAWs (e.g., Logic) that have inputs open and are outputting sound while instruments are being sent. Risk of double audio.
    @Published private(set) var doublingDAWs: [String] = []
    private var dawTimer: Timer?
    /// Whether a warning state exists (turns menu bar icon orange).
    var needsAttention: Bool { !running || micDenied || errorText != nil || !missingDevices.isEmpty }
    @Published private(set) var outputName: String?
    @Published private(set) var monitorName: String?
    @Published private(set) var instrumentCount = 0
    @Published private(set) var errorText: String?
    @Published private(set) var micDenied = false
    @Published private(set) var running = false
    @Published private(set) var macTapOK = false
    @Published private(set) var macExcludedCount = 0

    /// Mac audio (interleaved). Limit is also doubled.
    private let macRing = RingBuffer(capacity: 96000, maxBuffered: 3840, label: "Mac audio→call")
    private let macTap = MacTap()
    private let flags = RenderFlags()
    private var inputs: [DeviceInput] = []
    private var outEngine: AVAudioEngine?
    private var monEngine: AVAudioEngine?
    private var bag = Set<AnyCancellable>()
    private var restartWork: DispatchWorkItem?
    /// Ignore 'configuration changed' notifications immediately after starting the engine (prevents infinite restart loops).
    private var quietUntil = Date.distantPast
    private var meterTimer: Timer?
    private var looprixOutputID: AudioDeviceID?
    private var termSource: DispatchSourceSignal?
    /// If started with LOOPRIX_DEBUG=1, logs state and audio levels to stderr every second.
    static let debug = ProcessInfo.processInfo.environment["LOOPRIX_DEBUG"] == "1"
    static func log(_ m: String) { if debug { FileHandle.standardError.write("[looprix] \(m)\n".data(using: .utf8)!) } }

    func start(settings: LooprixSettings, devices: AudioDevices) {
        GlobalHotKey.shared.register(.muteVoice) { [weak self] in self?.muted.toggle() }
        GlobalHotKey.shared.register(.toggleInstrument) { [weak self] in
            guard settings.softInstrumentID != nil else { return }
            self?.instrumentOff.toggle()
        }
        if ProcessInfo.processInfo.environment["LOOPRIX_MUTE_VOICE"] == "1" { muted = true }  // For verification
        restartForRoutes = { [weak self] in self?.scheduleRestart(settings, devices, "routes") }
        settings.objectWillChange.sink { [weak self] in self?.scheduleRestart(settings, devices) }.store(in: &bag)
        devices.$inputs.map { $0.map(\.uid) }.removeDuplicates().dropFirst().sink { [weak self] _ in self?.scheduleRestart(settings, devices) }.store(in: &bag)
        NotificationCenter.default.publisher(for: .AVAudioEngineConfigurationChange)
            .sink { [weak self] _ in
                guard let self, Date() > self.quietUntil else { return }
                self.scheduleRestart(settings, devices)
            }.store(in: &bag)

        // External signal for reconfiguration (for verification and auto-recovery).
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("org.g-yu.looprix.rebuild"), object: nil, queue: .main) { [weak self] _ in
            Self.note("recover.log", "rebuild (external)"); self?.scheduleRestart(settings, devices, "rebuild")
        }
        dnc.addObserver(forName: .init("org.g-yu.looprix.reloadAU"), object: nil, queue: .main) { [weak self] _ in
            self?.reloadInstrument("external", settings, devices)
        }

        // Refresh exclusion list when apps launch or terminate.
        var pa = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &pa, .main) { [weak self] _, _ in
            guard let self else { return }
            let now = MacTap.processObjects(matching: settings.excludedBundleIDs).count
            if now != self.macExcludedCount { self.scheduleRestart(settings, devices) }
        }
        // Update connection when default output (monitoring) changes.
        var oa = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &oa, .main) { [weak self] _, _ in
            // Revert to physical device if changed to a virtual one (will trigger this again upon revert).
            if SystemAudio.fixOutputIfVirtual() { return }
            self?.scheduleRestart(settings, devices)
        }

        // Close conflicting apps and set default I/O for Looprix.
        if let bh = AudioDevices.callDevice() {
            SystemAudio.takeOver(looprixOutput: bh.id)
            looprixOutputID = bh.id
        }
        SystemAudio.checkConflicts { [weak self] in self?.scheduleRestart(settings, devices) }
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .sink { [weak self] n in
                guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      SystemAudio.conflictingApps[app.bundleIdentifier ?? ""] != nil else { return }
                // Query after full startup.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    SystemAudio.checkConflicts { self?.scheduleRestart(settings, devices) }
                }
            }.store(in: &bag)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in SoftInstrument.shared.saveState(); VoiceChain.shared.save(); SystemAudio.restore(looprixOutput: self?.looprixOutputID) }.store(in: &bag)
        // Restore settings before exiting on kill (SIGTERM) or logout.
        signal(SIGTERM, SIG_IGN)
        let sig = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sig.setEventHandler { NSApp.terminate(nil) }
        sig.resume(); termSource = sig
        startTimers(settings, devices)
        VoiceChain.shared.onStructureChange = { [weak self] in self?.scheduleRestart(settings, devices, "voice chain") }
        VoiceChain.shared.load()

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: restart(settings, devices)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                DispatchQueue.main.async { self.micDenied = !ok; if ok { self.restart(settings, devices) } }
            }
        default: micDenied = true
        }
    }

    /// Monitors for DAW double-audio every 2 seconds. Logs audio levels every second if LOOPRIX_DEBUG is on.
    private func startTimers(_ settings: LooprixSettings, _ devices: AudioDevices) {
        dawTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = self.instrumentCount > 0 && self.running
                ? MacTap.dawsUsingInput(excluding: settings.excludedBundleIDs) : []
            if now != self.doublingDAWs { self.doublingDAWs = now; Self.log("doubling DAWs: \(now)") }
            // Record count of audio underruns (pops). Also logs free memory ratio to correlate with memory pressure.
            let u = RingBuffer.underruns.load(ordering: .relaxed)
            if u != self.lastUnderruns {
                let who = RingBuffer.all.compactMap { $0.ring }.filter { $0.count.load(ordering: .relaxed) > 0 }
                    .map { "\($0.label)=\($0.count.load(ordering: .relaxed))" }.joined(separator: " ")
                Self.noteUnderruns(u - self.lastUnderruns, total: u, who: who); self.lastUnderruns = u
            }
            // Count of processing failures for monitoring and call devices (macOS performance drop notification).
            let o = Self.overloads.load(ordering: .relaxed)
            if o != self.lastOverloads {
                Self.note("overloads.log", "+\(o - self.lastOverloads)\t\(o)\t\(Self.overloadWho)")
                self.lastOverloads = o
                // If overloads persist, reload the software instrument to recover.
                // After memory pressure, instrument internals (verified with Addictive Keys) may remain corrupted,
                // and do not recover even after memory is freed (test 2026-12-11: rebuilding the engine did not fix it, reloading the instrument did)
                let now = Date()
                self.overloadTimes.append(now)
                self.overloadTimes.removeAll { now.timeIntervalSince($0) > 90 }   // 12s interval failed to catch intermittent pops (every 20s) after reloading while a large local LLM was loaded (2026-12-11).
                if self.overloadTimes.count >= 3, now.timeIntervalSince(self.lastReload) > 30,
                   SoftInstrument.shared.unit != nil, Self.overloadWho.hasPrefix("ears") {
                    self.overloadTimes.removeAll()
                    self.reloadInstrument("repeated overloads", settings, devices)
                }
            }
        }
        guard Self.debug else { return }
        let flags = self.flags
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Self.log("voiceIn=\(flags.tapFrames.load(ordering: .relaxed)) voiceOut=\(flags.renderFrames.load(ordering: .relaxed)) mon=\(flags.monFrames.load(ordering: .relaxed)) peak=\(flags.peak.load(ordering: .relaxed)) vpk=\(RenderFlags.take(flags.dbgVoice)) epk=\(RenderFlags.take(flags.dbgEars))")
        }
    }

    private var lastUnderruns = 0

    /// Append 'time, increment, total' to ~/Library/Logs/Looprix/underruns.log.
    static func noteUnderruns(_ d: Int, total: Int, who: String) { note("underruns.log", "+\(d)\t\(total)\t\(who)") }

    private var lastOverloads = 0
    private var overloadTimes: [Date] = []
    private var lastReload = Date.distantPast

    /// Reload software instruments and reconfigure engine (recovery from corrupted instruments).
    private func reloadInstrument(_ why: String, _ settings: LooprixSettings, _ devices: AudioDevices) {
        guard SoftInstrument.shared.unit != nil else { return }
        lastReload = Date()
        Self.note("recover.log", "reloading instrument (\(why))")
        stop()
        SoftInstrument.shared.reload { [weak self] in
            Self.note("recover.log", "instrument reload done")
            self?.scheduleRestart(settings, devices, "AU reloaded")
        }
    }
    static let overloads = Atomic<Int>(0)
    nonisolated(unsafe) static var overloadWho = ""
    nonisolated(unsafe) static var watchedDevices = Set<AudioDeviceID>()
    /// Count device processor overloads (kAudioDeviceProcessorOverload). Assign only once per device.
    static func watchOverload(_ dev: AudioDeviceID, _ name: String) {
        guard !watchedDevices.contains(dev) else { return }
        watchedDevices.insert(dev)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDeviceProcessorOverload,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(dev, &addr, DispatchQueue.main) { _, _ in
            overloads.add(1, ordering: .relaxed); overloadWho = name
        }
    }

    /// Append 'time, body' to ~/Library/Logs/Looprix/<file>.
    static func note(_ file: String, _ body: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Looprix")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(file)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "\(f.string(from: Date()))\t\(body)\n"
        log("\(file): \(body)")
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }

    private func scheduleRestart(_ s: LooprixSettings, _ d: AudioDevices, _ why: String = "?", line: Int = #line) {
        Self.log("restart requested: \(why) L\(line)")
        restartWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.restart(s, d) }
        restartWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
    }

    private func stop() {
        macTap.stop(); macTapOK = false
        inputs.forEach { $0.engine.stop() }
        outEngine?.stop(); monEngine?.stop()
        if let u = SoftInstrument.shared.unit, let e = u.engine { u.removeTap(onBus: 0); e.disconnectNodeOutput(u); e.detach(u) }
        VoiceChain.shared.detachAll()
        inputs = []; outEngine = nil; monEngine = nil
        auCallNode = nil; auEarNode = nil; macNode = nil; voiceMon = nil; voiceTap = nil; voiceCallNode = nil
        running = false
    }

    func restart(_ settings: LooprixSettings, _ devices: AudioDevices) {
        defer { Self.log("voice=\(voiceName ?? "-") inst=\(instrumentCount) out=\(outputName ?? "-") mon=\(monitorName ?? "-") running=\(running) err=\(errorText ?? "-")") }
        stop()
        errorText = nil
        monitorName = nil   // Re-insert in buildMonitor only when monitoring is possible.
        guard !micDenied else { return }
        let plan = makePlan(settings, devices)

        guard let out = AudioDevices.callDevice() else {
            outputName = nil
            errorText = String(localized: "Looprix driver not found")
            return
        }
        outputName = out.name

        do {
            try build(plan, settings, devices, out: out.id, skipVoiceFX: false)
        } catch {
            // Conversation mic effects may prevent startup. Try again without them (do not block conversation path).
            Self.log("start failed: \(error.localizedDescription) — retry without voice effects")
            stop()
            do { try build(plan, settings, devices, out: out.id, skipVoiceFX: true) }
            catch { errorText = error.localizedDescription; stop() }
        }
    }

    private func build(_ plan: Plan, _ settings: LooprixSettings, _ devices: AudioDevices,
                       out: AudioDeviceID, skipVoiceFX: Bool) throws {
        let oe = AVAudioEngine()
        try Self.setDevice(oe.outputNode.audioUnit, out)
        Self.setBufferFrames(out, 128)   // Lower volume when monitoring conversation mic, as call-side buffering adds latency.
        let monSources = try buildInputs(plan, devices, call: oe, skipVoiceFX: skipVoiceFX)
        attachMacAudio(settings, call: oe)
        let auHosted = try buildMonitor(monSources, au: plan.au, call: oe, callDevice: out)
        // When monitoring is impossible (default output is Looprix driver), play instruments directly via call engine.
        if let au = plan.au, !auHosted { attachAUDirect(au, call: oe) }
        attachOutputStage(oe)
        applyLive(LiveSettings.shared)
        try startEngines(oe)
    }

    /// Routing definitions (what connects where).
    private struct Plan {
        let voice: InputDevice?
        let voiceCh: Int
        /// Device UID → Instrument ch (1-indexed).
        let instByDev: [String: [Int]]
        /// Loaded software instruments (only when matching settings).
        let au: AVAudioUnit?
    }

    /// Determine based on current settings and connected devices. Updates menu state (conversation device, disconnected devices, instrument count).
    private func makePlan(_ settings: LooprixSettings, _ devices: AudioDevices) -> Plan {
        // Conversation input: Use built-in mic if selected device is missing.
        var voice = devices.inputs.first { $0.uid == settings.voiceDeviceUID }
        var voiceCh = settings.voiceChannel
        usingFallback = false
        if voice == nil {
            usingFallback = settings.voiceDeviceUID != nil
            voice = devices.inputs.first { $0.uid == "BuiltInMicrophoneDevice" } ?? devices.inputs.first
            voiceCh = 1
        }
        voiceName = voice?.name

        // Instruments: Group channels per device (skip disconnected devices).
        var instByDev: [String: [Int]] = [:]
        var missing: Set<String> = []
        if usingFallback, let u = settings.voiceDeviceUID { missing.insert(u) }
        for key in settings.instrumentChannels {
            let parts = key.split(separator: "#")
            guard parts.count == 2, let c = Int(parts[1]) else { continue }
            let uid = String(parts[0])
            if devices.inputs.contains(where: { $0.uid == uid }) { instByDev[uid, default: []].append(c) }
            else { missing.insert(uid) }
        }
        let names = AudioDevices.knownNames
        missingDevices = missing.map { names[$0] ?? $0 }.sorted()
        // Mac software instruments: Load if different from settings (reconfigure after loading).
        let soft = SoftInstrument.shared
        soft.sync(to: settings.softInstrumentID) { [weak self] in self?.scheduleRestart(settings, devices, "AU ready") }
        let au = soft.loadedID == settings.softInstrumentID ? soft.unit : nil
        instrumentCount = instByDev.values.reduce(0) { $0 + $1.count } + (au == nil ? 0 : 1)
        return Plan(voice: voice, voiceCh: voiceCh, instByDev: instByDev, au: au)
    }

    /// Create one input port per device, route conversation/instruments to call engine. Returns instrument monitoring ring.
    private func buildInputs(_ plan: Plan, _ devices: AudioDevices, call oe: AVAudioEngine, skipVoiceFX: Bool) throws -> [(RingBuffer, Double)] {
        let flags = self.flags
        let debug = Self.debug
        var uids = Set(plan.instByDev.keys)
        if let voice = plan.voice { uids.insert(voice.uid) }
        var monSources: [(RingBuffer, Double)] = []
        for uid in uids.sorted() {
            guard let dev = devices.inputs.first(where: { $0.uid == uid }) else { continue }
            let isVoice = uid == plan.voice?.uid
            let insts = plan.instByDev[uid] ?? []
            let vRing = isVoice ? RingBuffer(capacity: 48000, label: "voice mic→call") : nil
            let vmRing = isVoice ? RingBuffer(capacity: 8192, maxBuffered: 384, label: "voice mic→ears") : nil
            let iRing = insts.isEmpty ? nil : RingBuffer(capacity: 48000, label: "instrument in→call")
            // Minimize monitoring latency (max 384 frames ≒ 8ms).
            let mRing = insts.isEmpty ? nil : RingBuffer(capacity: 8192, maxBuffered: 384, label: "instrument in→ears")
            let di = try DeviceInput(device: dev.id, uid: uid, voiceCh: isVoice ? plan.voiceCh : nil, instChs: insts,
                                     voiceRing: vRing, instRing: iRing, monRing: mRing, flags: flags)
            if let vmRing { voiceMon = (vmRing, di.rate) }
            let fmt = AVAudioFormat(standardFormatWithSampleRate: di.rate, channels: 1)!
            if let vRing {
                let src = RingSource.mono(vRing, format: fmt) { p, n in
                    flags.renderFrames.add(n, ordering: .relaxed)
                    let g: Float = flags.muted.load(ordering: .relaxed) ? 0 : Float(bitPattern: flags.voiceGain.load(ordering: .relaxed))
                    if g != 1 { for i in 0..<n { p[i] *= g } }
                    let pk = RenderFlags.peak(p, n)
                    RenderFlags.bump(flags.pVoice, pk)
                    if debug { RenderFlags.bump(flags.dbgVoice, pk) }
                }
                oe.attach(src)
                // Voice processing: Route through inserted effects in order → to mixer. Bypass if off.
                var prev: AVAudioNode = src
                var prevCh: AVAudioChannelCount = 1
                for (u, ch) in VoiceChain.shared.unitsForEngine(rate: di.rate, skip: skipVoiceFX) {
                    if ch != prevCh {   // Convert mono ⇔ stereo using a mixer where necessary.
                        let conv = AVAudioMixerNode()
                        oe.attach(conv)
                        oe.connect(prev, to: conv, format: AVAudioFormat(standardFormatWithSampleRate: di.rate, channels: prevCh)!)
                        prev = conv
                    }
                    oe.attach(u)
                    oe.connect(prev, to: u, format: AVAudioFormat(standardFormatWithSampleRate: di.rate, channels: ch)!)
                    prev = u; prevCh = ch
                }
                // Place a bypass EQ at the end to copy 'processed voice' to the monitoring ring.
                // Mute call output via this EQ's mixer volume (do not mute monitoring path).
                let post = AVAudioUnitEQ(numberOfBands: 1)
                post.bands[0].bypass = true
                oe.attach(post)
                let postFmt = AVAudioFormat(standardFormatWithSampleRate: di.rate, channels: prevCh)!
                oe.connect(prev, to: post, format: postFmt)
                let gate = AVAudioMixerNode()
                oe.attach(gate)
                oe.connect(post, to: gate, format: postFmt)
                oe.connect(gate, to: oe.mainMixerNode, format: postFmt)
                voiceCallNode = gate
                if let vmRing {
                    let tap = VoicePostTap(ring: vmRing, flags: flags)
                    let st = tap.attach(to: post.audioUnit)
                    if st == noErr { voiceTap = tap } else { Self.log("voice post tap error \(st)") }
                }
                applyLive(LiveSettings.shared)
            }
            if let iRing {
                let src = RingSource.mono(iRing, format: fmt) { p, n in RenderFlags.bump(flags.pInst, RenderFlags.peak(p, n)) }
                oe.attach(src); oe.connect(src, to: oe.mainMixerNode, format: fmt)
            }
            if let mRing { monSources.append((mRing, di.rate)) }
            inputs.append(di)
        }
        return monSources
    }

    /// Mac audio: Tap → macRing → to call as stereo.
    private func attachMacAudio(_ settings: LooprixSettings, call oe: AVAudioEngine) {
        let flags = self.flags
        do {
            try macTap.start(excluding: settings.excludedBundleIDs, into: macRing)
            macExcludedCount = macTap.excludedCount
            let macFmt = AVAudioFormat(standardFormatWithSampleRate: macTap.sampleRate > 0 ? macTap.sampleRate : 48000, channels: 2)!
            let msrc = RingSource.stereo(macRing, format: macFmt) { p, n in RenderFlags.bump(flags.pMac, RenderFlags.peak(p, n)) }
            oe.attach(msrc)
            oe.connect(msrc, to: oe.mainMixerNode, format: macFmt)
            macNode = msrc
            macRing.reset()
            macTapOK = true
            Self.log("tap rate=\(macTap.sampleRate) excluded procs=\(macTap.excludedCount)")
        } catch {
            // Do not block conversation path even if Mac audio capture fails.
            macTapOK = false
            Self.log("tap error: \(error.localizedDescription)")
        }
    }

    /// Route instruments to monitoring (default output, buffer 128). Returns true if software instruments also play here.
    private func buildMonitor(_ monSources: [(RingBuffer, Double)], au: AVAudioUnit?,
                              call oe: AVAudioEngine, callDevice: AudioDeviceID) throws -> Bool {
        let voiceEars = voiceMon != nil && LiveSettings.shared.route("voice", .ears)
        guard !monSources.isEmpty || au != nil || voiceEars else { return false }
        let dev = SystemAudio.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
        guard dev != callDevice else { return false }   // Do not return to ears if default output is Looprix driver (prevents double audio).
        let me = AVAudioEngine()
        try Self.setDevice(me.outputNode.audioUnit, dev)
        Self.setBufferFrames(dev, 128)
        monitorName = AudioDevices.string(dev, kAudioObjectPropertyName)
        Self.watchOverload(dev, "ears (\(monitorName ?? "?"))")
        Self.watchOverload(callDevice, "call")
        let flags = self.flags
        for (ring, rate) in monSources {
            let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
            let src = RingSource.mono(ring, format: fmt) { _, n in flags.monFrames.add(n, ordering: .relaxed) }
            me.attach(src); me.connect(src, to: me.mainMixerNode, format: fmt)
        }
        // Route conversation mic to ears (only if enabled in table). Same voice as call, after gain and effects.
        if let (ring, rate) = voiceMon {
            let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
            let debug = Self.debug
            let src = RingSource.mono(ring, format: fmt) { p, n in if debug { RenderFlags.bump(flags.dbgEars, RenderFlags.peak(p, n)) } }
            me.attach(src); me.connect(src, to: me.mainMixerNode, format: fmt)
        }
        if let au { hostAU(au, in: me, copyTo: oe) }
        // For verification: Set monitoring volume to 0 when testing with built-in mic to prevent feedback.
        if ProcessInfo.processInfo.environment["LOOPRIX_MON_SILENT"] == "1" { me.mainMixerNode.outputVolume = 0 }
        monEngine = me
        return au != nil
    }

    /// Play software instruments via monitoring engine (low latency) and send a copy to call via ring.
    private func hostAU(_ au: AVAudioUnit, in me: AVAudioEngine, copyTo oe: AVAudioEngine) {
        let flags = self.flags
        let auRing = RingBuffer(capacity: 96000, maxBuffered: 9600, label: "soft instrument→call")
        let auFmt = au.outputFormat(forBus: 0)
        let tapMix = AVAudioMixerNode()
        me.attach(au); me.attach(tapMix)
        me.connect(au, to: tapMix, format: nil)
        me.connect(tapMix, to: me.mainMixerNode, format: nil)
        tapMix.outputVolume = instrumentOff ? 0 : 1; auGate = tapMix
        let sFmt = AVAudioFormat(standardFormatWithSampleRate: tapMix.outputFormat(forBus: 0).sampleRate, channels: 2)!
        let inter = Scratch(65536)
        tapMix.installTap(onBus: 0, bufferSize: 256, format: sFmt) { buf, _ in
            guard let d = buf.floatChannelData else { return }
            let n = min(Int(buf.frameLength), inter.count / 2)
            let r = buf.format.channelCount > 1 ? d[1] : d[0]
            for i in 0..<n { inter.p[2*i] = d[0][i]; inter.p[2*i+1] = r[i] }
            auRing.write(inter.p, n * 2)
        }
        let asrc = RingSource.stereo(auRing, format: sFmt) { p, n in RenderFlags.bump(flags.pInst, RenderFlags.peak(p, n)) }
        oe.attach(asrc); oe.connect(asrc, to: oe.mainMixerNode, format: sFmt)
        auCallNode = asrc; auEarNode = tapMix
        Self.log("AU in monitor engine fmt=\(auFmt)")
    }

    /// Play software instruments directly via call engine.
    private func attachAUDirect(_ au: AVAudioUnit, call oe: AVAudioEngine) {
        let flags = self.flags
        let gate = AVAudioMixerNode()
        oe.attach(au); oe.attach(gate)
        oe.connect(au, to: gate, format: nil); oe.connect(gate, to: oe.mainMixerNode, format: nil)
        gate.outputVolume = instrumentOff ? 0 : 1; auGate = gate
        auCallNode = gate
        au.installTap(onBus: 0, bufferSize: 512, format: nil) { buf, _ in
            guard let d = buf.floatChannelData else { return }
            RenderFlags.bump(flags.pInst, RenderFlags.peak(d[0], Int(buf.frameLength)))
        }
    }

    /// Limiter (caps sudden peaks at 0 dBFS) and meters before/after, just before call output.
    /// No limiter on monitoring path (prevents 2ms look-ahead latency; input is capped by IF limit).
    private func attachOutputStage(_ oe: AVAudioEngine) {
        let flags = self.flags
        let lim = AudioFX.insertLimiter(oe)
        oe.mainMixerNode.installTap(onBus: 0, bufferSize: 512, format: oe.mainMixerNode.outputFormat(forBus: 0)) { buf, _ in
            RenderFlags.bumpPeak(flags.pMix, buf)
        }
        lim.installTap(onBus: 0, bufferSize: 512, format: lim.outputFormat(forBus: 0)) { buf, _ in
            RenderFlags.bumpPeak(flags.pOut, buf)
        }
    }

    /// Start in order: Call → Monitoring → Input.
    private func startEngines(_ oe: AVAudioEngine) throws {
        quietUntil = Date().addingTimeInterval(1.5)
        oe.prepare(); try oe.start()
        if let monEngine { monEngine.prepare(); try monEngine.start() }
        for di in inputs { di.engine.prepare(); try di.engine.start() }
        outEngine = oe
        running = true
        Self.log("outHW=\(oe.outputNode.outputFormat(forBus: 0)) inputs=\(inputs.map(\.rate))")
    }

    /// Apply gain and 'voice processing' without reconfiguration.
    func applyLive(_ l: LiveSettings) {
        flags.voiceGain.store(Float(pow(10, l.voiceGainDB / 20)).bitPattern, ordering: .relaxed)
        VoiceChain.shared.applyBypass(master: l.voiceFX)
        applyRoutes(l)
    }

    /// Apply routing table changes without reconfiguration.
    private func applyRoutes(_ l: LiveSettings) {
        flags.voiceCall.store(l.route("voice", .call), ordering: .relaxed)
        flags.voiceEars.store(l.route("voice", .ears), ordering: .relaxed)
        for di in inputs {
            var cm: UInt64 = 0, em: UInt64 = 0
            for (k, c) in di.instChs.enumerated() where k < 64 {
                if l.route("inst:\(di.uid)#\(c)", .call) { cm |= 1 << UInt64(k) }
                if l.route("inst:\(di.uid)#\(c)", .ears) { em |= 1 << UInt64(k) }
            }
            di.masks.call.store(cm, ordering: .relaxed)
            di.masks.ears.store(em, ordering: .relaxed)
        }
        auCallNode?.volume = l.route("au", .call) ? 1 : 0
        auEarNode?.volume = l.route("au", .ears) ? 1 : 0
        macNode?.volume = l.route("mac", .call) ? 1 : 0
        voiceCallNode?.volume = l.route("voice", .call) ? 1 : 0
        Self.log("routes \(l.routes)")
    }

    /// On routing change: If conversation is routed to ears but monitoring engine is missing (not created without instruments), reconfigure to create it.
    func routesChanged(_ l: LiveSettings) {
        applyLive(l)
        if l.route("voice", .ears), monEngine == nil, voiceMon != nil, running { restartForRoutes?() }
    }

    /// For meters: Peaks since last read (conversation, instruments, Mac, mix, to call).
    func takeLevels() -> (voice: Float, inst: Float, mac: Float, mix: Float, out: Float) {
        (RenderFlags.take(flags.pVoice), RenderFlags.take(flags.pInst), RenderFlags.take(flags.pMac),
         RenderFlags.take(flags.pMix), RenderFlags.take(flags.pOut))
    }

    static func setDevice(_ unit: AudioUnit?, _ id: AudioDeviceID) throws {
        guard let unit else { throw NSError(domain: "Looprix", code: 1) }
        var d = id
        let st = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                      &d, UInt32(MemoryLayout<AudioDeviceID>.size))
        if st != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(st)) }
    }

    /// Reduce device I/O buffer to decrease instrument monitoring latency.
    static func setBufferFrames(_ id: AudioDeviceID, _ frames: UInt32) {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var f = frames
        AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &f)
    }
}
