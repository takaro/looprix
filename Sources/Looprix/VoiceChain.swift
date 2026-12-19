import AppKit
import AVFoundation
import CoreAudioKit

/// Effect chain for conversation mic (processed top-down).
/// Like instruments, plugins persist across engine reconfigurations to keep parameter values.
/// Reordering, adding, or deleting requires reconfiguration (onStructureChange); on/off and parameters apply in real-time.
final class VoiceChain: ObservableObject {
    static let shared = VoiceChain()

    struct Choice: Identifiable, Hashable {
        let id: String      // "type,subtype,manufacturer" (numeric)
        let name: String
        let maker: String
        let desc: AudioComponentDescription
        static func == (a: Choice, b: Choice) -> Bool { a.id == b.id }
        func hash(into h: inout Hasher) { h.combine(id) }
    }

    struct Slot: Identifiable, Equatable {
        let id: UUID
        let key: String
        let name: String
        let maker: String
        var enabled: Bool
        /// Reason for load failure or incompatible format.
        var problem: String?
    }

    @Published private(set) var slots: [Slot] = []
    /// Called when reconfiguration is needed (registered by AudioRouter).
    var onStructureChange: (() -> Void)?
    private var units: [UUID: AVAudioUnit] = [:]
    private var windows: [UUID: NSWindow] = [:]
    private var masterOn = true
    private let d = UserDefaults.standard
    private static let storeKey = "voiceChain"

