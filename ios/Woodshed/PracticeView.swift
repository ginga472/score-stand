import SwiftUI
import UIKit
import WebKit

struct PracticeView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> PracticeViewController { PracticeViewController() }
    func updateUIViewController(_ controller: PracticeViewController, context: Context) {}
}

/// Hosts the two screens as web views (Music = Score Stand, Chord Sprint), feeds Chord Sprint the
/// piano, and owns practice-session recording so it keeps running whichever screen is showing.
///
/// Pages talk to the app through four message handlers:
///   nav      {to: "music" | "sprint", route?: "#/...", keys?: ["G"] (Chord Sprint keys from a plan block)}
///   session  {cmd: "start" | "stop" | "marker" | "list" | "delete" | "share", ...}
///   practice {cmd: "metronome" | "plan_start" | "plan_end" | "state", ...}
///   store    Chord Sprint settings and stats (JSON string, kept in UserDefaults)
/// and the app calls back window.midiIn(status, d1, d2), window.midiDevices([names]),
/// window.sessionState({recording, startedMs, sessions, event}) and
/// window.practiceState({metronome, plan, event}).
final class PracticeViewController: UIViewController, WKScriptMessageHandler, WKNavigationDelegate {
    enum Screen: String { case music, sprint }
    private static let storeKey = "chordSprintStore"
    private static let screenKey = "lastScreen"

    private let scheme = LocalSchemeHandler()
    private let midi = MIDIInput()
    private let recorder = SessionRecorder()
    private let metronome = Metronome()
    private static let metronomeKey = "metronome"
    private var music: WKWebView!
    private var sprint: WKWebView!
    private var loaded: Set<ObjectIdentifier> = []
    private static let sprintKeys: Set<String> = ["C", "G", "F", "D", "A", "E", "B♭", "E♭"]
    private var pendingSprintKeys: [String]?
    private var screen: Screen = .music
    private let pill = UIButton(type: .system)
    private var pillTimer: Timer?
    private let pills = UIStackView()
    private let metroPill = UIButton(type: .system)
    private let planPill = UIButton(type: .system)

    /// The plan block being worked on, if any: a soft timer, nothing is locked.
    private struct PlanBlock {
        let id: String
        let label: String
        let goal: String
        let minutes: Int
        let started: Date
        var ends: Date
        var chimed = false
        var pos = 0, of = 0                       // "Block 2 of 5"
        var bpm: Int?                             // the block's click: a tempo, or nil = off
        var next: (label: String, meta: String, bpm: Int?)?  // what "Next block" will start
    }
    private var plan: PlanBlock?
    /// The block that ended last, while the plan still has one after it ("Done, take a breather"):
    /// the panel keeps offering "Next block" from it, so you never have to go back to the plan card.
    private var after: (id: String, next: (label: String, meta: String, bpm: Int?))?
    private static let planKey = "runningPlan"
    private var planTimer: Timer?

