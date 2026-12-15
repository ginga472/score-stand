import Foundation
import Darwin

/// A small diagnostic log for when something goes wrong mid-practice: what the app was doing
/// (pages' messages, plan blocks, metronome, audio engine, app switches), uncaught exceptions with
/// their stack, and main-thread hangs. Written to Documents/Logs/woodshed.log, which shows in the
/// Files app (On My iPad > Woodshed > Logs) and can be copied from the Mac with devicectl.
/// Nothing leaves the device. Safe to call from any thread.
enum AppLog {
    private static let queue = DispatchQueue(label: "woodshed.applog")
    private static let maxBytes = 512 * 1024

    static let folder: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    private static let file = folder.appendingPathComponent("woodshed.log")
    private static let previous = folder.appendingPathComponent("woodshed.1.log")

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    /// The last thing noted, kept for the hang watchdog's report.
    private static let lastLock = NSLock()
    private static var _last = ""
    static var last: String {
        lastLock.lock(); defer { lastLock.unlock() }
        return _last
    }

    static func note(_ text: String) {
        let now = Date()
        lastLock.lock(); _last = text; lastLock.unlock()
        queue.async { write("\(stamp.string(from: now))  \(text)\n") }
    }

    /// Writes straight away, for a crash about to happen.
    static func noteNow(_ text: String) {
        queue.sync { write("\(stamp.string(from: Date()))  \(text)\n") }
    }

    private static func write(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? Int, size > maxBytes {
            try? fm.removeItem(at: previous)
            try? fm.moveItem(at: file, to: previous)
        }
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: file)
        }
    }

    // MARK: Crashes and hangs

    private static var heartbeat = Metronome.now()
    private static let beatLock = NSLock()
    private static var watchdog: DispatchSourceTimer?
    private static var beatTimer: Timer?

    /// Call once at launch, on the main thread.
    static func start() {
        let info = Bundle.main.infoDictionary
        note("launch \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))")
        NSSetUncaughtExceptionHandler { e in
            AppLog.noteNow("CRASH uncaught exception \(e.name.rawValue): \(e.reason ?? "")\n    last: \(AppLog.last)\n    "
                           + e.callStackSymbols.prefix(40).joined(separator: "\n    "))
        }
        // The main thread ticks a heartbeat; a background timer notices when it stops ticking.
        beatTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            beatLock.lock(); heartbeat = Metronome.now(); beatLock.unlock()
        }
        var stuckSince: UInt64?
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 2, repeating: 1)
        timer.setEventHandler {
            beatLock.lock(); let beat = heartbeat; beatLock.unlock()
            let now = Metronome.now()
            let quietSec = now > beat ? Double(Metronome.nanoseconds(now - beat)) / 1e9 : 0
            if quietSec > 3 {
                if stuckSince == nil {
                    stuckSince = beat
                    note("HANG main thread has not responded for \(Int(quietSec)) s; last: \(last)")
                }
            } else if let since = stuckSince {
                let took = now > since ? Double(Metronome.nanoseconds(now - since)) / 1e9 : 0
                note("hang over after about \(Int(took.rounded())) s")
                stuckSince = nil
            }
        }
        timer.resume()
        watchdog = timer
    }
}
