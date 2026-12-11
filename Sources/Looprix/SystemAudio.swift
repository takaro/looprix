import AppKit
import CoreAudio

/// Mac system audio settings (default I/O) and conflicting app management.
enum SystemAudio {
    // MARK: Default I/O

    static func defaultDevice(_ sel: AudioObjectPropertySelector) -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var dev = AudioDeviceID(0); var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        return dev
    }

    static func setDefault(_ sel: AudioObjectPropertySelector, _ id: AudioDeviceID) {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var d = id
        AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &d)
    }

    static func transport(_ id: AudioDeviceID) -> UInt32 {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var t: UInt32 = 0; var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &t)
        return t
    }

    /// Whether it's a virtual device (CASTER, BlackHole, Loopback, etc.) or aggregate device.
    static func isVirtual(_ id: AudioDeviceID) -> Bool {
        let t = transport(id)
        return t == kAudioDeviceTransportTypeVirtual || t == kAudioDeviceTransportTypeAggregate
            || t == kAudioDeviceTransportTypeAutoAggregate || t == kAudioDeviceTransportTypeUnknown
    }

    static func device(uid: String) -> AudioDeviceID? {
        AudioDevices.allDeviceIDs().first { AudioDevices.string($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    /// Most likely physical output: USB (IF) > Bluetooth > Built-in Headphones > Built-in Speakers > Others (HDMI, etc.).
    static func bestRealOutput() -> AudioDeviceID? {
        func rank(_ id: AudioDeviceID) -> Int {
            switch transport(id) {
            case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypeFireWire: return 0
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return 1
            case kAudioDeviceTransportTypeBuiltIn:
                return (AudioDevices.string(id, kAudioObjectPropertyName) ?? "").localizedCaseInsensitiveContains("Speaker") ? 3 : 2
            default: return 4
            }
        }
        return AudioDevices.allDeviceIDs()
            .filter { AudioDevices.channelCount($0, kAudioDevicePropertyScopeOutput) > 0 && !isVirtual($0) }
            .min { rank($0) < rank($1) }
    }

    private static let savedInputKey = "savedDefaultInputUID"

    /// On launch: Default input → Looprix driver. If default output is virtual → switch to physical.
    /// Remember previous default input to restore on exit (do not overwrite on launch after crash).
    static func takeOver(looprixOutput: AudioDeviceID) {
        let ud = UserDefaults.standard
        let curIn = defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
        if curIn != looprixOutput {
            if ud.string(forKey: savedInputKey) == nil, let uid = AudioDevices.string(curIn, kAudioDevicePropertyDeviceUID) {
                ud.set(uid, forKey: savedInputKey)
            }
            setDefault(kAudioHardwarePropertyDefaultInputDevice, looprixOutput)
            AudioRouter.log("default input -> Looprix (was \(AudioDevices.string(curIn, kAudioObjectPropertyName) ?? "?"))")
        }
        fixOutputIfVirtual()
    }

    /// Switch default output to physical if it's virtual (returns true if switched).
    @discardableResult
    static func fixOutputIfVirtual() -> Bool {
        let cur = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
        guard isVirtual(cur), let real = bestRealOutput() else { return false }
        setDefault(kAudioHardwarePropertyDefaultOutputDevice, real)
        if isVirtual(defaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice)) {
            setDefault(kAudioHardwarePropertyDefaultSystemOutputDevice, real)
        }
        AudioRouter.log("default output -> \(AudioDevices.string(real, kAudioObjectPropertyName) ?? "?") (was \(AudioDevices.string(cur, kAudioObjectPropertyName) ?? "?"))")
        return true
    }

    /// On exit: Restore default input (do not restore output as it was only switched to physical).
    static func restore(looprixOutput: AudioDeviceID?) {
        let ud = UserDefaults.standard
        guard let uid = ud.string(forKey: savedInputKey) else { return }
        ud.removeObject(forKey: savedInputKey)
        guard let looprixOutput, defaultDevice(kAudioHardwarePropertyDefaultInputDevice) == looprixOutput,
              let prev = device(uid: uid) ?? device(uid: "BuiltInMicrophoneDevice")
        else { return }
        setDefault(kAudioHardwarePropertyDefaultInputDevice, prev)
    }

    // MARK: Conflicting Apps

    /// Apps that hijack all Mac audio. Exclusions do not work while these are running.
    static let conflictingApps: [String: String] = [
        "com.gingeraudio.groundcontrolcaster": "CASTER",
        "com.kawauso.LadioCast": "LadioCast",
        "com.rogueamoeba.Loopback": "Loopback",
    ]
    private static let autoQuitKey = "autoQuitConflicts"

    static func runningConflicts() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { conflictingApps[$0.bundleIdentifier ?? ""] != nil }
    }

    /// If running, ask once to terminate. If 'terminate without asking next time', terminate silently.
    static func checkConflicts(then done: @escaping () -> Void) {
        let apps = runningConflicts()
        guard !apps.isEmpty else { return }
        let names = apps.compactMap { conflictingApps[$0.bundleIdentifier ?? ""] }.joined(separator: ", ")
        AudioRouter.log("conflicting apps running: \(names)")
        let quit: Bool
        if UserDefaults.standard.bool(forKey: autoQuitKey) {
            quit = true
        } else if let a = ProcessInfo.processInfo.environment["LOOPRIX_CONFLICT_ANSWER"] {  // For verification
            quit = a == "quit"
        } else {
            let alert = NSAlert()
            alert.messageText = String(localized: "\(names) is running")
            alert.informativeText = String(localized: "While it runs, excluded apps can still be heard by the other side of the call. Quit it?")
            alert.addButton(withTitle: String(localized: "Quit"))
            alert.addButton(withTitle: String(localized: "Keep Running"))
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = String(localized: "Quit without asking next time")
            NSApp.activate(ignoringOtherApps: true)
            quit = alert.runModal() == .alertFirstButtonReturn
            if quit, alert.suppressionButton?.state == .on { UserDefaults.standard.set(true, forKey: autoQuitKey) }
        }
        guard quit else { return }
        for app in apps { app.terminate() }
        // Force quit after 3s if not terminated normally. Then, switch output to physical if still virtual.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            for app in apps where !app.isTerminated { app.forceTerminate() }
            fixOutputIfVirtual()
            AudioRouter.log("conflicts quit: \(names)")
            done()
        }
    }
}
