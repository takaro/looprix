import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var live = LiveSettings.shared

    var body: some View {
        VStack(spacing: 0) {
            LevelMeters().padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 6)
            if live.advanced {
                TabView {
                    InputsPane().tabItem { Label("Sources", systemImage: "mic") }
                    RoutingPane().tabItem { Label("Routing", systemImage: "arrow.triangle.branch") }
                }
            } else {
                InputsPane()
            }
            HStack {
                Spacer()
                Toggle("Advanced Mode", isOn: $live.advanced).toggleStyle(.switch).controlSize(.small)
            }
            .padding(.horizontal, 20).padding(.vertical, 8)
        }
        .frame(width: 560)
    }
}

/// Visual meters for audio levels. 'Capped' indicator lights up when call audio is limited.
struct LevelMeters: View {
    @ObservedObject var live = LiveSettings.shared
    @State private var lv: [Float] = [0, 0, 0, 0]
    @State private var limitedUntil = Date.distantPast
    private let tick = Timer.publish(every: 1.0 / 15, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            row("Voice") { bar(lv[0]) }
            if live.advanced { row("Instrument") { bar(lv[1]) }; row("Mac Audio") { bar(lv[2]) } }
            row("To Call", badge: true) { bar(lv[3]) }
            row("") { scale }
        }
        .onReceive(tick) { _ in
            let l = AudioRouter.shared.takeLevels()
            // Slow decay for readability.
            let now: [Float] = [l.voice, l.inst, l.mac, l.out]
            lv = zip(lv, now).map { max($1, $0 * 0.8) }
            if l.mix > 1.0 { limitedUntil = Date().addingTimeInterval(1) }
        }
    }

    /// Scale (dBFS). Bar shows -60 to 0 dB at equal intervals.
    private static let marks: [Int] = [-48, -36, -24, -18, -12, -6, -3, 0]
    private static func pos(_ db: Int) -> CGFloat { CGFloat(db + 60) / 60 }

    /// Name | Bar | 'Capped' label (uniform width aligned with scale).
    private func row<C: View>(_ name: LocalizedStringKey, badge: Bool = false, @ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 8) {
            Text(name).font(.caption).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
            content()
            ZStack {
                if badge {
                    Text("Limited").font(.caption2.bold()).padding(.horizontal, 5).padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(Date() < limitedUntil ? Color.orange : Color.gray.opacity(0.2)))
                        .foregroundStyle(Date() < limitedUntil ? .white : .secondary)
                }
            }.frame(width: 52, alignment: .leading)
        }
    }

    private func bar(_ v: Float) -> some View {
        let db = v > 0 ? 20 * log10(v) : -90
        let f = CGFloat(max(0, min(1, (db + 60) / 60)))
        return GeometryReader { g in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2).fill(Color.gray.opacity(0.2))
                RoundedRectangle(cornerRadius: 2).fill(db > -3 ? Color.red : db > -12 ? Color.yellow : Color.green)
                    .frame(width: g.size.width * f)
                ForEach(Self.marks.dropLast(), id: \.self) { m in
                    Rectangle().fill(Color.primary.opacity(0.25)).frame(width: 1)
                        .offset(x: g.size.width * Self.pos(m))
                }
            }
        }.frame(height: 6)
    }

    private var scale: some View {
        GeometryReader { g in
            ForEach(Self.marks, id: \.self) { m in
                Text(m == 0 ? "0" : "\(m)").font(.system(size: 9).monospacedDigit()).foregroundStyle(.secondary)
                    .fixedSize()
                    .position(x: g.size.width * Self.pos(m), y: 5)
            }
        }.frame(height: 11)
    }
}

// MARK: - Input: Conversation / Instrument / Unused per channel

struct InputsPane: View {
    @EnvironmentObject var settings: LooprixSettings
    @EnvironmentObject var devices: AudioDevices
    @ObservedObject var live = LiveSettings.shared

