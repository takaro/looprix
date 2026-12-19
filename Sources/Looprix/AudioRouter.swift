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
///
/// Threads: the plan is made on the main thread; everything that touches an engine runs on `audioQ`, because Core Audio
/// can make those calls wait for seconds (AirPods switching) and the menu must keep working meanwhile.
/// The main thread never waits for `audioQ` (except briefly in `stopForQuit`). Results for the menu go back through `publish`.
final class AudioRouter: ObservableObject {
    static let shared = AudioRouter()

    /// Mute Mac software instruments (AU). Keeps them loaded but sets output volume to 0 for instant switching (⌃⌥I).
    @Published var instrumentOff = false {
        didSet { let v: Float = instrumentOff ? 0 : 1; audioQ.async { self.auGate?.outputVolume = v }; Self.log("instrumentOff=\(instrumentOff)") }
    }
    private let audioQ = DispatchQueue(label: "org.g-yu.looprix.audio", qos: .userInitiated)
    // From here to voiceCallNode, and macTap, inputs, outEngine, monEngine, fxUnits, hostedAU: touched only on audioQ.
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
    private var restartForInput: (() -> Void)?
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
    /// Plugins attached to the current engines (must be detached before the next build, as plugins cannot be shared).
    private var fxUnits: [AVAudioUnit] = []
    private var hostedAU: AVAudioUnit?
    private let flags = RenderFlags()
    private var inputs: [DeviceInput] = []
    private var outEngine: AVAudioEngine?
    private var monEngine: AVAudioEngine?
    private var bag = Set<AnyCancellable>()
    private var restartWork: DispatchWorkItem?
    /// Ignore 'configuration changed' notifications immediately after starting the engine (prevents infinite restart loops).
    /// Uptime in ns; .max while building. Read on whichever thread posts the notification.
    private let quietUntil = Atomic<UInt64>(0)
    /// Number of the newest restart. A build that is no longer the newest gives up early.
    private let newest = Atomic<Int>(0)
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
        restartForInput = { [weak self] in self?.scheduleRestart(settings, devices, "input format") }
        settings.objectWillChange.sink { [weak self] in self?.scheduleRestart(settings, devices) }.store(in: &bag)
        devices.$inputs.map { $0.map(\.uid) }.removeDuplicates().dropFirst().sink { [weak self] _ in self?.scheduleRestart(settings, devices) }.store(in: &bag)
        NotificationCenter.default.publisher(for: .AVAudioEngineConfigurationChange)
            .sink { [weak self] _ in
                guard let self, DispatchTime.now().uptimeNanoseconds > self.quietUntil.load(ordering: .relaxed) else { return }
                DispatchQueue.main.async { self.scheduleRestart(settings, devices, "engine configuration") }
            }.store(in: &bag)

