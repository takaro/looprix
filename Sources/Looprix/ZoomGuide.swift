import AppKit
import CoreAudio
import SwiftUI

/// One-time guide for the Zoom settings Looprix cannot change or read itself
/// (Zoom keeps its settings encrypted and has no API for them).
/// Shown the first time Zoom starts taking sound from the Looprix driver, until the user presses "Done".
enum ZoomGuide {
    private static let doneKey = "zoomGuideDone"
    private static var shownThisSession = false
    private static var window: NSWindow?

    /// Called every 2 s from AudioRouter's timer.
    static func check() {
        guard !shownThisSession, !UserDefaults.standard.bool(forKey: doneKey),
              ProcessInfo.processInfo.environment["LOOPRIX_ZOOM_GUIDE"] != "off",
              zoomIsUsingDriver() else { return }
        AudioRouter.log("zoom guide: Zoom started taking sound from the driver")
        show()
    }

    /// True if a Zoom process is recording from the Looprix driver.
    static func zoomIsUsingDriver() -> Bool {
        guard let driver = AudioDevices.callDevice()?.id else { return false }
        // For verification: LOOPRIX_ZOOM_TEST_PID treats that process as Zoom
        let testPID = ProcessInfo.processInfo.environment["LOOPRIX_ZOOM_TEST_PID"].flatMap { pid_t($0) }
        let zoom = allProcessObjects().filter { obj in
            let p = MacTap.pid(of: obj)
            if p == getpid() { return false }
            if let testPID { return p == testPID }
            return AudioDevices.string(obj, kAudioProcessPropertyBundleID)?.hasPrefix("us.zoom") == true
        }
        return zoom.contains { obj in
            var a = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningInput,
                                               mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var v: UInt32 = 0; var sz = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(obj, &a, 0, nil, &sz, &v) == noErr, v != 0 else { return false }
            // Which input devices it is using
            var d = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyDevices,
                                               mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(obj, &d, 0, nil, &size) == noErr, size > 0 else { return false }
            var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
            guard AudioObjectGetPropertyData(obj, &d, 0, nil, &size, &ids) == noErr else { return false }
            return ids.contains(driver)
        }
    }

    private static func allProcessObjects() -> [AudioObjectID] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func show() {
        shownThisSession = true
        if let w = window { w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let w = NSPanel(contentViewController: NSHostingController(rootView: GuideView(close: { done in
            if done { UserDefaults.standard.set(true, forKey: doneKey); AudioRouter.log("zoom guide: done") }
            window?.close(); window = nil
        })))
        w.title = String(localized: "Set Up Zoom Once")
        w.styleMask = [.titled, .closable]
        w.level = .floating
        w.isReleasedWhenClosed = false
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = w
    }
}

private struct GuideView: View {
    let close: (Bool) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Zoom is now receiving audio from Looprix. Check the following settings in Zoom once:")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 8) {
                Text("1. Zoom Settings › Audio › Microphone: select **Looprix**")
                Text("2. On the same screen, select **Original sound for musicians**")
                Text("3. Turn off **Echo cancellation**")
            }
            Text("Use headphones. With speakers, the other side's voice leaks into your microphone and they hear an echo (echo cancellation is off).")
                .fixedSize(horizontal: false, vertical: true)
            Text("Without step 2, Zoom treats instrument sound as noise and suppresses it. With echo cancellation on, sustained notes and chords may be cut. Zoom remembers these settings, so this is needed only once.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(String(localized: "Remind Me Next Time")) { close(false) }
                Button(String(localized: "Done")) { close(true) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}