    var body: some View {
        Form {
            Section("Input Devices") {
                if live.advanced {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Choose a role for each input.").font(.callout)
                        roleNote("Voice", "The mic you talk into. Only one. Acoustic guitar or violin? Just play into this mic.")
                        roleNote("Instrument", "Electric guitar, bass, keyboard, etc. plugged straight into your audio interface.")
                        roleNote("Off", "Not used.")
                    }
                } else { Text("Choose a role for each input.").font(.callout) }
            }
            ForEach(devices.inputs) { dev in
                Section(dev.name) {
                    if dev.name.localizedCaseInsensitiveContains("AirPods") {
                        Text("⚠️ Using the AirPods mic also drops what you hear to call quality.").font(.caption).foregroundStyle(.orange)
                    }
                    ForEach(1...dev.channels, id: \.self) { ch in
                        Picker(selection: Binding(
                            get: { settings.role(uid: dev.uid, ch: ch) },
                            set: { settings.setRole($0, uid: dev.uid, ch: ch) })) {
                            ForEach(ChannelRole.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        label: { dev.channels == 1 ? Text("Mic") : Text("Channel \(ch)") }
                        .pickerStyle(.segmented)
                    }
                }
            }
            VoiceSection()
            SoftInstrumentSection()
            if live.advanced {
                Section("Sample Rate") {
                    Picker("All devices on this Mac", selection: $settings.sampleRate) {
                        ForEach(SampleRateKeeper.choices, id: \.self) { Text(verbatim: "\(($0 / 1000).formatted()) kHz").tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text("Looprix sets every device to this rate, and sets it back if an app changes it. Devices that do not support it are left as they are. If your DAW project uses another rate, choose that rate here.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .fitHeightToContent()
    }
}

// MARK: - Conversation Mic: Gain and 'Voice Processing' (real-time updates)

struct VoiceSection: View {
    @ObservedObject var live = LiveSettings.shared
    @ObservedObject var router = AudioRouter.shared

    var body: some View {
        Section("Voice Mic") {
            HStack {
                Text("Gain")
                Slider(value: $live.voiceGainDB, in: LiveSettings.gainRange)
                Text(String(format: "%+.1f dB", (live.voiceGainDB * 2).rounded() / 2)).monospacedDigit().frame(width: 64, alignment: .trailing)
                Button("0") { live.voiceGainDB = 0 }.controlSize(.small).disabled(live.voiceGainDB == 0)
            }
            HStack {
                Toggle("Mute from any app", isOn: $router.muted)
                Spacer()
                if GlobalHotKey.shared.taken.contains(.muteVoice) {
                    Text("⚠️ ⌃⌥V is taken by another app").foregroundStyle(.orange)
                } else { Text("⌃⌥V").monospaced().foregroundStyle(.secondary) }
            }
            Toggle(live.advanced ? "Insert AU Effects on the Voice Mic" : "Clean Up Voice", isOn: $live.voiceFX)
            if live.advanced { VoiceChainEditor() }
        }
    }
}

/// Advanced mode: Conversation mic effect chain (top-down). Select, reorder, remove, or open UI to adjust parameters.
struct VoiceChainEditor: View {
    @ObservedObject var live = LiveSettings.shared
    @ObservedObject var chain = VoiceChain.shared
    @State private var choices = VoiceChain.available()
    @State private var removing: VoiceChain.Slot?
    @State private var resetting = false

    var body: some View {
        ForEach(Array(chain.slots.enumerated()), id: \.element.id) { i, slot in
            HStack(spacing: 8) {
                Text("\(i + 1)").monospacedDigit().foregroundStyle(.secondary).frame(width: 14)
                Toggle("", isOn: Binding(get: { slot.enabled }, set: { chain.setEnabled(slot.id, $0) }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                VStack(alignment: .leading, spacing: 1) {
                    Text(slot.name).opacity(slot.enabled && live.voiceFX ? 1 : 0.5)
                    if let p = slot.problem { Text("⚠️ \(p)").font(.caption).foregroundStyle(.orange) }
                    else if !slot.maker.isEmpty { Text(slot.maker).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                Button("Edit…") { chain.showWindow(slot.id) }.controlSize(.small).disabled(chain.unit(slot.id) == nil)
                Button { chain.move(slot.id, by: -1) } label: { Image(systemName: "chevron.up") }
                    .buttonStyle(.borderless).disabled(i == 0).help("Move Up")
                Button { chain.move(slot.id, by: 1) } label: { Image(systemName: "chevron.down") }
                    .buttonStyle(.borderless).disabled(i == chain.slots.count - 1).help("Move Down")
                Button { removing = slot } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless).help("Remove")
            }
        }
        HStack {
            Menu("Add Effect") {
                ForEach(makers, id: \.self) { m in
                    Menu(m) {
                        ForEach(choices.filter { $0.maker == m }) { c in Button(c.name) { chain.add(c) } }
                    }
                }
            }
            .fixedSize()
            Spacer()
            Button("Reset to Default") { resetting = true }.controlSize(.small)
                .confirmationDialog("Reset the effects to the default?", isPresented: $resetting) {
                    Button("Reset", role: .destructive) { chain.resetToDefault() }
                } message: { Text("Your added effects and knob settings are lost.") }
        }
        // Confirm removal/reversion to prevent accidental deletion of settings (settings were once deleted by a misclick).
        .confirmationDialog("Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove", role: .destructive) { if let r = removing { chain.remove(r.id) }; removing = nil }
        } message: { Text("Its knob settings are lost too.") }
        Text("Effects run top to bottom. Adding, removing or reordering cuts the sound for a moment.")
            .font(.caption).foregroundStyle(.secondary)
            .help(Text("The default is CASTER's Voice Radio: a gate + compressor (quiets room noise between phrases, evens out loud and soft speech), then an EQ (a little body and clarity). Changes to knobs are kept."))
    }

    private var makers: [String] { Array(Set(choices.map(\.maker))).sorted() }
}

// MARK: - Mac Software Instrument (played via MIDI keyboard)

struct SoftInstrumentSection: View {
    @EnvironmentObject var settings: LooprixSettings
    @ObservedObject var live = LiveSettings.shared
    @ObservedObject var soft = SoftInstrument.shared
    @ObservedObject var router = AudioRouter.shared
    @State private var choices = SoftInstrument.available()

    var body: some View {
        Section("Software Instrument (MIDI Keyboard)") {
            Picker("Plug-in", selection: $settings.softInstrumentID) {
                Text("None").tag(String?.none)
                ForEach(choices) { c in Text("\(c.name) (\(c.maker))").tag(String?.some(c.id)) }
            }
            if settings.softInstrumentID != nil {
                HStack {
                    Toggle("Mute from any app", isOn: $router.instrumentOff)
                    Spacer()
                    if GlobalHotKey.shared.taken.contains(.toggleInstrument) {
                        Text("⚠️ ⌃⌥I is taken by another app").foregroundStyle(.orange)
                    } else { Text("⌃⌥I").monospaced().foregroundStyle(.secondary) }
                }
                HStack {
                    Button("Show Instrument Window…") { soft.showWindow() }.disabled(soft.unit == nil)
                    Spacer()
                    if soft.midiSources.isEmpty {
                        Text("No MIDI keyboard connected").font(.caption).foregroundStyle(.orange)
                    } else if live.advanced {
                        Text("MIDI: \(soft.midiSources.joined(separator: ", "))").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let e = soft.loadError { Text("⚠️ \(e)").font(.caption).foregroundStyle(.orange) }
                if live.advanced { Text("Plays the plug-in from your MIDI keyboard. Unplugging and replugging the keyboard is fine.")
                    .font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
}

private func roleNote(_ name: LocalizedStringKey, _ text: LocalizedStringKey) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(name).bold().frame(width: 64, alignment: .leading)
        Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }.font(.callout)
}

// MARK: - Adjust height to content (capped at screen height)

extension View {
    func fitHeightToContent() -> some View { modifier(FitHeight()) }
}

private struct FitHeight: ViewModifier {
    @State private var natural: CGFloat = 400
    @State private var screenH: CGFloat = NSScreen.main?.visibleFrame.height ?? 900
    func body(content: Content) -> some View {
        // Max height = available screen height minus title bar, meters, tabs, and 'Advanced Mode' footer.
        // Resize based on the current screen when moved (scroll if content exceeds height).
        let cap = screenH - 260
        content
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            .background(GeometryReader { g in Color.clear.preference(key: HeightKey.self, value: g.size.height) })
            .onPreferenceChange(HeightKey.self) { natural = $0 }
            .hidden()
            .overlay(alignment: .top) { content.frame(height: min(natural, cap)) }
            .frame(height: min(natural, cap), alignment: .top)
            .background(ScreenHeightReader { screenH = $0 })
    }
}

/// Notifies available vertical height of the current screen (including on screen change).
private struct ScreenHeightReader: NSViewRepresentable {
    let onChange: (CGFloat) -> Void
    func makeNSView(context: Context) -> Probe { Probe(onChange) }
    func updateNSView(_ v: Probe, context: Context) {}

    final class Probe: NSView {
        let onChange: (CGFloat) -> Void
        private var obs: NSObjectProtocol?
        init(_ f: @escaping (CGFloat) -> Void) { onChange = f; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let obs { NotificationCenter.default.removeObserver(obs) }
            guard let w = window else { return }
            obs = NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.report() }
            }
            DispatchQueue.main.async { self.report() }
        }
        private func report() {
            guard let h = window?.screen?.visibleFrame.height else { return }
            onChange(h)
            // After macOS shrinks window at screen edge, it may not return to content height. Re-adjust height (keep top edge fixed).
            DispatchQueue.main.async { [weak self] in
                guard let w = self?.window, let cv = w.contentView else { return }
                let newH = w.frameRect(forContentRect: NSRect(origin: .zero, size: cv.fittingSize)).height
                guard abs(newH - w.frame.height) > 1 else { return }
                var f = w.frame
                f.origin.y += f.height - newH
                f.size.height = newH
                w.setFrame(f, display: true, animate: false)
            }
        }
        deinit { if let obs { NotificationCenter.default.removeObserver(obs) } }
    }
}

private struct HeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: - Routing Table: Input on left, destination on right. Real-time switching.

/// Routing tab: Select 'to call' and 'to ears' per input using ─□─▶.
/// Mac audio has per-app rows; unchecked apps are not sent to call (formerly 'Excluded Apps').
struct RoutingPane: View {
    @EnvironmentObject var settings: LooprixSettings
    @EnvironmentObject var devices: AudioDevices
    @ObservedObject var live = LiveSettings.shared
    @ObservedObject var router = AudioRouter.shared
    @ObservedObject var soft = SoftInstrument.shared
    @State private var browserWarning = false
    @State private var confirmReset = false
    @State private var playing: [(id: String, name: String)] = []
    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private static let browsers: Set<String> = ["com.google.Chrome", "com.apple.Safari", "org.mozilla.firefox",
                                                "com.microsoft.edgemac", "company.thebrowser.Browser", "com.brave.Browser"]

    private struct Row: Identifiable {
        let id: String       // Routing table keys ("voice", "inst:UID#ch", "au", "mac")
        let name: String
        let detail: String?
    }

    private var rows: [Row] {
        var r = [Row(id: "voice", name: String(localized: "Voice mic"), detail: router.voiceName)]
        let names = AudioDevices.knownNames
        for key in settings.instrumentChannels.sorted() {
            let parts = key.split(separator: "#")
            guard parts.count == 2, let c = Int(parts[1]) else { continue }
            let uid = String(parts[0])
            let dev = devices.inputs.first { $0.uid == uid }
            let devName = dev?.name ?? names[uid] ?? uid
            let chName = dev?.channels == 1 ? String(localized: "Mic") : String(localized: "Channel \(c)")
            r.append(Row(id: "inst:\(key)", name: "\(devName) \(chName)",
                         detail: dev == nil ? String(localized: "Not connected") : String(localized: "Instrument")))
        }
        if settings.softInstrumentID != nil {
            r.append(Row(id: "au", name: String(localized: "Software instrument"), detail: soft.name))
        }
        return r
    }

    /// Per-app rows for Mac audio (default call apps + added apps).
    private var appRows: [Row] {
        knownCallApps.filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.id) != nil }
            .map { Row(id: $0.id, name: $0.label, detail: $0.note.isEmpty ? nil : $0.note) }
        + settings.extraApps.sorted(by: { $0.value < $1.value })
            .map { Row(id: $0.key, name: $0.value, detail: String(localized: "Added")) }
    }

    private var macEars: some View {
        // macOS handles monitoring (bypasses Looprix). Arrow is shown as it reaches ears, but cannot be disabled.
        FlowArrow(on: .constant(true), fixed: true)
            .help(Text("macOS plays Mac audio in your ears directly, without Looprix. It can't be switched here."))
    }

    var body: some View {
        Form {
            Section {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                    GridRow {
                        Text("Input").foregroundStyle(.secondary)
                        Text("To the call (Zoom)").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        Text("To your ears").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    }
                    .font(.caption)
                    Divider().gridCellUnsizedAxes(.horizontal)
                    ForEach(rows) { row in
                        GridRow {
                            label(row)
                            cell(row.id, .call)
                            cell(row.id, .ears)
                        }
                    }
                    GridRow {
                        label(Row(id: "mac", name: String(localized: "Mac audio"), detail: String(localized: "All other apps")))
                        cell("mac", .call)
                        macEars
                    }
                    ForEach(appRows) { app in
                        GridRow {
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text("└").foregroundStyle(.tertiary)
                                label(app)
                            }
                            .padding(.leading, 8)
                            // If parent 'Mac audio → call' is disabled, no individual apps are sent to call.
                            let macOn = live.route("mac", .call)
                            FlowArrow(on: macOn ? Binding(
                                get: { !settings.excludedBundleIDs.contains(app.id) },
                                set: { on in if on { settings.excludedBundleIDs.remove(app.id) } else { settings.excludedBundleIDs.insert(app.id) } })
                                : .constant(false),
                                fixed: !macOn)
                                .help(Text("Uncheck to keep this app's sound out of the call (you still hear it)."))
                                .accessibilityLabel(Text("To the call (Zoom)"))
                            macEars
                        }
                    }
                }
                HStack {
                    Menu("+ Add Another App…") {
                        Section("Playing sound now") {
                            let shown = Set(appRows.map(\.id))
                            let candidates = playing.filter { !shown.contains($0.id) }
                            if candidates.isEmpty {
                                Text("None (play sound in the app, then open this again)")
                            }
                            ForEach(candidates, id: \.id) { app in
                                Button(app.name) { add(id: app.id, name: app.name) }
                            }
                        }
                        Divider()
                        Button("Choose from Applications Folder…", action: addApp)
                    }
                    .fixedSize()
                    Spacer()
                }
                if browserWarning {
                    Text("⚠️ Not added: excluding a browser would also keep YouTube and every other tab out of the call.")
                        .font(.caption).foregroundStyle(.orange)
                }
                if live.route("voice", .ears) {
                    Text("⚠️ You hear your own voice mic, with the voice effects, the same as the call. With speakers it can howl, so use headphones.")
                        .font(.caption).foregroundStyle(.orange)
                }
                if !live.routes.isEmpty || !settings.isExclusionDefault {
                    HStack {
                        Spacer()
                        Button("Reset Routing…") { confirmReset = true }.controlSize(.small)
                    }
                }
            } footer: {
                Text("Where each input goes. Changes take effect while playing. Instruments and the software instrument come back to your headphones with almost no delay. Apps you add are kept out of the call; uncheck the box to keep any app out.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .fitHeightToContent()
        .confirmationDialog("Reset the routing?", isPresented: $confirmReset) {
            Button("Reset Routing", role: .destructive) {
                live.routes = [:]
                settings.resetExclusions()
                browserWarning = false
            }
        } message: {
            Text("Every input goes back to its default path, and only Zoom is kept out of the call.")
        }
        .onAppear { playing = MacTap.appsPlayingNow() }
        .onReceive(tick) { _ in playing = MacTap.appsPlayingNow() }
    }

    private func label(_ row: Row) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(row.name)
            if let d = row.detail { Text(d).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private func add(id: String, name: String) {
        if Self.browsers.contains(id) { browserWarning = true; return }
        browserWarning = false
        settings.extraApps[id] = name
        settings.excludedBundleIDs.insert(id)
    }

    /// Select from 'Applications' folder (for apps not currently playing).
    private func addApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let bundle = Bundle(url: url), let id = bundle.bundleIdentifier else { return }
        add(id: id, name: FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""))
    }

    private func cell(_ src: String, _ dest: LiveSettings.Dest) -> some View {
        let on = live.route(src, dest)
        return FlowArrow(on: Binding(get: { live.route(src, dest) }, set: { live.setRoute(src, dest, $0) }), fixed: false)
            .help(Text(on ? "Connected. Uncheck to cut." : "Cut. Check to connect."))
            .accessibilityLabel(Text(dest == .call ? "To the call (Zoom)" : "To your ears"))
    }
}

/// Routing cell: ─ □ ─▶. Arrow reaches destination if checked, otherwise fades out after the box.
private struct FlowArrow: View {
    @Binding var on: Bool
    /// Non-switchable path (Mac audio → ears).
    let fixed: Bool

    var body: some View {
        HStack(spacing: 3) {
            Capsule().frame(width: 22, height: 2)
            Toggle("", isOn: $on).toggleStyle(.checkbox).labelsHidden().disabled(fixed)
            HStack(spacing: 0) {
                Capsule().frame(height: 2)
                Image(systemName: "arrowtriangle.right.fill").font(.system(size: 10)).padding(.leading, -2)
            }
            .opacity(on ? 1 : 0.18)
        }
        .foregroundStyle(fixed ? AnyShapeStyle(.tertiary) : on ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
        .frame(width: 110, height: 18)
    }
}
