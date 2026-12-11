import AppKit
import AVFoundation
import CoreAudioKit
import CoreMIDI

/// Manages a single Mac software instrument (AudioUnit MusicDevice).
/// Persists instrument across engine reconfigurations to keep timbre settings. Connects all MIDI keyboards and follows plug/unplug events.
final class SoftInstrument: ObservableObject {
    static let shared = SoftInstrument()

    /// Selectable instruments (MusicDevices installed on this Mac).
    struct Choice: Identifiable, Hashable {
        let id: String      // "type,subtype,manufacturer" (numeric)
        let name: String
        let maker: String
        let desc: AudioComponentDescription
        static func == (a: Choice, b: Choice) -> Bool { a.id == b.id }
        func hash(into h: inout Hasher) { h.combine(id) }
    }

    @Published private(set) var unit: AVAudioUnit?
    @Published private(set) var loadedID: String?
    @Published private(set) var name: String?
    @Published private(set) var midiSources: [String] = []
    @Published private(set) var loadError: String?
    private var loadingID: String?
    private var window: NSWindow?

    static func key(_ d: AudioComponentDescription) -> String {
        "\(d.componentType),\(d.componentSubType),\(d.componentManufacturer)"
    }

    static func available() -> [Choice] {
        let any = AudioComponentDescription(componentType: kAudioUnitType_MusicDevice, componentSubType: 0,
                                            componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0)
        return AVAudioUnitComponentManager.shared().components(matching: any)
            .map { Choice(id: key($0.audioComponentDescription), name: $0.name, maker: $0.manufacturerName, desc: $0.audioComponentDescription) }
            .sorted { ($0.maker, $0.name) < ($1.maker, $1.name) }
    }

