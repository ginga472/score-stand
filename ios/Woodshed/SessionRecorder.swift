import Foundation
import Darwin

/// Records one practice session: every note on/off and pedal message with its time, plus markers
/// from the game (round started, chord played). Saved as JSON in Documents/Sessions, which is also
/// visible in the Files app. Use from the main thread only.
final class SessionRecorder {
    struct Summary: Codable {
        let name: String
        let started: Double      // ms since 1970
        let durationMs: Int
        let notes: Int
        let playingMs: Int
        let pieces: [String]     // scores opened while recording, in order
        let sprintRounds: Int
        let playing: [[Double]]  // stretches of playing, as fractions of the session [start, end]
        let sprint: [[Double]]   // Chord Sprint rounds, the same way
        let paused: [[Double]]   // paused stretches, the same way
        let pausedMs: Int
        let review: String?      // Notes on the session (JSON text), pasted in or synced
        let complete: Bool       // false while it's still recording (or was cut off)
        let mergedFrom: [String] // recordings merged into this one (their files are gone), so notes
                                 // saved on those names later still find their way here
    }

    private(set) var isActive = false
    /// Paused: still the same session, but nothing from the piano is saved until it resumes.
    private(set) var isPaused = false
    private(set) var pausedSince: Date?
    private var pausedTotal: TimeInterval = 0
    private var name = ""
    private var startNs: UInt64 = 0
    private var startDate = Date()
    private var events: [[Int]] = []          // [ms, status, data1, data2]
    private var markers: [[String: Any]] = []
    private var devices: [String] = []
    private var lastSave = Date()
    /// Last time a key was pressed (or the session started). Used to end a forgotten session.
    private(set) var lastActivity = Date()

    static let folder: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Sessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func nanoseconds(_ ticks: UInt64) -> UInt64 {
        ticks * UInt64(timebase.numer) / UInt64(timebase.denom)
    }

    var startedMs: Double { startDate.timeIntervalSince1970 * 1000 }
    /// The file being recorded into, or "" when nothing is recording.
    var currentName: String { isActive ? name : "" }

    func start(devices: [String]) {
        guard !isActive else { return }  // already recording: keep the current session
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        startDate = Date()
        name = "session-\(formatter.string(from: startDate)).json"
        startNs = SessionRecorder.nanoseconds(mach_absolute_time())
        events = []
        markers = []
        self.devices = devices
        isActive = true
        isPaused = false
        pausedSince = nil
        pausedTotal = 0
        lastActivity = Date()
        save(final: false)
    }

    /// Recording time so far, not counting pauses.
    var activeSeconds: TimeInterval {
        guard isActive else { return 0 }
        let current = pausedSince.map { Date().timeIntervalSince($0) } ?? 0
        return max(0, Date().timeIntervalSince(startDate) - pausedTotal - current)
    }

    /// Paused time so far, including the pause going on now.
    var pausedSeconds: TimeInterval {
        pausedTotal + (pausedSince.map { Date().timeIntervalSince($0) } ?? 0)
    }

    func pause() {
        guard isActive, !isPaused else { return }
        addMarker(["k": "pause"])
        isPaused = true
        pausedSince = Date()
        save(final: false)
    }

    func resume() {
        guard isActive, isPaused, let since = pausedSince else { return }
        pausedTotal += Date().timeIntervalSince(since)
        isPaused = false
        pausedSince = nil
        lastActivity = Date()
        addMarker(["k": "resume"])
        save(final: false)
    }

    /// Picks up a session that was still recording when the app was closed (iOS can quit a
    /// background app at any time), as long as it was saved within `within` seconds.
    /// Its timeline keeps following the wall clock, so the gap shows up as a pause.
    func resumeIfRecent(within: TimeInterval) -> Bool {
        reopenNewest(within: within, stopped: false)
    }