        // External signal for reconfiguration (for verification and auto-recovery).
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("org.g-yu.looprix.rebuild"), object: nil, queue: .main) { [weak self] _ in
            Self.note("recover.log", "rebuild (external)"); self?.scheduleRestart(settings, devices, "rebuild")
        }
        // For verification of the watchdog: block the main thread for 8 s.
        dnc.addObserver(forName: .init("org.g-yu.looprix.testHang"), object: nil, queue: .main) { _ in
            Watchdog.step("test: blocking main thread for 8 s"); Thread.sleep(forTimeInterval: 8)
        }
        dnc.addObserver(forName: .init("org.g-yu.looprix.reloadAU"), object: nil, queue: .main) { [weak self] _ in
            self?.reloadInstrument("external", settings, devices)
        }

        // Refresh exclusion list when apps launch or terminate.
        var pa = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &pa, Self.listenerQueue) { [weak self] _, _ in
          DispatchQueue.main.async {
            guard let self else { return }
            let now = MacTap.processObjects(matching: settings.excludedBundleIDs).count
            if now != self.macExcludedCount { self.scheduleRestart(settings, devices) }
          }
        }
        // Rebuild when the default output (monitoring) or the default input changes.
        for sel in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice] {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                               mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, Self.listenerQueue) { [weak self] _, _ in
                guard let self, self.defaultsMoved() else { return }
                self.stopBeforeFollowing()
                DispatchQueue.main.async {
                    // Revert to physical device if changed to a virtual one (will trigger this again upon revert).
                    if SystemAudio.fixOutputIfVirtual() { return }
                    self.scheduleRestart(settings, devices, "default device")
                }
            }
        }

        // Close conflicting apps and set default I/O for Looprix.
        if let bh = AudioDevices.callDevice() {
            SystemAudio.takeOver(looprixOutput: bh.id)
            looprixOutputID = bh.id
        }
        _ = defaultsMoved()   // Remember where things stand now.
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
            .sink { [weak self] _ in
                self?.armQuitLimit()   // Quits that do not come from the menu (Apple events, logout) need the limit too.
                SoftInstrument.shared.saveState(); VoiceChain.shared.save(); SystemAudio.restore(looprixOutput: self?.looprixOutputID)
                self?.stopForQuit()
            }.store(in: &bag)
        // Restore settings before exiting on kill (SIGTERM) or logout.
        signal(SIGTERM, SIG_IGN)
        let sig = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sig.setEventHandler { [weak self] in self?.armQuitLimit(); NSApp.terminate(nil) }
        sig.resume(); termSource = sig
        startTimers(settings, devices)
        SampleRateKeeper.shared.start(settings) { [weak self] in self?.scheduleRestart(settings, devices, "sample rate") }
        VoiceChain.shared.onStructureChange = { [weak self] in self?.scheduleRestart(settings, devices, "voice chain") }
        VoiceChain.shared.load()

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: restart(settings, devices)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                Watchdog.step("microphone permission answered: \(ok ? "allowed" : "denied")")
                DispatchQueue.main.async { self.micDenied = !ok; if ok { self.restart(settings, devices) } }
            }
        default: micDenied = true
        }
        Watchdog.step("microphone permission: \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue) (3 = allowed, 0 = not asked yet)")
    }

    /// Monitors for DAW double-audio every 2 seconds. Logs audio levels every second if LOOPRIX_DEBUG is on.
    private func startTimers(_ settings: LooprixSettings, _ devices: AudioDevices) {
        dawTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = self.instrumentCount > 0 && self.running
                ? MacTap.dawsUsingInput(excluding: settings.excludedBundleIDs) : []
            if now != self.doublingDAWs { self.doublingDAWs = now; Self.log("doubling DAWs: \(now)") }
            ZoomGuide.check()
            // Record count of audio underruns (pops). Also logs free memory ratio to correlate with memory pressure.
            let u = RingBuffer.underruns.load(ordering: .relaxed)
            if u != self.lastUnderruns {
                let who = RingBuffer.live.filter { $0.count.load(ordering: .relaxed) > 0 }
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
        // Drop builds already lined up: they would attach the instrument that is about to be replaced.
        restartWork?.cancel()
        newest.add(1, ordering: .relaxed)
        audioQ.async { [weak self] in
            self?.teardown()
            DispatchQueue.main.async {
                guard let self else { return }
                // The instrument may have been turned off meanwhile; the paths still have to come back.
                guard SoftInstrument.shared.unit != nil else { self.scheduleRestart(settings, devices, "AU gone"); return }
                SoftInstrument.shared.reload { [weak self] in
                    Self.note("recover.log", "instrument reload done")
                    self?.scheduleRestart(settings, devices, "AU reloaded")
                }
            }
        }
    }
    /// Core Audio listeners never run on the main queue. Core Audio delivers some changes with a synchronous
    /// dispatch from its IO thread; if the main thread is meanwhile tearing down an engine (which waits for that
    /// IO thread), both wait forever. Listeners hop to main asynchronously instead.
    static let listenerQueue = DispatchQueue(label: "org.g-yu.looprix.listeners")
    static let overloads = Atomic<Int>(0)
    nonisolated(unsafe) static var overloadWho = ""
    nonisolated(unsafe) static var watchedDevices = Set<AudioDeviceID>()
    /// Count device processor overloads (kAudioDeviceProcessorOverload). Assign only once per device.
    static func watchOverload(_ dev: AudioDeviceID, _ name: String) {
        guard !watchedDevices.contains(dev) else { return }
        watchedDevices.insert(dev)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDeviceProcessorOverload,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(dev, &addr, listenerQueue) { _, _ in
            overloads.add(1, ordering: .relaxed)
            DispatchQueue.main.async { overloadWho = name }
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

    /// Main thread only. attempt: how many tries in a row have failed (0 = something changed, not a retry).
    private func scheduleRestart(_ s: LooprixSettings, _ d: AudioDevices, _ why: String = "?",
                                 after delay: Double = 0.4, attempt: Int = 0, line: Int = #line) {
        Self.log("restart requested: \(why) L\(line)")
        restartWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.restart(s, d, attempt: attempt) }
        restartWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    /// See Watchdog.armQuitLimit.
    func armQuitLimit() {
        let out = looprixOutputID
        Watchdog.armQuitLimit { SystemAudio.restore(looprixOutput: out) }
    }

    /// Default output and input at the last notice, so that a repeated notice does not interrupt the audio.
    private let lastDefaults = Mutex<[AudioDeviceID]>([])

    private func defaultsMoved() -> Bool {
        let now = [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice].map(SystemAudio.defaultDevice)
        return lastDefaults.withLock { last in defer { last = now }; return last != now }
    }

    /// A running AVAudioEngine moves to the new default device by itself within 0.1-0.3 s, even when its device was set
    /// explicitly. With AirPods that opens their microphone, which puts them in call mode for a moment: music gets loud,
    /// drops out, and comes back. A stopped engine opens nothing, so stop first and let the rebuild start fresh ones.
    private func stopBeforeFollowing() {
        _ = newest.add(1, ordering: .relaxed)   // Ends a build that is waiting for devices, so audioQ is free at once.
        audioQ.async { self.stopAudio() }
    }

    /// Stop all audio before the process exits. exit() unloads plugins, and one that is still rendering then crashes.
    /// The only place the main thread waits for audioQ, and for 2 s at most.
    private func stopForQuit() {
        _ = newest.add(1, ordering: .relaxed)   // Cancels builds that are waiting or queued.
        let done = DispatchSemaphore(value: 0)
        audioQ.async {
            self.macTap.stop()
            self.stopAudio()
            done.signal()
        }
        let ok = done.wait(timeout: .now() + 2) == .success
        Watchdog.step(ok ? "audio stopped for quit" : "audio did not stop within 2 s of quitting")
    }

    /// Stop inputs and engines, keeping the objects (audioQ).
    private func stopAudio() {
        for di in inputs { di.stop() }
        // A broken engine may raise even here; whatever happens, let go of it.
        for e in [outEngine, monEngine].compactMap({ $0 }) { _ = try? guarded("stop") { e.stop() } }
    }

    /// Take everything down (audioQ).
    private func teardown() {
        macTap.stop()
        stopAudio()
        if let u = hostedAU { _ = try? guarded("remove tap") { u.removeTap(onBus: 0) } }
        for u in fxUnits + [hostedAU].compactMap({ $0 }) {
            guard let e = u.engine else { continue }
            do { try guarded("detach") { e.disconnectNodeInput(u); e.disconnectNodeOutput(u); e.detach(u) } }
            catch { Watchdog.step("plugin detach failed: \(error.localizedDescription)") }
        }
        fxUnits = []; hostedAU = nil
        inputs = []; outEngine = nil; monEngine = nil
        auCallNode = nil; auEarNode = nil; macNode = nil; voiceMon = nil; voiceTap = nil; voiceCallNode = nil
    }

    /// What a build came to, for the menu.
    private struct Status {
        var running = false
        var outputName: String?
        var monitorName: String?
        var errorText: String?
        var macExcluded: Int?   // nil = Mac audio is not captured.
    }

    private func publish(_ s: Status) {
        DispatchQueue.main.async {
            self.running = s.running
            self.outputName = s.outputName
            self.monitorName = s.monitorName
            self.errorText = s.errorText
            self.macTapOK = s.macExcluded != nil
            if let n = s.macExcluded { self.macExcludedCount = n }
            self.applyLive(LiveSettings.shared)   // Anything changed while building.
        }
    }

    /// Seconds before the next try after `attempt` failures in a row.
    private static func retryDelay(_ attempt: Int) -> Double { [0.5, 1, 2, 4, 8, 15][min(attempt, 5)] }

    /// Main thread only: decide what to build, then build it on audioQ.
    private func restart(_ settings: LooprixSettings, _ devices: AudioDevices, attempt: Int = 0) {
        let id = newest.add(1, ordering: .relaxed).newValue
        guard !micDenied else { audioQ.async { self.teardown(); self.publish(Status()) }; return }
        let plan = makePlan(settings, devices)
        applyLive(LiveSettings.shared)
        audioQ.async { [weak self] in
            guard let self, self.isNewest(id) else { return }
            // Watch for a build that never returns.
            let stuck = DispatchWorkItem { Watchdog.audioBuildStuck(15) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: stuck)
            defer { stuck.cancel() }
            self.run(plan, id: id, attempt: attempt) { why in
                let delay = Self.retryDelay(attempt)
                Watchdog.step("retry \(attempt + 1) in \(delay) s: \(why)")
                DispatchQueue.main.async {
                    guard self.isNewest(id) else { return }
                    self.scheduleRestart(settings, devices, "retry", after: delay, attempt: attempt + 1)
                }
            }
        }
    }

    private func isNewest(_ id: Int) -> Bool { newest.load(ordering: .relaxed) == id }

    /// One build from start to finish (audioQ). `retry` asks for another try later.
    private func run(_ plan: Plan, id: Int, attempt: Int, retry: @escaping (String) -> Void) {
        // The old paths keep playing while waiting, unless the default device moved (stopBeforeFollowing).
        let waited = DeviceSettle.wait(plan.devices.map(\.id)) { !self.isNewest(id) }
        guard isNewest(id) else { return }
        let t0 = Date()
        var st = Status()
        // Building makes engines announce configuration changes of their own; checkAlive covers the real ones.
        quietUntil.store(.max, ordering: .relaxed)
        defer {
            quietUntil.store(DispatchTime.now().uptimeNanoseconds + 1_500_000_000, ordering: .relaxed)
            publish(st)
            Watchdog.step(String(format: "paths built in %.2f s (waited %.1f s): voice=%@ inst=%d out=%@ ears=%@ macAudio=%@ running=%@ err=%@",
                                 Date().timeIntervalSince(t0), waited, plan.voice?.name ?? "-", plan.instCount, st.outputName ?? "-",
                                 st.monitorName ?? "-", st.macExcluded != nil ? "on" : "off", st.running ? "yes" : "no", st.errorText ?? "-"))
        }
        teardown()
        guard let out = AudioDevices.callDevice() else {
            st.errorText = String(localized: "Looprix driver not found")
            return
        }
        st.outputName = out.name
        do {
            do { try build(plan, out: out.id, skipVoiceFX: false, &st) }
            // Usually a device in the middle of a change. Try again as is first, so the effects are not dropped for nothing.
            catch where attempt < 2 { throw error }
            catch {
                // Conversation mic effects may prevent startup. Try again without them (do not block conversation path).
                Watchdog.step("start failed: \(error.localizedDescription) — retry without voice effects")
                teardown()
                try build(plan, out: out.id, skipVoiceFX: true, &st)
            }
            st.running = true
            checkAlive(id, attempt: attempt, retry)
        } catch {
            teardown()
            st = Status(outputName: out.name, errorText: error.localizedDescription)
            retry(error.localizedDescription)
        }
    }

    /// An engine stops by itself when its device changes format, and notices just after a start are ignored.
    /// Look once more after that, so the paths are never left silently stopped.
    private func checkAlive(_ id: Int, attempt: Int, _ retry: @escaping (String) -> Void) {
        audioQ.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.isNewest(id) else { return }
            let alive = [self.outEngine, self.monEngine].allSatisfy { $0?.isRunning ?? true } && self.inputs.allSatisfy(\.isRunning)
            guard !alive, attempt < 6 else { return }
            retry("an engine stopped after starting")
        }
    }

    private func build(_ plan: Plan, out: AudioDeviceID, skipVoiceFX: Bool, _ st: inout Status) throws {
        let oe = AVAudioEngine()
        outEngine = oe
        try Self.setDevice(try guarded("open output") { oe.outputNode }.audioUnit, out)
        _ = try guarded("open call mixer") { oe.mainMixerNode }   // The first access also connects it to the output.
        Self.setBufferFrames(out, 128)   // Lower volume when monitoring conversation mic, as call-side buffering adds latency.
        let monSources = try buildInputs(plan, call: oe, skipVoiceFX: skipVoiceFX)
        st.macExcluded = attachMacAudio(plan, call: oe)
        let auHosted = try buildMonitor(monSources, plan, call: oe, callDevice: out, &st)
        // When monitoring is impossible (default output is Looprix driver), play instruments directly via call engine.
        if let au = plan.au, !auHosted { try attachAUDirect(au, off: plan.instrumentOff, call: oe) }
        try attachOutputStage(oe)
        applyRoutes(plan.routes)
        try startEngines(oe)
    }

    /// Routing definitions (what connects where). A copy of everything a build needs, so audioQ never reads main-thread state.
    private struct Plan {
        let devices: [InputDevice]
        let excluded: Set<String>
        let routes: RouteTable
        let fx: [(id: UUID, unit: AVAudioUnit)]
        let instrumentOff: Bool
        let instCount: Int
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
        var used = Set(instByDev.keys)
        if let voice { used.insert(voice.uid) }
        return Plan(devices: devices.inputs.filter { used.contains($0.uid) }.sorted { $0.uid < $1.uid },
                    excluded: settings.excludedBundleIDs, routes: RouteTable(routes: LiveSettings.shared.routes),
                    fx: VoiceChain.shared.loadedUnits(), instrumentOff: instrumentOff, instCount: instrumentCount,
                    voice: voice, voiceCh: voiceCh, instByDev: instByDev, au: au)
    }

    /// Create one input port per device, route conversation/instruments to call engine. Returns instrument monitoring ring.
    private func buildInputs(_ plan: Plan, call oe: AVAudioEngine, skipVoiceFX: Bool) throws -> [(RingBuffer, Double)] {
        let flags = self.flags
        let debug = Self.debug
        var monSources: [(RingBuffer, Double)] = []
        for dev in plan.devices {
            let uid = dev.uid
            let isVoice = uid == plan.voice?.uid
            let insts = plan.instByDev[uid] ?? []
            let vRing = isVoice ? RingBuffer(capacity: 48000, label: "voice mic→call") : nil
            let vmRing = isVoice ? RingBuffer(capacity: 8192, maxBuffered: 384, label: "voice mic→ears") : nil
            let iRing = insts.isEmpty ? nil : RingBuffer(capacity: 48000, label: "instrument in→call")
            // Minimize monitoring latency (max 384 frames ≒ 8ms).
            let mRing = insts.isEmpty ? nil : RingBuffer(capacity: 8192, maxBuffered: 384, label: "instrument in→ears")
            let di = try DeviceInput(device: dev.id, uid: uid, voiceCh: isVoice ? plan.voiceCh : nil, instChs: insts,
                                     voiceRing: vRing, instRing: iRing, monRing: mRing, flags: flags) { [weak self] in
                DispatchQueue.main.async { self?.restartForInput?() }
            }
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
                for (u, ch) in VoiceChain.unitsForEngine(plan.fx, rate: di.rate, skip: skipVoiceFX) {
                    if ch != prevCh {   // Convert mono ⇔ stereo using a mixer where necessary.
                        let conv = AVAudioMixerNode()
                        oe.attach(conv)
                        try oe.link(prev, to: conv, format: AVAudioFormat(standardFormatWithSampleRate: di.rate, channels: prevCh)!)
                        prev = conv
                    }
                    fxUnits.append(u)
                    try guarded("attach effect") { oe.attach(u) }
                    try oe.link(prev, to: u, format: AVAudioFormat(standardFormatWithSampleRate: di.rate, channels: ch)!)
                    prev = u; prevCh = ch
                }
                // Place a bypass EQ at the end to copy 'processed voice' to the monitoring ring.
                // Mute call output via this EQ's mixer volume (do not mute monitoring path).
                let post = AVAudioUnitEQ(numberOfBands: 1)
                post.bands[0].bypass = true
                oe.attach(post)
                let postFmt = AVAudioFormat(standardFormatWithSampleRate: di.rate, channels: prevCh)!
                try oe.link(prev, to: post, format: postFmt)
                let gate = AVAudioMixerNode()
                oe.attach(gate)
                try oe.link(post, to: gate, format: postFmt)
                try oe.link(gate, to: oe.mainMixerNode, format: postFmt)
                voiceCallNode = gate
                if let vmRing {
                    let tap = VoicePostTap(ring: vmRing, flags: flags)
                    let st = tap.attach(to: post.audioUnit)
                    if st == noErr { voiceTap = tap } else { Self.log("voice post tap error \(st)") }
                }
            }
            if let iRing {
                let src = RingSource.mono(iRing, format: fmt) { p, n in RenderFlags.bump(flags.pInst, RenderFlags.peak(p, n)) }
                oe.attach(src); try oe.link(src, to: oe.mainMixerNode, format: fmt)
            }
            if let mRing { monSources.append((mRing, di.rate)) }
            inputs.append(di)
        }
        return monSources
    }

    /// Mac audio: Tap → macRing → to call as stereo.
    /// Returns the number of excluded processes, or nil if the capture failed.
    private func attachMacAudio(_ plan: Plan, call oe: AVAudioEngine) -> Int? {
        let flags = self.flags
        do {
            try macTap.start(excluding: plan.excluded, into: macRing)
            let macFmt = AVAudioFormat(standardFormatWithSampleRate: macTap.sampleRate > 0 ? macTap.sampleRate : 48000, channels: 2)!
            let msrc = RingSource.stereo(macRing, format: macFmt) { p, n in RenderFlags.bump(flags.pMac, RenderFlags.peak(p, n)) }
            oe.attach(msrc)
            try oe.link(msrc, to: oe.mainMixerNode, format: macFmt)
            macNode = msrc
            macRing.reset()
            Self.log("tap rate=\(macTap.sampleRate) excluded procs=\(macTap.excludedCount)")
            return macTap.excludedCount
        } catch {
            // Do not block conversation path even if Mac audio capture fails.
            Watchdog.step("Mac audio capture failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// Route instruments to monitoring (default output, buffer 128). Returns true if software instruments also play here.
    private func buildMonitor(_ monSources: [(RingBuffer, Double)], _ plan: Plan, call oe: AVAudioEngine,
                              callDevice: AudioDeviceID, _ st: inout Status) throws -> Bool {
        let voiceEars = voiceMon != nil && plan.routes.route("voice", .ears)
        guard !monSources.isEmpty || plan.au != nil || voiceEars else { return false }
        let dev = SystemAudio.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
        guard dev != callDevice else { return false }   // Do not return to ears if default output is Looprix driver (prevents double audio).
        let me = AVAudioEngine()
        monEngine = me
        try Self.setDevice(try guarded("open ears") { me.outputNode }.audioUnit, dev)
        _ = try guarded("open ears mixer") { me.mainMixerNode }
        Self.setBufferFrames(dev, 128)
        st.monitorName = AudioDevices.string(dev, kAudioObjectPropertyName)
        Self.watchOverload(dev, "ears (\(st.monitorName ?? "?"))")
        Self.watchOverload(callDevice, "call")
        let flags = self.flags
        for (ring, rate) in monSources {
            let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
            let src = RingSource.mono(ring, format: fmt) { _, n in flags.monFrames.add(n, ordering: .relaxed) }
            me.attach(src); try me.link(src, to: me.mainMixerNode, format: fmt)
        }
        // Route conversation mic to ears (only if enabled in table). Same voice as call, after gain and effects.
        if let (ring, rate) = voiceMon {
            let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
            let debug = Self.debug
            let src = RingSource.mono(ring, format: fmt) { p, n in if debug { RenderFlags.bump(flags.dbgEars, RenderFlags.peak(p, n)) } }
            me.attach(src); try me.link(src, to: me.mainMixerNode, format: fmt)
        }
        if let au = plan.au { try hostAU(au, off: plan.instrumentOff, in: me, copyTo: oe) }
        // For verification: Set monitoring volume to 0 when testing with built-in mic to prevent feedback.
        if ProcessInfo.processInfo.environment["LOOPRIX_MON_SILENT"] == "1" { me.mainMixerNode.outputVolume = 0 }
        return plan.au != nil
    }

    /// Play software instruments via monitoring engine (low latency) and send a copy to call via ring.
    private func hostAU(_ au: AVAudioUnit, off: Bool, in me: AVAudioEngine, copyTo oe: AVAudioEngine) throws {
        let flags = self.flags
        let auRing = RingBuffer(capacity: 96000, maxBuffered: 9600, label: "soft instrument→call")
        let auFmt = au.outputFormat(forBus: 0)
        let tapMix = AVAudioMixerNode()
        hostedAU = au
        try guarded("attach instrument") { me.attach(au) }
        me.attach(tapMix)
        try me.link(au, to: tapMix, format: nil)
        try me.link(tapMix, to: me.mainMixerNode, format: nil)
        tapMix.outputVolume = off ? 0 : 1; auGate = tapMix
        let sFmt = AVAudioFormat(standardFormatWithSampleRate: tapMix.outputFormat(forBus: 0).sampleRate, channels: 2)!
        let inter = Scratch(65536)
        try tapMix.tap(256, sFmt) { buf, _ in
            guard let d = buf.floatChannelData else { return }
            let n = min(Int(buf.frameLength), inter.count / 2)
            let r = buf.format.channelCount > 1 ? d[1] : d[0]
            for i in 0..<n { inter.p[2*i] = d[0][i]; inter.p[2*i+1] = r[i] }
            auRing.write(inter.p, n * 2)
        }
        let asrc = RingSource.stereo(auRing, format: sFmt) { p, n in RenderFlags.bump(flags.pInst, RenderFlags.peak(p, n)) }
        oe.attach(asrc); try oe.link(asrc, to: oe.mainMixerNode, format: sFmt)
        auCallNode = asrc; auEarNode = tapMix
        Self.log("AU in monitor engine fmt=\(auFmt)")
    }

    /// Play software instruments directly via call engine.
    private func attachAUDirect(_ au: AVAudioUnit, off: Bool, call oe: AVAudioEngine) throws {
        let flags = self.flags
        let gate = AVAudioMixerNode()
        hostedAU = au
        try guarded("attach instrument") { oe.attach(au) }
        oe.attach(gate)
        try oe.link(au, to: gate, format: nil); try oe.link(gate, to: oe.mainMixerNode, format: nil)
        gate.outputVolume = off ? 0 : 1; auGate = gate
        auCallNode = gate
        try au.tap(512, nil) { buf, _ in
            guard let d = buf.floatChannelData else { return }
            RenderFlags.bump(flags.pInst, RenderFlags.peak(d[0], Int(buf.frameLength)))
        }
    }

    /// Limiter (caps sudden peaks at 0 dBFS) and meters before/after, just before call output.
    /// No limiter on monitoring path (prevents 2ms look-ahead latency; input is capped by IF limit).
    private func attachOutputStage(_ oe: AVAudioEngine) throws {
        let flags = self.flags
        let lim = try AudioFX.insertLimiter(oe)
        try oe.mainMixerNode.tap(512, oe.mainMixerNode.outputFormat(forBus: 0)) { buf, _ in
            RenderFlags.bumpPeak(flags.pMix, buf)
        }
        try lim.tap(512, lim.outputFormat(forBus: 0)) { buf, _ in
            RenderFlags.bumpPeak(flags.pOut, buf)
        }
    }

    /// Start in order: Call → Monitoring → Input.
    private func startEngines(_ oe: AVAudioEngine) throws {
        try oe.launch("call")
        if let monEngine { try monEngine.launch("ears") }
        for di in inputs { try di.start() }
        Self.log("outHW=\(oe.outputNode.outputFormat(forBus: 0)) inputs=\(inputs.map(\.rate))")
    }

    /// Apply gain and 'voice processing' without reconfiguration.
    func applyLive(_ l: LiveSettings) {
        flags.voiceGain.store(Float(pow(10, l.voiceGainDB / 20)).bitPattern, ordering: .relaxed)
        VoiceChain.shared.applyBypass(master: l.voiceFX)
        let t = RouteTable(routes: l.routes)
        audioQ.async { self.applyRoutes(t) }
    }

    /// Apply routing table changes without reconfiguration (audioQ).
    private func applyRoutes(_ l: RouteTable) {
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
        guard l.route("voice", .ears) else { return }
        audioQ.async {
            guard self.monEngine == nil, self.voiceMon != nil, self.outEngine != nil else { return }
            DispatchQueue.main.async { self.restartForRoutes?() }
        }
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