    /// Reload if different from settings. Calls onReady (engine reconfiguration) after loading.
    func sync(to id: String?, onReady: @escaping () -> Void) {
        guard id != loadedID else { return }
        guard let id else { saveState(); unload(); return }
        guard id != loadingID else { return }
        guard let choice = Self.available().first(where: { $0.id == id }) else {
            loadError = String(localized: "The selected software instrument is not installed"); return
        }
        saveState(); unload()
        loadingID = id; loadError = nil
        AVAudioUnit.instantiate(with: choice.desc, options: []) { [weak self] au, err in
            DispatchQueue.main.async {
                guard let self, self.loadingID == id else { return }
                self.loadingID = nil
                guard let au else {
                    self.loadError = err?.localizedDescription ?? "?"
                    AudioRouter.log("AU load error: \(self.loadError!)"); return
                }
                if let st = UserDefaults.standard.dictionary(forKey: "auState-\(id)") { au.auAudioUnit.fullStateForDocument = st }
                self.unit = au; self.loadedID = id; self.name = choice.name
                AudioRouter.log("AU loaded: \(choice.maker) \(choice.name)")
                self.startMIDI()
                onReady()
                // For verification: If LOOPRIX_SHOW_AU=1, open instrument UI upon loading.
                if ProcessInfo.processInfo.environment["LOOPRIX_SHOW_AU"] == "1" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.showWindow() }
                }
            }
        }
    }

    /// Reload the same instrument (rebuild corrupted internals). Must be detached from engine before calling.
    func reload(onReady: @escaping () -> Void) {
        guard let id = loadedID else { return }
        saveState(); unload()
        sync(to: id, onReady: onReady)
    }

    private func unload() {
        window?.close(); window = nil
        unit = nil; loadedID = nil; name = nil
    }

    /// Save state (e.g., timbre) to persist across launches.
    func saveState() {
        guard let unit, let id = loadedID, let st = unit.auAudioUnit.fullStateForDocument else { return }
        UserDefaults.standard.set(st, forKey: "auState-\(id)")
    }

    // MARK: Instrument UI

    func showWindow() {
        guard let unit else { return }
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        unit.auAudioUnit.requestViewController { [weak self] vc in
            DispatchQueue.main.async {
                guard let self else { return }
                let content: NSViewController
                if let vc { content = vc }
                else {   // Show parameter list for instruments without a custom UI.
                    let v = AUGenericView(audioUnit: unit.audioUnit)
                    v.showsExpertParameters = true
                    let c = NSViewController(); c.view = v; content = c
                }
                let w = NSWindow(contentViewController: content)
                w.title = self.name ?? "Instrument"
                w.isReleasedWhenClosed = false
                NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                    self?.saveState()
                }
                self.window = w
                AudioRouter.log("AU window: own view=\(vc != nil) size=\(w.frame.size)")
                w.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    // MARK: MIDI (All connected inputs. Auto-reconnect on plug/unplug).

    private var client = MIDIClientRef()
    private var port = MIDIPortRef()
    private var connected: [MIDIUniqueID: MIDIEndpointRef] = [:]

    private func startMIDI() {
        guard client == 0 else { reconnectMIDI(); return }
        MIDIClientCreateWithBlock("Looprix" as CFString, &client) { [weak self] msg in
            if msg.pointee.messageID == .msgSetupChanged {
                DispatchQueue.main.async { self?.reconnectMIDI() }
            }
        }
        MIDIInputPortCreateWithBlock(client, "Looprix In" as CFString, &port) { [weak self] list, _ in
            self?.receive(list)
        }
        reconnectMIDI()
    }

    private func reconnectMIDI() {
        var now: [MIDIUniqueID: MIDIEndpointRef] = [:]
        var names: [String] = []
        for i in 0..<MIDIGetNumberOfSources() {
            let src = MIDIGetSource(i)
            var uid: MIDIUniqueID = 0
            MIDIObjectGetIntegerProperty(src, kMIDIPropertyUniqueID, &uid)
            var offline: Int32 = 0
            MIDIObjectGetIntegerProperty(src, kMIDIPropertyOffline, &offline)
            if offline != 0 { continue }
            now[uid] = src
            var cf: Unmanaged<CFString>?
            MIDIObjectGetStringProperty(src, kMIDIPropertyDisplayName, &cf)
            names.append((cf?.takeRetainedValue() as String?) ?? "MIDI \(i + 1)")
        }
        for (uid, src) in connected where now[uid] == nil { MIDIPortDisconnectSource(port, src) }
        for (uid, src) in now where connected[uid] != src { MIDIPortConnectSource(port, src, nil) }
        connected = now
        if names != midiSources { midiSources = names; AudioRouter.log("MIDI sources: \(names)") }
    }

    /// Split incoming MIDI into single messages for the instrument (resolves running status).
    private func receive(_ list: UnsafePointer<MIDIPacketList>) {
        guard let send = unit?.auAudioUnit.scheduleMIDIEventBlock else { return }
        var status: UInt8 = 0
        for packet in list.unsafeSequence() {
            let bytes = MIDIPacket.ByteCollection(packet)
            let a = Array(bytes)
            var i = 0
            while i < a.count {
                let b = a[i]
                if b >= 0xF8 { send(AUEventSampleTimeImmediate, 0, 1, [b]); i += 1; continue }   // Clock, etc.
                if b == 0xF0 {   // System Exclusive
                    var j = i + 1
                    while j < a.count && a[j] != 0xF7 { j += 1 }
                    let msg = Array(a[i...min(j, a.count - 1)])
                    send(AUEventSampleTimeImmediate, 0, msg.count, msg); i = j + 1; continue
                }
                var start = i
                if b & 0x80 != 0 { status = b; start = i + 1 }
                guard status != 0 else { i += 1; continue }
                let n: Int
                switch status & 0xF0 {
                case 0xC0, 0xD0: n = 1
                case 0xF0: n = status == 0xF2 ? 2 : (status == 0xF1 || status == 0xF3) ? 1 : 0
                default: n = 2
                }
                guard start + n <= a.count else { break }
                let msg = [status] + a[start..<start + n]
                send(AUEventSampleTimeImmediate, 0, msg.count, msg)
                i = start + n
                if status >= 0xF0 { status = 0 }   // Do not use running status for System Common.
            }
        }
    }
}