    override var prefersStatusBarHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.078, green: 0.098, blue: 0.2, alpha: 1)  // theme.css --bg
        let saved = UserDefaults.standard.string(forKey: Self.storeKey) ?? ""
        music = makeWebView(page: "index.html", scrolls: true)
        sprint = makeWebView(page: "chord-sprint/index.html", scrolls: false,
                             extraScript: "window.__nativeStore = \(Self.json(saved));")
        AppLog.start()
        setUpPills()
        restoreMetronome()
        metronome.onStopped = { [weak self] in
            guard let self else { return }
            self.recorder.addMarker(self.metronomeMarker())
            self.recorder.flush()
            self.sendPractice(event: nil)
        }

        midi.onMessages = { [weak self] messages in
            guard let self else { return }
            self.recorder.add(messages)
            guard self.screen == .sprint, self.loaded.contains(ObjectIdentifier(self.sprint)) else { return }
            let calls = messages.map { "window.midiIn(\($0.status),\($0.data1),\($0.data2));" }.joined()
            self.sprint.evaluateJavaScript(calls, completionHandler: nil)
        }
        midi.onDevicesChanged = { [weak self] names in
            self?.recorder.addMarker(["k": "devices", "names": names])
            self?.broadcast("window.midiDevices && window.midiDevices(\(Self.json(names)));")
        }

        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            AppLog.note("app inactive")
            MainActor.assumeIsolated {
                // The click can't sound in the background; stop it so the session file stays true.
                if self?.metronome.isOn == true { self?.setMetronome(on: false) }
                self?.recorder.addMarker(["k": "app_inactive"])
                self?.recorder.flush()
                self?.sprint.evaluateJavaScript("window.screenShown && window.screenShown(false);", completionHandler: nil)
            }
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            AppLog.note("app active")
            MainActor.assumeIsolated {
                guard let self else { return }
                self.recorder.addMarker(["k": "app_active"])
                self.stopIfIdle()
                self.sendSession(event: nil)
                self.tellSprintIfShown()
            }
        }
        center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.recorder.flush() }
        }

        // A session the app was closed in the middle of carries on where it left off.
        if recorder.resumeIfRecent(within: Self.idleLimit) {
            AppLog.note("resumed recording \(recorder.currentName)")
            updatePill()
        }
        // The block that was running when the app closed comes back with its session, so its pill
        // and "Next block" are still there.
        restorePlan()
        // Anything else left mid-recording (the app was quit and not reopened in time) is finished
        // as it stands, so it shows as complete and uploads.
        recorder.finishCutOff()
        planTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickPlan() }
        }
        // The app, not a page, decides when a forgotten session ends: it hears every key on every screen.
        idleTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopIfIdle() }
        }

        show(Screen(rawValue: UserDefaults.standard.string(forKey: Self.screenKey) ?? "") ?? .music)
    }

    // MARK: Web views

    private func makeWebView(page: String, scrolls: Bool, extraScript: String = "") -> WKWebView {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(scheme, forURLScheme: LocalSchemeHandler.scheme)
        let content = config.userContentController
        content.addUserScript(WKUserScript(source: "window.__pianoApp = true;" + extraScript,
                                           injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let relay = WeakMessageHandler(self)
        for name in ["nav", "session", "store", "practice"] { content.add(relay, name: name) }

        let web = WKWebView(frame: view.bounds, configuration: config)
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.isScrollEnabled = scrolls
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.navigationDelegate = self
        #if DEBUG
        web.isInspectable = true  // Safari > Develop on the Mac can inspect the pages
        #endif
        view.addSubview(web)
        web.load(URLRequest(url: LocalSchemeHandler.url(page)))
        return web
    }

    /// Ends the session after 20 minutes without a key pressed, wherever the app is.
    static let idleLimit: TimeInterval = 20 * 60
    private var idleTimer: Timer?

    /// A paused session waits longer (you stepped away on purpose), but not forever.
    static let pausedLimit: TimeInterval = 60 * 60

    private func stopIfIdle() {
        guard recorder.isActive else { return }
        let quiet = recorder.isPaused
            ? Date().timeIntervalSince(recorder.pausedSince ?? Date()) > Self.pausedLimit
            : Date().timeIntervalSince(recorder.lastActivity) > Self.idleLimit
        guard quiet else { return }
        recorder.addMarker(["k": "auto_stop_silence"])
        AppLog.note("recording stopped after silence")
        recorder.stop()
        after = nil
        savePlan()
        sendSession(event: "stopped")
    }

    /// Hands a plan block's keys to Chord Sprint, or keeps them until its page has loaded.
    private func applySprintKeys() {
        guard let keys = pendingSprintKeys, loaded.contains(ObjectIdentifier(sprint)) else { return }
        pendingSprintKeys = nil
        sprint.evaluateJavaScript("window.setKeys && window.setKeys(\(Self.json(keys)));", completionHandler: nil)
    }

    /// Chord Sprint pauses a round while it's off screen.
    private func tellSprintIfShown() {
        guard loaded.contains(ObjectIdentifier(sprint)) else { return }
        sprint.evaluateJavaScript("window.screenShown && window.screenShown(\(screen == .sprint));", completionHandler: nil)
    }

    private func show(_ next: Screen) {
        screen = next
        tellSprintIfShown()
        music.isHidden = next != .music
        sprint.isHidden = next != .sprint
        (next == .music ? music : sprint)?.becomeFirstResponder()  // so a page-turn pedal reaches the reader
        UserDefaults.standard.set(next.rawValue, forKey: Self.screenKey)
        recorder.addMarker(["k": "screen", "to": next.rawValue])
        view.bringSubviewToFront(pills)
    }

    private func broadcast(_ js: String) {
        for web in [music, sprint] where web != nil && loaded.contains(ObjectIdentifier(web!)) {
            web!.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded.insert(ObjectIdentifier(webView))
        if webView == sprint { applySprintKeys(); tellSprintIfShown() }
        webView.evaluateJavaScript("window.midiDevices && window.midiDevices(\(Self.json(midi.sourceNames())));", completionHandler: nil)
        sendSession(event: nil)
        sendPractice(event: nil)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loaded.remove(ObjectIdentifier(webView))
        webView.reload()
    }

    /// Only the bundled pages may load. Links to the web open in Safari instead.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .cancel }
        switch url.scheme {
        case LocalSchemeHandler.scheme where url.host == LocalSchemeHandler.host:
            return .allow
        case "about", "blob", "data":
            return .allow
        case "https" where navigationAction.navigationType == .linkActivated:
            _ = await UIApplication.shared.open(url)
            return .cancel
        default:
            return .cancel
        }
    }

    // MARK: Messages from the pages

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name != "store" {
            let body = message.body as? [String: Any]
            let what = (body?["cmd"] as? String) ?? (body?["to"] as? String) ?? ""
            let detail = what == "menu" || what == "marker" ? " \(body?["action"] ?? body?["k"] ?? "")" : ""
            if what != "list" && !(what == "marker" && body?["k"] as? String == "chord") {
                AppLog.note("page → \(message.name) \(what)\(detail)")
            }
        }
        switch message.name {
        case "store":
            if let body = message.body as? String { UserDefaults.standard.set(body, forKey: Self.storeKey) }
        case "nav":
            guard let body = message.body as? [String: Any], let to = body["to"] as? String, let next = Screen(rawValue: to) else { break }
            // Optional page inside the Music screen, e.g. "#/sessions". Only plain hash paths are accepted.
            if next == .music, let route = body["route"] as? String,
               route.range(of: "^#/[A-Za-z0-9/_-]*$", options: .regularExpression) != nil {
                music.evaluateJavaScript("location.hash = \(Self.json(route));", completionHandler: nil)
            }
            // Optional Chord Sprint keys from a plan block, e.g. ["G"]. Only known key names pass.
            if next == .sprint, let keys = body["keys"] as? [String] {
                let ok = keys.filter { Self.sprintKeys.contains($0) }
                if !ok.isEmpty { pendingSprintKeys = ok; applySprintKeys() }
            }
            if next != screen { show(next) }
        case "session":
            if let body = message.body as? [String: Any] { handleSession(body) }
        case "practice":
            if let body = message.body as? [String: Any] { handlePractice(body) }
        default:
            break
        }
    }

    private func handleSession(_ body: [String: Any]) {
        switch body["cmd"] as? String {
        case "start":
            guard !recorder.isActive else { sendSession(event: nil); break }  // a second tap never restarts a session
            startRecording()
        case "stop":
            recorder.stop()
            after = nil
            savePlan()
            sendSession(event: "stopped")
        case "pause":
            pauseRecording()
        case "resume":
            resumeRecording()
        case "marker":
            var marker = body
            marker.removeValue(forKey: "cmd")
            recorder.addMarker(marker)
        case "list":
            sendSession(event: nil)
        case "delete":
            if let name = body["name"] as? String { recorder.delete(name) }
            sendSession(event: nil)
        case "share":
            if let name = body["name"] as? String, let url = recorder.url(for: name) { share(url) }
        case "merge":
            // Join one day's recordings into its first one (the Sessions screen offers this).
            let names = (body["names"] as? [Any] ?? []).compactMap { $0 as? String }
            let merged = recorder.merge(names)
            music.evaluateJavaScript("window.sessionsMerged && window.sessionsMerged(\(Self.json(merged.map { $0 as Any } ?? NSNull())));", completionHandler: nil)
            sendSession(event: nil)
        case "notes":
            guard let name = body["name"] as? String, let text = body["text"] as? String else { break }
            let ok = recorder.saveNotes(text, for: name)
            music.evaluateJavaScript("window.notesSaved && window.notesSaved(\(ok));", completionHandler: nil)
            sendSession(event: nil)
        case "read":
            // A saved session's file, for uploading to your Supabase account.
            guard let name = body["name"] as? String else { break }
            let text = recorder.url(for: name).flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            music.evaluateJavaScript("window.sessionFile && window.sessionFile(\(Self.json(name)), \(Self.json(text.map { $0 as Any } ?? NSNull())));", completionHandler: nil)
        case "paste":
            // Reading the clipboard shows iOS's own "Allow Paste" prompt.
            let text = UIPasteboard.general.string ?? ""
            music.evaluateJavaScript("window.pastedText && window.pastedText(\(Self.json(text)));", completionHandler: nil)
        default:
            break
        }
    }

    private func sendSession(event: String?) {
        let sessions = recorder.list().map {
            ["name": $0.name, "started": $0.started, "durationMs": $0.durationMs, "notes": $0.notes, "playingMs": $0.playingMs,
             "pieces": $0.pieces, "sprintRounds": $0.sprintRounds,
             "playing": $0.playing, "sprint": $0.sprint, "paused": $0.paused, "pausedMs": $0.pausedMs,
             "review": $0.review.map { $0 as Any } ?? NSNull(),
             "complete": $0.complete, "mergedFrom": $0.mergedFrom] as [String: Any]
        }
        var state: [String: Any] = ["recording": recorder.isActive, "paused": recorder.isPaused,
                                    "activeMs": recorder.activeSeconds * 1000, "startedMs": recorder.startedMs, "sessions": sessions]
        if let event { state["event"] = event }
        broadcast("window.sessionState && window.sessionState(\(Self.json(state)));")
        updatePill()
    }

    private func share(_ url: URL) {
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        sheet.popoverPresentationController?.permittedArrowDirections = []
        (presentedViewController ?? self).present(sheet, animated: true)
    }

    // MARK: Pills along the bottom (visible on every screen): plan timer, metronome, recording

    private func setUpPills() {
        pills.axis = .horizontal
        pills.spacing = 10
        pills.alignment = .center
        pills.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pills)
        NSLayoutConstraint.activate([
            pills.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            pills.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10),
        ])
        style(planPill, background: UIColor(red: 1, green: 0.741, blue: 0.349, alpha: 1),     // theme.css --accent
              foreground: UIColor(red: 0.169, green: 0.102, blue: 0.02, alpha: 1))
        style(metroPill, background: UIColor(red: 0.157, green: 0.188, blue: 0.345, alpha: 1), // --raised
              foreground: UIColor(red: 0.957, green: 0.925, blue: 0.863, alpha: 1))
        style(pill, background: UIColor(red: 0.85, green: 0.22, blue: 0.2, alpha: 1), foreground: .white)
        planPill.addTarget(self, action: #selector(planPillTapped), for: .touchUpInside)
        metroPill.addTarget(self, action: #selector(metroPillTapped), for: .touchUpInside)
        pill.addTarget(self, action: #selector(pillTapped), for: .touchUpInside)
        for p in [planPill, metroPill, pill] { p.isHidden = true; pills.addArrangedSubview(p) }
    }

    private func style(_ button: UIButton, background: UIColor, foreground: UIColor) {
        var config = UIButton.Configuration.filled()
        config.baseBackgroundColor = background
        config.baseForegroundColor = foreground
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14)
        button.configuration = config
    }

    private func setTitle(_ button: UIButton, _ text: String) {
        var title = AttributedString(text)
        title.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        button.configuration?.attributedTitle = title
    }

    private func updatePill() {
        pill.isHidden = !recorder.isActive
        pillTimer?.invalidate()
        pillTimer = nil
        guard recorder.isActive else { return }
        refreshPillTitle()
        pillTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPillTitle() }
        }
    }

    private func refreshPillTitle() {
        let seconds = Int(recorder.activeSeconds)  // pauses don't count
        let clock = seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
        pill.configuration?.baseBackgroundColor = recorder.isPaused
            ? UIColor(red: 0.42, green: 0.44, blue: 0.56, alpha: 1)   // grey while paused
            : UIColor(red: 0.85, green: 0.22, blue: 0.2, alpha: 1)
        setTitle(pill, recorder.isPaused ? "❚❚  Paused \(clock) · tap to resume" : "●  Recording \(clock)")
    }

    /// Something came up: stop saving notes (and the click) until you're back. The plan timer waits too.
    private func pauseRecording() {
        guard recorder.isActive, !recorder.isPaused else { return }
        if metronome.isOn { setMetronome(on: false) }
        recorder.pause()
        sendSession(event: "paused")
        tickPlan()
        sendPractice(event: nil)
    }

    private func resumeRecording() {
        guard recorder.isPaused, let since = recorder.pausedSince else { return }
        if var block = plan {
            block.ends = block.ends.addingTimeInterval(Date().timeIntervalSince(since))
            plan = block
        }
        recorder.resume()
        sendSession(event: "resumed")
        tickPlan()
        sendPractice(event: nil)
    }

    /// Both the red recording pill and the amber plan pill open one panel, drawn by the page that's
    /// showing (js/practice.js, so it wears the Dusk theme): next block, done, +5 min, pause, stop.
    @objc private func pillTapped() { showPanel() }

    private func showPanel() {
        guard recorder.isActive || plan != nil else { return }
        var info: [String: Any] = ["paused": recorder.isPaused, "activeMs": recorder.activeSeconds * 1000]
        if let b = plan {
            let now = recorder.isPaused ? (recorder.pausedSince ?? Date()) : Date()
            info["plan"] = ["label": b.label, "goal": b.goal, "min": b.minutes, "pos": b.pos, "of": b.of,
                            "bpm": b.bpm ?? 0,  // 0 = this block has the click off
                            "leftMs": max(0, b.ends.timeIntervalSince(now) * 1000),
                            "next": b.next.map { ["label": $0.label, "meta": $0.meta, "bpm": $0.bpm ?? 0] as [String: Any] as Any } ?? NSNull()] as [String: Any]
        } else if let a = after {
            // No block running, but the plan has one after the last: offer it here too.
            info["after"] = ["label": a.next.label, "meta": a.next.meta, "bpm": a.next.bpm ?? 0] as [String: Any]
        }
        let web: WKWebView = screen == .music ? music : sprint
        let js = "window.WoodshedPractice ? window.WoodshedPractice.menu(\(Self.json(info))) : false"
        guard loaded.contains(ObjectIdentifier(web)) else { showFallbackPanel(); return }
        web.evaluateJavaScript(js) { [weak self] result, _ in
            MainActor.assumeIsolated { if (result as? Bool) != true { self?.showFallbackPanel() } }
        }
    }

    /// Only if the page can't draw the panel (still loading): the plain system version, so stopping always works.
    private func showFallbackPanel() {
        let alert = UIAlertController(title: plan?.label ?? "Recording", message: nil, preferredStyle: .alert)
        if plan?.next != nil || (plan == nil && after != nil) {
            alert.addAction(UIAlertAction(title: "Next block", style: .default) { [weak self] _ in self?.panelAction("next") })
        }
        if plan != nil {
            alert.addAction(UIAlertAction(title: "Done with this block", style: .default) { [weak self] _ in self?.endPlan(reason: "done") })
        }
        alert.addAction(UIAlertAction(title: recorder.isPaused ? "Resume" : "Pause", style: .default) { [weak self] _ in
            self?.panelAction(self?.recorder.isPaused == true ? "resume" : "pause")
        })
        alert.addAction(UIAlertAction(title: "Stop & save", style: .default) { [weak self] _ in self?.panelAction("stop") })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(alert, animated: true)
    }

    private func panelAction(_ action: String) {
        switch action {
        case "next":
            // End this block (it counts as done), then the Music screen starts the next one in the
            // plan: its timer, its score and page, or Chord Sprint. Recording carries straight on.
            // With no block running, carry on after the block that ended last.
            let from: String
            if let block = plan { from = block.id; endPlan(reason: "done") }
            else if let a = after { from = a.id }
            else { break }
            guard loaded.contains(ObjectIdentifier(music)) else { AppLog.note("next block: music page not loaded"); break }
            music.evaluateJavaScript("(window.planNext && window.planNext(\(Self.json(from)))), true;") { _, error in
                if let error { AppLog.note("next block: planNext failed: \(error.localizedDescription)") }
            }
        case "done":
            endPlan(reason: "done")
        case "extend":
            extendPlan()
        case "pause":
            pauseRecording()
        case "resume":
            resumeRecording()
        case "stop":
            guard recorder.isActive else { break }
            recorder.stop()
            after = nil
            savePlan()
            sendSession(event: "stopped")
        default:
            break
        }
    }

    // MARK: Metronome and plan blocks

    private func startRecording() {
        recorder.start(devices: midi.sourceNames())
        recorder.addMarker(["k": "screen", "to": screen.rawValue])
        if metronome.isOn { recorder.addMarker(metronomeMarker()) }
        if let plan { recorder.addMarker(["k": "plan_start", "id": plan.id, "label": plan.label, "min": plan.minutes, "continued": true]) }
        sendSession(event: "started")
    }

    /// After SessionRecorder.continueRecent: note what's on now, as a fresh start would.
    private func continueRecording() {
        recorder.addMarker(["k": "screen", "to": screen.rawValue])
        if metronome.isOn { recorder.addMarker(metronomeMarker()) }
        sendSession(event: "resumed")
    }

    private func handlePractice(_ body: [String: Any]) {
        switch body["cmd"] as? String {
        case "metronome":
            var s = metronome.settings
            if let v = body["bpm"] as? Double { s.bpm = Int(v.rounded()) }
            if let v = body["beats"] as? Double { s.beats = Int(v) }
            if let v = body["sub"] as? Double { s.sub = Int(v) }
            if let v = body["volume"] as? Double { s.volume = v }
            setMetronome(on: body["on"] as? Bool ?? metronome.isOn, settings: s)
        case "plan_start":
            startPlan(body)
        case "plan_end":
            endPlan(reason: Self.text(body["reason"], 20) == "skipped" ? "skipped" : "done")
        case "menu":
            panelAction(Self.text(body["action"], 20))
        default:
            sendPractice(event: nil)
        }
    }

    private func setMetronome(on: Bool, settings: Metronome.Settings? = nil) {
        let wasOn = metronome.isOn, before = metronome.settings
        metronome.update(on: on, settings: settings ?? before)
        let s = metronome.settings
        UserDefaults.standard.set(["bpm": s.bpm, "beats": s.beats, "sub": s.sub, "volume": s.volume] as [String: Any], forKey: Self.metronomeKey)
        // Volume alone doesn't change the timing, so it isn't worth a marker.
        var timing = s
        timing.volume = before.volume
        if metronome.isOn != wasOn || timing != before {
            AppLog.note("metronome \(metronome.isOn ? "on at \(s.bpm)" : "off")")
            recorder.addMarker(metronomeMarker())
            recorder.flush()
        }
        sendPractice(event: nil)
    }

    private func restoreMetronome() {
        guard let saved = UserDefaults.standard.dictionary(forKey: Self.metronomeKey) else { return }
        var s = Metronome.Settings()
        if let v = saved["bpm"] as? Int { s.bpm = v }
        if let v = saved["beats"] as? Int { s.beats = v }
        if let v = saved["sub"] as? Int { s.sub = v }
        if let v = saved["volume"] as? Double { s.volume = v }
        metronome.update(on: false, settings: s)
    }

    /// What goes in the session file: clicks fall every 60000 / bpm / sub ms, forwards and backwards
    /// from downbeatMs (beat 1 of a bar), until the next metronome marker.
    private func metronomeMarker() -> [String: Any] {
        let s = metronome.settings
        guard metronome.isOn else { return ["k": "metronome", "on": false] }
        return ["k": "metronome", "on": true, "bpm": s.bpm, "beats": s.beats, "sub": s.sub,
                "downbeatMs": recorder.ms(metronome.nextDownbeatTicks()), "latencyMs": metronome.latencyMs]
    }

    /// A plan block's click tempo from the page: 20-240 bpm, or nil (off).
    private static func tempo(_ value: Any?) -> Int? {
        guard let v = value as? Double, v >= 20, v <= 240 else { return nil }
        return Int(v.rounded())
    }

    private static func text(_ value: Any?, _ limit: Int) -> String {
        String(((value as? String) ?? "").prefix(limit))
    }

    private func startPlan(_ body: [String: Any]) {
        if plan != nil { endPlan(reason: "switched") }
        let minutes = min(60, max(1, Int((body["min"] as? Double ?? 10).rounded())))
        var block = PlanBlock(id: Self.text(body["id"], 80), label: Self.text(body["label"], 120),
                              goal: Self.text(body["goal"], 200), minutes: minutes,
                              started: Date(), ends: Date().addingTimeInterval(Double(minutes) * 60))
        if let pos = body["pos"] as? Double, let of = body["of"] as? Double, pos >= 1, pos <= of, of <= 20 {
            block.pos = Int(pos)
            block.of = Int(of)
        }
        if let next = body["next"] as? [String: Any], !Self.text(next["label"], 120).isEmpty {
            block.next = (Self.text(next["label"], 120), Self.text(next["meta"], 160), Self.tempo(next["bpm"]))
        }
        // A plan block is practice worth reviewing: record it if nothing is recording yet.
        // Stopped a few minutes ago (say, at the end of the last block)? Carry on that session
        // instead of starting another, so one practice day stays one session.
        if !recorder.isActive {
            if recorder.continueRecent(within: Self.idleLimit) { continueRecording() } else { startRecording() }
        } else if recorder.isPaused { resumeRecording() }
        block.bpm = Self.tempo(body["bpm"])
        plan = block
        after = nil
        AppLog.note("block start \(block.id) \"\(block.label)\" click \(block.bpm.map(String.init) ?? "off")")
        var marker: [String: Any] = ["k": "plan_start", "id": block.id, "label": block.label, "min": minutes,
                                     "metronome": block.bpm != nil]
        if let bars = body["bars"] as? String { marker["bars"] = String(bars.prefix(40)) }
        // Each block sets the metronome: on at the block's tempo if the plan gives one, off if not.
        if let bpm = block.bpm {
            marker["bpm"] = bpm
            var s = metronome.settings
            s.bpm = bpm
            recorder.addMarker(marker)
            setMetronome(on: true, settings: s)
        } else {
            // No tempo in the plan for this block: the click goes off, so a tempo left over from
            // the last block doesn't run on. It can still be turned on from the ♩ button.
            recorder.addMarker(marker)
            if metronome.isOn { setMetronome(on: false) }
        }
        recorder.flush()
        savePlan()
        tickPlan()
        sendPractice(event: nil)
    }

    private func endPlan(reason: String) {
        guard let block = plan else { return }
        plan = nil
        if let n = block.next { after = (id: block.id, next: n) } else { after = nil }
        AppLog.note("block end \(block.id) \(reason)")
        recorder.addMarker(["k": "plan_end", "id": block.id, "reason": reason,
                            "playedMin": (Date().timeIntervalSince(block.started) / 6).rounded() / 10])
        recorder.flush()
        savePlan()
        tickPlan()
        sendPractice(event: ["planEnded": block.id, "reason": reason])
    }

    /// Keeps the running block (and the one after the last block) with the session it belongs to,
    /// so a relaunch that carries the session on brings back the plan pill and "Next block".
    private func savePlan() {
        let nextDict = { (n: (label: String, meta: String, bpm: Int?)) -> [String: Any] in
            ["label": n.label, "meta": n.meta, "bpm": n.bpm ?? 0]
        }
        var saved: [String: Any] = ["session": recorder.currentName]
        if let b = plan {
            var d: [String: Any] = ["id": b.id, "label": b.label, "goal": b.goal, "min": b.minutes,
                                    "started": b.started.timeIntervalSince1970, "ends": b.ends.timeIntervalSince1970,
                                    "chimed": b.chimed, "pos": b.pos, "of": b.of, "bpm": b.bpm ?? 0]
            if let n = b.next { d["next"] = nextDict(n) }
            saved["plan"] = d
        }
        if let a = after { saved["after"] = ["id": a.id, "next": nextDict(a.next)] as [String: Any] }
        if saved["plan"] == nil && saved["after"] == nil {
            UserDefaults.standard.removeObject(forKey: Self.planKey)
        } else {
            UserDefaults.standard.set(saved, forKey: Self.planKey)
        }
    }

    private func restorePlan() {
        guard let saved = UserDefaults.standard.dictionary(forKey: Self.planKey) else { return }
        // Only with the same session: a new session starts without a block.
        guard recorder.isActive, saved["session"] as? String == recorder.currentName else {
            UserDefaults.standard.removeObject(forKey: Self.planKey)
            return
        }
        let nextOf = { (value: Any?) -> (label: String, meta: String, bpm: Int?)? in
            guard let n = value as? [String: Any], let label = n["label"] as? String, !label.isEmpty else { return nil }
            let bpm = n["bpm"] as? Int ?? 0
            return (label, n["meta"] as? String ?? "", bpm > 0 ? bpm : nil)
        }
        if let d = saved["plan"] as? [String: Any], let id = d["id"] as? String,
           let started = d["started"] as? Double, let ends = d["ends"] as? Double {
            var b = PlanBlock(id: id, label: d["label"] as? String ?? "", goal: d["goal"] as? String ?? "",
                              minutes: d["min"] as? Int ?? 10, started: Date(timeIntervalSince1970: started),
                              ends: Date(timeIntervalSince1970: ends))
            b.chimed = d["chimed"] as? Bool ?? false
            b.pos = d["pos"] as? Int ?? 0
            b.of = d["of"] as? Int ?? 0
            let bpm = d["bpm"] as? Int ?? 0
            b.bpm = bpm > 0 ? bpm : nil
            b.next = nextOf(d["next"])
            plan = b
            recorder.addMarker(["k": "plan_start", "id": b.id, "label": b.label, "min": b.minutes, "continued": true,
                                "metronome": b.bpm != nil])
            AppLog.note("restored block \(b.id)")
        }
        if let a = saved["after"] as? [String: Any], let id = a["id"] as? String, let n = nextOf(a["next"]) {
            after = (id: id, next: n)
        }
        tickPlan()
    }

    private func tickPlan() {
        guard var block = plan else { planPill.isHidden = true; return }
        let now = recorder.isPaused ? (recorder.pausedSince ?? Date()) : Date()  // the timer waits while paused
        let left = Int(block.ends.timeIntervalSince(now).rounded(.up))
        if left <= 0 {
            if !block.chimed {
                block.chimed = true
                plan = block
                metronome.chime()
                recorder.addMarker(["k": "plan_time_up", "id": block.id])
                savePlan()
                sendPractice(event: nil)
            }
            setTitle(planPill, block.next != nil ? "◎  Time's up · next block ›" : "◎  Time's up · \(block.label)")
        } else {
            setTitle(planPill, String(format: "◎  %@ · %d:%02d", block.label, left / 60, left % 60))
        }
        planPill.isHidden = false
    }

    @objc private func planPillTapped() { showPanel() }

    private func extendPlan() {
        guard var b = plan else { return }
        b.ends = max(b.ends, Date()).addingTimeInterval(5 * 60)
        b.chimed = false
        plan = b
        recorder.addMarker(["k": "plan_extend", "id": b.id, "min": 5])
        savePlan()
        tickPlan()
        sendPractice(event: nil)
    }

    @objc private func metroPillTapped() {
        setMetronome(on: false)
    }

    private func sendPractice(event: [String: Any]?) {
        let s = metronome.settings
        metroPill.isHidden = !metronome.isOn
        if metronome.isOn { setTitle(metroPill, "♩ = \(s.bpm)  ■") }
        var state: [String: Any] = [
            "metronome": ["on": metronome.isOn, "bpm": s.bpm, "beats": s.beats, "sub": s.sub, "volume": s.volume] as [String: Any],
            "plan": plan.map { ["id": $0.id, "label": $0.label, "endsMs": $0.ends.timeIntervalSince1970 * 1000,
                                "over": $0.chimed, "paused": recorder.isPaused,
                                "leftMs": max(0, $0.ends.timeIntervalSince(recorder.pausedSince ?? Date()) * 1000)] as [String: Any] as Any } ?? NSNull(),
        ]
        if let event { state["event"] = event }
        broadcast("window.practiceState && window.practiceState(\(Self.json(state)));")
    }

    static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed),
              let text = String(data: data, encoding: .utf8) else { return "null" }
        return text
    }
}

/// Lets the pages message the controller without the web views keeping it alive.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}