    /// Finishes every saved session that was cut off mid-recording (the app was quit and the
    /// session wasn't picked up again), except the one recording now. Its notes and playing are
    /// kept as saved; an "auto_stop_cutoff" marker at its last saved moment says how it ended.
    /// Without this a cut-off session stays incomplete forever and never uploads.
    func finishCutOff() {
        let files = (try? FileManager.default.contentsOfDirectory(at: SessionRecorder.folder,
                                                                 includingPropertiesForKeys: nil)) ?? []
        for url in files where url.pathExtension == "json" && !(isActive && url.lastPathComponent == name) {
            guard let data = try? Data(contentsOf: url),
                  var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["complete"] as? Bool == false else { continue }
            var markers = obj["markers"] as? [[String: Any]] ?? []
            markers.append(["k": "auto_stop_cutoff", "ms": obj["durationMs"] as? Int ?? 0])
            obj["markers"] = markers
            obj["complete"] = true
            guard JSONSerialization.isValidJSONObject(obj),
                  let out = try? JSONSerialization.data(withJSONObject: obj) else { continue }
            try? out.write(to: url, options: .atomic)
        }
    }

    /// Carries on the session that was stopped with "Stop & save" less than `within` seconds ago,
    /// so one practice day stays one session. The time between the stop and now becomes a pause.
    /// A session that ended on its own (20 minutes of silence) is left finished.
    func continueRecent(within: TimeInterval) -> Bool {
        reopenNewest(within: within, stopped: true)
    }

