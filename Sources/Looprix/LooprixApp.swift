import SwiftUI

private var debugWindow: NSWindow?

@main
struct LooprixApp: App {
    @StateObject private var settings = LooprixSettings.shared
    @StateObject private var devices = AudioDevices.shared
    @StateObject private var router = AudioRouter.shared
    @StateObject private var soft = SoftInstrument.shared
    @StateObject private var live = LiveSettings.shared
    @StateObject private var hotkey = GlobalHotKey.shared

    init() {
        Watchdog.launchLine()
        Watchdog.watchMainThread()
        // Audio setup comes after the menu icon is up, and the permission check that can wait on a dialog runs off main.
        DispatchQueue.main.async {
            Watchdog.step("menu bar ready; checking system audio permission")
            Watchdog.preflightSystemAudio {
                Watchdog.step("starting audio")
                AudioRouter.shared.start(settings: LooprixSettings.shared, devices: AudioDevices.shared)
                Watchdog.step("audio start returned")
            }
        }
        // For verification: If LOOPRIX_OPEN_SETTINGS=1, open settings window on launch.
        if ProcessInfo.processInfo.environment["LOOPRIX_OPEN_SETTINGS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                let w = NSWindow(contentViewController: NSHostingController(rootView:
                    SettingsView().environmentObject(LooprixSettings.shared).environmentObject(AudioDevices.shared)))
                w.title = String(localized: "Looprix Settings")
                w.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                debugWindow = w
            }
        }
    }

    /// Monochrome icon normally. Shows orange '!' when devices are unplugged or stopped for immediate visibility.
    static func icon(_ r: AudioRouter) -> NSImage {
        let name: String
        if !r.running || r.errorText != nil || r.micDenied { name = "exclamationmark.triangle.fill" }
        else if !r.missingDevices.isEmpty { name = "exclamationmark.circle.fill" }
        else if r.muted { name = "mic.slash" }
        else { name = "point.3.connected.trianglepath.dotted" }
        let base = NSImage(systemSymbolName: name, accessibilityDescription: "Looprix")!
        guard r.needsAttention else { base.isTemplate = true; return base }
        let img = base.withSymbolConfiguration(.init(paletteColors: [.systemOrange])) ?? base
        img.isTemplate = false
        return img
    }

    var body: some Scene {
        MenuBarExtra {
            if router.micDenied {
                Text("⚠️ Microphone access is off. Allow it in System Settings › Privacy & Security.")
            }
            if live.advanced { Text("Voice: \(router.voiceName ?? "—")") }
            if !router.missingDevices.isEmpty {
                Text("⚠️ Not connected: \(router.missingDevices.joined(separator: ", "))")
                if router.usingFallback { Text("    Voice is using the built-in mic for now") }
                Text("    Plug it back in and Looprix switches back by itself")
            }
            if live.advanced {
                Text("Instrument channels: \(router.instrumentCount)")
                if let n = soft.name { Text("Software instrument: \(n) (MIDI: \(soft.midiSources.count))") }
                if let m = router.monitorName { Text("Instrument to ears: \(m)") }
            }
            if !router.doublingDAWs.isEmpty {
                Text("⚠️ \(router.doublingDAWs.joined(separator: ", ")) is also using an input")
                Text("    If it plays your instrument back, the call hears it twice.")
                Text("    Turn off input monitoring there, or set the instrument to Off here.")
            }
            if live.advanced { Text("To call: \(router.outputName ?? "—")") }
            if let e = router.errorText { Text("⚠️ \(e)") }
            if router.macTapOK {
                if live.advanced { Text("Mac audio: on (\(router.macExcludedCount) processes held back)") }
            } else {
                Text("⚠️ Mac audio is not being captured")
            }
            Toggle("Mute Voice", isOn: $router.muted).keyboardShortcut("v", modifiers: [.control, .option])
            if hotkey.taken.contains(.muteVoice) { Text("⚠️ ⌃⌥V is taken by another app, so it only works from this menu") }
            if settings.softInstrumentID != nil {
                Toggle("Mute Software Instrument (AU)", isOn: $router.instrumentOff)
                    .keyboardShortcut("i", modifiers: [.control, .option])
                if hotkey.taken.contains(.toggleInstrument) { Text("⚠️ ⌃⌥I is taken by another app, so it only works from this menu") }
            }
            if live.advanced { Text("Excluded apps: \(settings.excludedBundleIDs.count)") }
            Divider()
            OpenSettingsButton().keyboardShortcut(",")
            Button("Zoom Setup Guide…") { ZoomGuide.show() }
            Button("Quit Looprix") { AudioRouter.shared.armQuitLimit(); NSApp.terminate(nil) }.keyboardShortcut("q")
        } label: {
            Image(nsImage: Self.icon(router))
        }
        Settings {
            SettingsView().environmentObject(settings).environmentObject(devices)
        }
    }
}

/// Menu-bar-only apps often stay behind other windows when opening settings.
/// Bring app to front after opening to ensure settings window is on top (it was often hidden behind other windows).
private struct OpenSettingsButton: View {
    @Environment(\.openSettings) private var openSettings
    nonisolated(unsafe) private static var watched = Set<ObjectIdentifier>()
    /// When the last titled window closes, return to menu-bar-only (no Dock icon).
    static func watchClose(_ w: NSWindow) {
        guard watched.insert(ObjectIdentifier(w)).inserted else { return }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { _ in
            watched.remove(ObjectIdentifier(w))
            DispatchQueue.main.async {
                if !NSApp.windows.contains(where: { $0.isVisible && $0.styleMask.contains(.titled) }) {
                    NSApp.setActivationPolicy(.accessory)
                }
            }
        }
    }
    var body: some View {
        Button("Settings…") {
            // A menu-bar-only app (LSUIElement) is often not allowed to come to the front, so the window opened
            // behind other apps. Become a regular app while the settings window is open, then go back.
            NSApp.setActivationPolicy(.regular)
            NSApp.activate()
            openSettings()
            for delay in [0.05, 0.3, 0.8] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    NSApp.activate()
                    for w in NSApp.windows where w.isVisible && w.styleMask.contains(.titled) {
                        w.makeKeyAndOrderFront(nil)
                        w.orderFrontRegardless()
                        // With Full Keyboard Access on, the first tab button grabs focus and shows a ring
                        // that looks like a selection. Start with nothing focused.
                        if delay == 0.05 { w.makeFirstResponder(nil) }
                        Self.watchClose(w)
                    }
                }
            }
        }
    }
}
