import Foundation

/// Input channel role (Conversation / Instrument / Unused).
enum ChannelRole: String, Codable, CaseIterable {
    case voice, instrument, off
    var label: String {
        switch self {
        case .voice: String(localized: "Voice")
        case .instrument: String(localized: "Instrument")
        case .off: String(localized: "Off")
        }
    }
}

/// Exclusion app candidates (first list). Show only those installed on this Mac.
struct KnownApp: Identifiable {
    let id: String   // Bundle ID
    let label: String
    let note: String
}

let knownCallApps: [KnownApp] = [
    .init(id: "us.zoom.xos", label: "Zoom", note: ""),
    .init(id: "com.microsoft.teams2", label: "Microsoft Teams", note: ""),
    .init(id: "com.hnc.Discord", label: "Discord", note: ""),
    .init(id: "com.tinyspeck.slackmacgap", label: "Slack", note: ""),
    .init(id: "jp.naver.line.mac", label: "LINE", note: ""),
    .init(id: "com.apple.FaceTime", label: String(localized: "FaceTime / Phone"), note: String(localized: "Unverified")),
    .init(id: "Cisco-Systems.Spark", label: "Webex", note: ""),
    .init(id: "net.whatsapp.WhatsApp", label: "WhatsApp", note: ""),
]

let defaultExcluded: Set<String> = ["us.zoom.xos"]

final class LooprixSettings: ObservableObject {
    static let shared = LooprixSettings()
    private let d = UserDefaults.standard

    @Published var excludedBundleIDs: Set<String> { didSet { d.set(Array(excludedBundleIDs), forKey: "excluded") } }
    /// Apps added in the second list (Bundle ID → Display Name).
    @Published var extraApps: [String: String] { didSet { d.set(extraApps, forKey: "extraApps") } }
    /// UID and channel (1-indexed) for conversation device.
    @Published var voiceDeviceUID: String? { didSet { d.set(voiceDeviceUID, forKey: "voiceUID") } }
    @Published var voiceChannel: Int { didSet { d.set(voiceChannel, forKey: "voiceCh") } }
    /// Channels for instruments: Set of "UID#ch".
    @Published var instrumentChannels: Set<String> { didSet { d.set(Array(instrumentChannels), forKey: "instCh") } }
    /// Mac software instrument (SoftInstrument.key format). nil if unused.
    @Published var softInstrumentID: String? { didSet { d.set(softInstrumentID, forKey: "auID") } }
    /// Sample rate all devices of this Mac are kept at (SampleRateKeeper).
    @Published var sampleRate: Double { didSet { d.set(sampleRate, forKey: "sampleRate") } }

    private init() {
        excludedBundleIDs = Set(d.stringArray(forKey: "excluded") ?? Array(defaultExcluded))
        extraApps = d.dictionary(forKey: "extraApps") as? [String: String] ?? [:]
        voiceDeviceUID = d.string(forKey: "voiceUID")
        voiceChannel = max(1, d.integer(forKey: "voiceCh"))
        instrumentChannels = Set(d.stringArray(forKey: "instCh") ?? [])
        softInstrumentID = d.string(forKey: "auID")
        let rate = d.double(forKey: "sampleRate")
        sampleRate = SampleRateKeeper.choices.contains(rate) ? rate : 48000
    }

    var isExclusionDefault: Bool { excludedBundleIDs == defaultExcluded && extraApps.isEmpty }

    func resetExclusions() {
        extraApps = [:]
        excludedBundleIDs = defaultExcluded
    }

    func role(uid: String, ch: Int) -> ChannelRole {
        if uid == voiceDeviceUID && ch == voiceChannel { return .voice }
        return instrumentChannels.contains("\(uid)#\(ch)") ? .instrument : .off
    }

    func setRole(_ r: ChannelRole, uid: String, ch: Int) {
        let key = "\(uid)#\(ch)"
        if role(uid: uid, ch: ch) == .voice && r != .voice { voiceDeviceUID = nil }
        instrumentChannels.remove(key)
        switch r {
        case .voice: voiceDeviceUID = uid; voiceChannel = ch   // Only one conversation path.
        case .instrument: instrumentChannels.insert(key)
        case .off: break
        }
    }
}

/// Settings that can be changed during playback (gain, voice processing, display mode).
/// Separate from LooprixSettings because changing the latter triggers engine reconfiguration.
final class LiveSettings: ObservableObject {
    static let shared = LiveSettings()
    private let d = UserDefaults.standard

    /// Conversation mic gain (dB).
    @Published var voiceGainDB: Double { didSet { d.set(voiceGainDB, forKey: "voiceGainDB"); AudioRouter.shared.applyLive(self) } }
    /// Voice processing (Gate + Comp + EQ. Values copied from CASTER Voice Radio).
    @Published var voiceFX: Bool { didSet { d.set(voiceFX, forKey: "voiceFX"); AudioRouter.shared.applyLive(self) } }
    /// Advanced mode. If off (default), show only essential items.
    @Published var advanced: Bool { didSet { d.set(advanced, forKey: "advanced") } }

    /// Routing table. Stores only changes from default. Keys: "voice>call", "inst:UID#ch>ears", "au>call", "mac>call", etc.
    @Published var routes: [String: Bool] { didSet { d.set(routes, forKey: "routes"); AudioRouter.shared.routesChanged(self) } }

    static let gainRange: ClosedRange<Double> = -12...24

    enum Dest: String { case call, ears }

    /// Whether to route from src to dest. Default: conversation to call only, instruments/AU to both, Mac audio to call only.
    func route(_ src: String, _ dest: Dest) -> Bool { RouteTable(routes: routes).route(src, dest) }

    func setRoute(_ src: String, _ dest: Dest, _ on: Bool) {
        let key = "\(src)>\(dest.rawValue)"
        var r = routes
        let def = !(src == "voice" && dest == .ears)
        if on == def { r[key] = nil } else { r[key] = on }
        routes = r
    }

    private init() {
        voiceGainDB = d.object(forKey: "voiceGainDB") as? Double ?? 0
        voiceFX = d.object(forKey: "voiceFX") as? Bool ?? true
        advanced = d.bool(forKey: "advanced")
        routes = d.dictionary(forKey: "routes") as? [String: Bool] ?? [:]
    }
}

/// A copy of the routing table that can be handed to the audio build queue.
struct RouteTable {
    let routes: [String: Bool]
    func route(_ src: String, _ dest: LiveSettings.Dest) -> Bool {
        if src == "mac" && dest == .ears { return false }   // OS handles monitoring, so routing here would cause double audio.
        if let v = routes["\(src)>\(dest.rawValue)"] { return v }
        return !(src == "voice" && dest == .ears)
    }
}