    private func reopenNewest(within: TimeInterval, stopped: Bool) -> Bool {
        guard !isActive else { return false }
        let files = (try? FileManager.default.contentsOfDirectory(at: SessionRecorder.folder,
                                                                 includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let newest = files.filter { $0.pathExtension == "json" }
            .compactMap { url -> (URL, Date)? in
                guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
                return (url, date)
            }
            .max { $0.1 < $1.1 }
        guard let (url, savedAt) = newest, Date().timeIntervalSince(savedAt) < within,
              let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["complete"] as? Bool == !stopped,
              let startedMs = obj["startedEpochMs"] as? Int else { return false }
        var saved = obj["markers"] as? [[String: Any]] ?? []
        if stopped {
            // Only a plain "Stop & save": the last marker is the stop, not an automatic one.
            guard let last = saved.last, last["k"] as? String == "stop",
                  !saved.contains(where: { $0["k"] as? String == "auto_stop_silence" }) else { return false }
            saved = SessionRecorder.stopAsPause(saved, durationMs: obj["durationMs"] as? Int ?? 0)
        }
        let start = Date(timeIntervalSince1970: Double(startedMs) / 1000)
        let elapsedNs = UInt64(max(0, Date().timeIntervalSince(start)) * 1_000_000_000)
        let nowNs = SessionRecorder.nanoseconds(mach_absolute_time())
        guard elapsedNs < nowNs else { return false }
        name = url.lastPathComponent
        startDate = start
        startNs = nowNs - elapsedNs
        events = obj["events"] as? [[Int]] ?? []
        markers = saved
        devices = obj["devices"] as? [String] ?? []
        isActive = true
        // Pauses carry over: a session that was paused when the app closed is still paused.
        isPaused = false
        pausedSince = nil
        pausedTotal = 0
        for m in markers {
            let at = start.addingTimeInterval(Double(m["ms"] as? Int ?? 0) / 1000)
            switch m["k"] as? String {
            case "pause": pausedSince = at
            case "resume": if let p = pausedSince { pausedTotal += at.timeIntervalSince(p) }; pausedSince = nil
            default: break
            }
        }
        isPaused = pausedSince != nil
        lastActivity = Date()
        if stopped {
            addMarker(["k": "continued"])
            resume()  // adds the resume marker and saves
        } else if !isPaused {
            // The time the app was closed becomes a pause, so it doesn't count as practice.
            let closedMs = obj["durationMs"] as? Int ?? 0
            markers.append(["k": "pause", "ms": closedMs, "why": "closed"])
            pausedSince = start.addingTimeInterval(Double(closedMs) / 1000)
            isPaused = true
            addMarker(["k": "resumed"])
            resume()  // adds the resume marker and saves
        } else {
            addMarker(["k": "resumed"])
            save(final: false)
        }
        return true
    }

    /// The recordings merged into a session, oldest first, from its "merged" markers. A session that
    /// was itself merged into another passes its own list along (its markers come with it).
    static func mergedFrom(_ markers: [[String: Any]]) -> [String] {
        var out: [String] = []
        for m in markers where m["k"] as? String == "merged" {
            if let from = m["from"] as? String, !out.contains(from) { out.append(from) }
        }
        return out
    }

    /// Turns a session's closing "stop" marker into the start of a pause, so it can carry on:
    /// any Chord Sprint round the stop closed gets its round_end, and a session stopped while
    /// paused just stays paused. The caller adds the matching "resume".
    static func stopAsPause(_ markers: [[String: Any]], durationMs: Int) -> [[String: Any]] {
        var out = markers
        var stopMs = durationMs
        if let last = out.last, last["k"] as? String == "stop" {
            stopMs = last["ms"] as? Int ?? durationMs
            out.removeLast()
        }
        var roundOpen = false, pausedAlready = false
        for m in out {
            switch m["k"] as? String {
            case "round_start": roundOpen = true
            case "round_end": roundOpen = false
            case "pause": pausedAlready = true
            case "resume": pausedAlready = false
            default: break
            }
        }
        if roundOpen { out.append(["k": "round_end", "ms": stopMs]) }
        if !pausedAlready { out.append(["k": "pause", "ms": stopMs, "why": "stop"]) }
        return out
    }

    /// Joins saved sessions (say, one practice day split by Stop & save) into the earliest one.
    /// The gaps between them become pauses. Notes: the newest notes that carry a plan (else the
    /// newest notes) are kept, since a review of the whole day sits on its last part.
    /// Returns the merged session's name, or nil if the sessions can't be merged.
    func merge(_ names: [String]) -> String? {
        let unique = Array(Set(names))
        guard unique.count >= 2, unique.count <= 12, !(isActive && unique.contains(name)) else { return nil }
        struct Part { let url: URL; let obj: [String: Any]; let started: Int; let duration: Int }
        var parts: [Part] = []
        for n in unique {
            guard let url = url(for: n), let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["complete"] as? Bool == true,
                  let started = obj["startedEpochMs"] as? Int else { return nil }
            parts.append(Part(url: url, obj: obj, started: started, duration: obj["durationMs"] as? Int ?? 0))
        }
        parts.sort { $0.started < $1.started }
        let base = parts[0]
        var events: [[Int]] = []
        var markers: [[String: Any]] = []
        var devices: [String] = []
        var end = 0
        for (i, part) in parts.enumerated() {
            // Where this part starts on the first part's clock; never before the previous one ended.
            let offset = max(part.started - base.started, end)
            if i > 0 {
                markers = SessionRecorder.stopAsPause(markers, durationMs: end)
                markers.append(["k": "resume", "ms": offset])
                markers.append(["k": "merged", "ms": offset, "from": part.url.lastPathComponent])
            }
            for e in part.obj["events"] as? [[Int]] ?? [] where e.count == 4 {
                events.append([e[0] + offset, e[1], e[2], e[3]])
            }
            for m in part.obj["markers"] as? [[String: Any]] ?? [] {
                var shifted = m
                shifted["ms"] = (m["ms"] as? Int ?? 0) + offset
                markers.append(shifted)
            }
            for d in part.obj["devices"] as? [String] ?? [] where !devices.contains(d) { devices.append(d) }
            end = offset + part.duration
        }
        // Pick the notes before anything is written or deleted.
        let notes = parts.reversed().compactMap { part -> [String: Any]? in
            guard let data = try? Data(contentsOf: SessionRecorder.notesURL(for: part.url)) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        var keep = notes.first { $0["plan"] is [String: Any] } ?? notes.first
        var body = base.obj
        body["durationMs"] = end
        body["complete"] = true
        body["devices"] = devices
        body["events"] = events
        body["markers"] = markers
        guard JSONSerialization.isValidJSONObject(body),
              let data = try? JSONSerialization.data(withJSONObject: body),
              (try? data.write(to: base.url, options: .atomic)) != nil else { return nil }
        let merged = base.url.lastPathComponent
        if keep != nil {
            keep!["session"] = merged
            if let text = (try? JSONSerialization.data(withJSONObject: keep!)).flatMap({ String(data: $0, encoding: .utf8) }) {
                _ = saveNotes(text, for: merged)
            }
        } else {
            try? FileManager.default.removeItem(at: SessionRecorder.notesURL(for: base.url))
        }
        for part in parts.dropFirst() {
            try? FileManager.default.removeItem(at: part.url)
            try? FileManager.default.removeItem(at: SessionRecorder.notesURL(for: part.url))
        }
        return merged
    }

    func stop() {
        guard isActive else { return }
        addMarker(["k": "stop"])
        save(final: true)
        isActive = false
        isPaused = false
        pausedSince = nil
        // Record tapped and stopped again without playing or starting a block: nothing to keep.
        let empty = events.isEmpty && !markers.contains { ["plan_start", "round_start", "page"].contains($0["k"] as? String ?? "") }
        if empty && Date().timeIntervalSince(startDate) < 120 {
            try? FileManager.default.removeItem(at: SessionRecorder.folder.appendingPathComponent(name))
        }
    }

    /// Writes what has been recorded so far: when the app goes to the background, and after every
    /// tap that changes the practice (block, metronome), so the file always shows the last one.
    func flush() {
        if isActive { save(final: false) }
    }

    /// Milliseconds from the session start to a host time (mach ticks). Later times are fine too.
    func ms(_ ticks: UInt64) -> Int {
        let ns = SessionRecorder.nanoseconds(ticks)
        return ns > startNs ? Int((ns - startNs) / 1_000_000) : 0
    }

    func add(_ messages: [MIDIInput.Message]) {
        guard isActive, !isPaused else { return }
        for m in messages {
            let kind = m.status & 0xF0
            // Notes, plus sustain / sostenuto / soft pedal.
            guard kind == 0x80 || kind == 0x90 || (kind == 0xB0 && [64, 66, 67].contains(m.data1)) else { continue }
            events.append([ms(m.ticks), Int(m.status), Int(m.data1), Int(m.data2)])
            if kind == 0x90 && m.data2 > 0 { lastActivity = Date() }
        }
        if Date().timeIntervalSince(lastSave) > 30 { save(final: false) }
    }

    func addMarker(_ marker: [String: Any]) {
        guard isActive else { return }
        var entry = marker
        entry["ms"] = ms(mach_absolute_time())
        markers.append(entry)
    }

    private func save(final: Bool) {
        lastSave = Date()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let body: [String: Any] = [
            "version": 1,
            "app": "woodshed",
            "started": iso.string(from: startDate),
            "startedEpochMs": Int(startedMs),
            "durationMs": ms(mach_absolute_time()),
            "complete": final,
            "devices": devices,
            "eventFormat": ["ms", "status", "data1", "data2"],
            "events": events,
            "markers": markers,
        ]
        guard JSONSerialization.isValidJSONObject(body),
              let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        try? data.write(to: SessionRecorder.folder.appendingPathComponent(name), options: .atomic)
    }

    func url(for name: String) -> URL? {
        let url = SessionRecorder.folder.appendingPathComponent(name)
        guard url.lastPathComponent == name, name.hasSuffix(".json"),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    func delete(_ name: String) {
        if let url = url(for: name), !(isActive && name == self.name) {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: SessionRecorder.notesURL(for: url))
        }
    }

    /// Session notes live next to the session: session-….json → session-….notes
    static func notesURL(for session: URL) -> URL {
        session.deletingPathExtension().appendingPathExtension("notes")
    }

    /// Saves notes for a saved session. Only JSON objects of a sensible size are accepted.
    func saveNotes(_ text: String, for name: String) -> Bool {
        guard let url = url(for: name), let data = text.data(using: .utf8), data.count < 100_000,
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { return false }
        return (try? data.write(to: SessionRecorder.notesURL(for: url), options: .atomic)) != nil
    }

    /// Saved sessions, newest first. Playing time counts gaps of up to 5 s between notes.
    func list() -> [Summary] {
        let files = (try? FileManager.default.contentsOfDirectory(at: SessionRecorder.folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { url -> Summary? in
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            let events = obj["events"] as? [[Int]] ?? []
            let onsets = events.filter { $0.count == 4 && $0[1] & 0xF0 == 0x90 && $0[3] > 0 }.map { $0[0] }
            var playing = onsets.isEmpty ? 0 : 1000
            for (a, b) in zip(onsets, onsets.dropFirst()) where b - a <= 5000 { playing += b - a }
            let markers = obj["markers"] as? [[String: Any]] ?? []
            var pieces: [String] = []
            for m in markers where m["k"] as? String == "page" {
                if let score = m["score"] as? String, !pieces.contains(score) { pieces.append(score) }
            }
            let rounds = markers.filter { $0["k"] as? String == "round_start" }.count
            let duration = max(1, obj["durationMs"] as? Int ?? 1)
            let frac = { (ms: Int) -> Double in (Double(min(ms, duration)) / Double(duration) * 1000).rounded() / 1000 }
            // Playing stretches for the timeline: notes less than 10 s apart belong together.
            var spans: [[Double]] = []
            var runStart = onsets.first ?? 0, runEnd = runStart
            for t in onsets.dropFirst() {
                if t - runEnd > 10_000 { spans.append([frac(runStart), frac(runEnd + 1000)]); runStart = t }
                runEnd = t
            }
            if !onsets.isEmpty { spans.append([frac(runStart), frac(runEnd + 1000)]) }
            var sprint: [[Double]] = []
            var roundStart: Int?
            for m in markers {
                let ms = m["ms"] as? Int ?? 0
                switch m["k"] as? String {
                case "round_start": roundStart = ms
                case "round_end", "stop": if let r = roundStart { sprint.append([frac(r), frac(ms)]); roundStart = nil }
                default: break
                }
            }
            var paused: [[Double]] = []
            var pausedMs = 0
            var pauseStart: Int?
            for m in markers {
                let ms = m["ms"] as? Int ?? 0
                switch m["k"] as? String {
                case "pause": pauseStart = ms
                case "resume", "stop":
                    if let p = pauseStart { paused.append([frac(p), frac(ms)]); pausedMs += ms - p; pauseStart = nil }
                default: break
                }
            }
            if let p = pauseStart { paused.append([frac(p), 1]); pausedMs += duration - p }
            return Summary(name: url.lastPathComponent,
                           started: Double(obj["startedEpochMs"] as? Int ?? 0),
                           durationMs: obj["durationMs"] as? Int ?? 0,
                           notes: onsets.count,
                           playingMs: playing,
                           pieces: pieces,
                           sprintRounds: rounds,
                           playing: Array(spans.prefix(200)),
                           sprint: sprint,
                           paused: paused,
                           pausedMs: pausedMs,
                           review: try? String(contentsOf: SessionRecorder.notesURL(for: url), encoding: .utf8),
                           complete: obj["complete"] as? Bool ?? false,
                           mergedFrom: SessionRecorder.mergedFrom(markers))
        }.sorted { $0.started > $1.started }
    }
}
