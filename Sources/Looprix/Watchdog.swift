import AppKit
import CoreAudio
import Foundation

/// Always-on safety net, so a problem on someone else's Mac leaves something to look at:
/// - looprix.log: what happened at startup, every rebuild of the audio paths, and quitting
/// - hang_*.txt: a stack sample when the main thread stops answering (the menu icon stops working)
/// - build_*.txt: a stack sample when building the audio paths takes too long
/// - quit_*.txt: a stack sample when quitting takes too long, after which Looprix exits by itself
enum Watchdog {
    static let launched = Date()
    static let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Looprix")
    private static let q = DispatchQueue(label: "org.g-yu.looprix.watchdog")
    private static var timer: DispatchSourceTimer?
    private static var lastPong = Date()     // Touched only on q.
    private static var reported = false      // Touched only on q.
    private static var quitArmed = false     // Touched only on q.

    /// Append one line to looprix.log (any thread). Seconds since launch go first.
    static func step(_ m: String) {
        let t = String(format: "%7.2f", Date().timeIntervalSince(launched))
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "\(f.string(from: Date()))\t+\(t)s\t\(m)\n"
        AudioRouter.log("looprix.log: \(m)")
        q.async {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("looprix.log")
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
            else { try? line.write(to: url, atomically: true, encoding: .utf8) }
        }
    }

    static func launchLine() {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        step("launch Looprix \(v) / macOS \(ProcessInfo.processInfo.operatingSystemVersionString) / \(arch) / pid \(getpid())")
    }

    /// Ping the main thread every second. If it has not answered for 5 s, write that down and take a stack sample once
    /// (once per stall; a new stall after recovery is sampled again).
    static func watchMainThread() {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 2, repeating: 1)
        t.setEventHandler {
            DispatchQueue.main.async {
                q.async {
                    lastPong = Date()
                    if reported { reported = false; step("main thread is answering again") }
                }
            }
            let stuck = Date().timeIntervalSince(lastPong)
            if stuck > 5, !reported {
                reported = true
                step("main thread has not answered for \(Int(stuck)) s (menu icon will not respond)")
                sample("hang")
            }
        }
        t.resume(); timer = t
    }

    /// Ask for "system audio recording" permission away from the main thread. The first-run permission dialog can make
    /// Core Audio calls wait for the user; done here, the menu icon keeps working while the dialog is up.
    static func preflightSystemAudio(then done: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let t0 = Date()
            let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
            desc.uuid = UUID(); desc.isPrivate = true
            var tap = AudioObjectID(kAudioObjectUnknown)
            let st = AudioHardwareCreateProcessTap(desc, &tap)
            if st == noErr { AudioHardwareDestroyProcessTap(tap) }
            step(String(format: "system audio check: status %d, %.2f s", st, Date().timeIntervalSince(t0)))
            DispatchQueue.main.async(execute: done)
        }
    }

    /// Quitting must not hang (a hung quit kept the Mac's input on Looprix and left no sound). If the app is still
    /// alive 4 s after a quit starts, take a sample, put the Mac's input back, and exit.
    static func armQuitLimit(restore: @escaping () -> Void) {
        step("quit requested")
        q.async {
            guard !quitArmed else { return }
            quitArmed = true
            q.asyncAfter(deadline: .now() + 4) {
                step("quit is taking over 4 s; exiting by force")
                sample("quit")
                restore()
                exit(0)
            }
        }
    }

    /// The audio paths are built away from the main thread, so a build that never returns would not show up as a hang.
    static func audioBuildStuck(_ seconds: Int) {
        q.async {
            step("audio paths have been building for \(seconds) s")
            sample("build")
        }
    }

    /// Runs /usr/bin/sample on this process for 2 s (blocks the watchdog queue, not the main thread).
    private static func sample(_ tag: String) {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd_HHmmss"
        let path = dir.appendingPathComponent("\(tag)_\(f.string(from: Date())).txt").path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        p.arguments = ["\(getpid())", "2", "-file", path]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); step("sample written: \(path)") }
        catch { step("sample failed: \(error.localizedDescription)") }
    }
}