    /// Effects installed on this Mac.
    static func available() -> [Choice] {
        let any = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: 0,
                                            componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0)
        return AVAudioUnitComponentManager.shared().components(matching: any)
            .map { Choice(id: SoftInstrument.key($0.audioComponentDescription), name: $0.name, maker: $0.manufacturerName, desc: $0.audioComponentDescription) }
            .sorted { ($0.maker, $0.name) < ($1.maker, $1.name) }
    }

    // MARK: Startup Loading

    /// Load saved chain. If empty, use 2-stage default (Gate + Comp → EQ) from CASTER Voice Radio.
    func load() {
        guard slots.isEmpty else { return }
        guard let saved = d.array(forKey: Self.storeKey) as? [[String: Any]] else { resetToDefault(); return }
        for e in saved {
            guard let key = e["key"] as? String else { continue }
            let slot = Slot(id: UUID(), key: key, name: e["name"] as? String ?? "?", maker: e["maker"] as? String ?? "",
                            enabled: e["enabled"] as? Bool ?? true)
            slots.append(slot)
            instantiate(slot, state: e["state"] as? [String: Any])
        }
        AudioRouter.log("voice chain: \(slots.map(\.name))")
        // For verification: Use LOOPRIX_TEST_FX="part|part" to append, and LOOPRIX_TEST_FX_WINDOW=1 to open all UIs.
        if let names = ProcessInfo.processInfo.environment["LOOPRIX_TEST_FX"] {
            let all = Self.available()
            for n in names.split(separator: "|") { if let c = all.first(where: { "\($0.maker): \($0.name)".contains(n) }) { add(c) } }
        }
        // For verification: Use LOOPRIX_TEST_OPS=1 to test button actions (reorder, off, remove) every 4s.
        if ProcessInfo.processInfo.environment["LOOPRIX_TEST_OPS"] == "1" {
            let names = { self.slots.map { "\($0.enabled ? "" : "(off)")\($0.name)" } }
            let steps: [(String, () -> Void)] = [
                ("move last up", { if let l = self.slots.last { self.move(l.id, by: -1) } }),
                ("disable first", { if let f = self.slots.first { self.setEnabled(f.id, false) } }),
                ("enable first", { if let f = self.slots.first { self.setEnabled(f.id, true) } }),
                ("remove last", { if let l = self.slots.last { self.remove(l.id) } }),
                ("reset", { self.resetToDefault() }),
            ]
            for (i, st) in steps.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(4 * (i + 1))) {
                    st.1(); AudioRouter.log("test op \(st.0): \(names())")
                }
            }
        }
        if ProcessInfo.processInfo.environment["LOOPRIX_TEST_FX_WINDOW"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { for s in self.slots { self.showWindow(s.id) } }
        }
    }

    /// Reset to first 2 stages (Apple Dynamics + EQ, Voice Radio values).
    func resetToDefault() {
        closeAllWindows()
        slots = []; units = [:]
        for u in AudioFX.voiceChain() {
            let desc = u.audioComponentDescription
            let name = u.auAudioUnit.audioUnitName ?? u.name
            let slot = Slot(id: UUID(), key: SoftInstrument.key(desc), name: name,
                            maker: u.auAudioUnit.manufacturerName ?? "Apple", enabled: true)
            slots.append(slot); units[slot.id] = u
        }
        applyBypass()
        save()
        onStructureChange?()
    }

    private func instantiate(_ slot: Slot, state: [String: Any]?) {
        guard let c = Self.available().first(where: { $0.id == slot.key }) else {
            setProblem(slot.id, String(localized: "Not installed on this Mac")); return
        }
        AVAudioUnit.instantiate(with: c.desc, options: []) { [weak self] au, err in
            DispatchQueue.main.async {
                guard let self, self.slots.contains(where: { $0.id == slot.id }) else { return }
                guard let au else {
                    self.setProblem(slot.id, err?.localizedDescription ?? "?")
                    AudioRouter.log("voice fx load error \(slot.name): \(err?.localizedDescription ?? "?")"); return
                }
                if let state { au.auAudioUnit.fullStateForDocument = state }
                self.units[slot.id] = au
                AudioRouter.log("voice fx loaded: \(c.maker) \(c.name)")
                self.applyBypass()
                self.onStructureChange?()
            }
        }
    }

    private func setProblem(_ id: UUID, _ p: String?) {
        guard let i = slots.firstIndex(where: { $0.id == id }), slots[i].problem != p else { return }
        slots[i].problem = p
    }

    // MARK: Editing (from UI)

    func add(_ c: Choice) {
        let slot = Slot(id: UUID(), key: c.id, name: c.name, maker: c.maker, enabled: true)
        slots.append(slot)
        save()
        instantiate(slot, state: nil)   // Reconfigure after loading.
    }

    func remove(_ id: UUID) {
        windows[id]?.close(); windows[id] = nil
        slots.removeAll { $0.id == id }
        units[id] = nil
        save()
        onStructureChange?()
    }

    func move(_ id: UUID, by delta: Int) {
        guard let i = slots.firstIndex(where: { $0.id == id }) else { return }
        let j = i + delta
        guard slots.indices.contains(j) else { return }
        slots.swapAt(i, j)
        save()
        onStructureChange?()
    }

    func setEnabled(_ id: UUID, _ on: Bool) {
        guard let i = slots.firstIndex(where: { $0.id == id }) else { return }
        slots[i].enabled = on
        applyBypass()
        save()
    }

    /// Apply 'Voice Processing' (master switch) and per-stage on/off in real-time.
    func applyBypass(master: Bool? = nil) {
        if let master { masterOn = master }
        for s in slots { units[s.id]?.auAudioUnit.shouldBypassEffect = !(masterOn && s.enabled) }
    }

    // MARK: Engine Integration (from AudioRouter)

    /// Loaded plugins in order. Taken on the main thread and handed to the audio build queue.
    func loadedUnits() -> [(id: UUID, unit: AVAudioUnit)] {
        slots.compactMap { s in units[s.id].map { (s.id, $0) } }
    }

    /// List of (plugin, channel count) in order. Use stereo if mono is unsupported; skip if both fail.
    /// skip: If previous startup failed with this, skip all and use only the conversation path.
    /// Runs on the audio build queue; what the settings window shows is updated on the main thread.
    static func unitsForEngine(_ loaded: [(id: UUID, unit: AVAudioUnit)], rate: Double,
                               skip: Bool = false) -> [(AVAudioUnit, AVAudioChannelCount)] {
        var out: [(AVAudioUnit, AVAudioChannelCount)] = []
        var problems: [(UUID, String?)] = []
        for (id, u) in loaded {
            if skip { problems.append((id, String(localized: "Skipped: the mic couldn't start with this effect chain"))); continue }
            if let ch = channels(u, rate: rate) { out.append((u, ch)); problems.append((id, nil)) }
            else { problems.append((id, String(localized: "Can't be used on a mono or stereo mic"))) }
        }
        DispatchQueue.main.async { for (id, p) in problems { shared.setProblem(id, p) } }
        return out
    }

    /// Test if plugin can actually be prepared as mono → stereo (some plugins' declarations are unreliable).
    private static func channels(_ u: AVAudioUnit, rate: Double) -> AVAudioChannelCount? {
        let au = u.auAudioUnit
        guard au.inputBusses.count > 0, au.outputBusses.count > 0 else { return nil }
        au.deallocateRenderResources()
        for ch: AVAudioChannelCount in [1, 2] {
            guard let f = AVAudioFormat(standardFormatWithSampleRate: rate, channels: ch) else { continue }
            do {
                try au.inputBusses[0].setFormat(f)
                try au.outputBusses[0].setFormat(f)
                try au.allocateRenderResources()
                au.deallocateRenderResources()
                return ch
            } catch {
                AudioRouter.log("voice fx \(au.audioUnitName ?? "?") \(ch)ch: \(error.localizedDescription)")
            }
        }
        return nil
    }

    // MARK: Saving (including parameter values)

    func save() {
        let list: [[String: Any]] = slots.map { s in
            var e: [String: Any] = ["key": s.key, "name": s.name, "maker": s.maker, "enabled": s.enabled]
            if let st = units[s.id]?.auAudioUnit.fullStateForDocument { e["state"] = st }
            return e
        }
        d.set(list, forKey: Self.storeKey)
    }

    // MARK: Plugin UI

    func showWindow(_ id: UUID) {
        guard let unit = units[id], let slot = slots.first(where: { $0.id == id }) else { return }
        if let w = windows[id] { w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        unit.auAudioUnit.requestViewController { [weak self] vc in
            DispatchQueue.main.async {
                guard let self else { return }
                let content: NSViewController
                if let vc { content = vc }
                else {   // Show parameter list for plugins without a custom UI.
                    let v = AUGenericView(audioUnit: unit.audioUnit)
                    v.showsExpertParameters = true
                    let c = NSViewController(); c.view = v; content = c
                }
                let w = NSWindow(contentViewController: content)
                w.title = "\(slot.name) — \(String(localized: "Voice Mic"))"
                w.isReleasedWhenClosed = false
                // Keep window instead of discarding on close to reuse it next time.
                // Apple AUs often return nil for custom UI on second request, reverting to parameter list.
                NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                    self?.save()
                }
                self.windows[id] = w
                AudioRouter.log("voice fx window: \(slot.name) own view=\(vc != nil) size=\(w.frame.size)")
                w.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    private func closeAllWindows() {
        for w in windows.values { w.close() }
        windows = [:]
    }

    /// For verification: Currently loaded plugins (ID → Plugin).
    func unit(_ id: UUID) -> AVAudioUnit? { units[id] }
}
