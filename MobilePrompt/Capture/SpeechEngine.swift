import Foundation
import AVFoundation
import QuartzCore
import Speech

/// Korean speech recognition feeding the aligner.
///
/// Audio can come from two places:
///  - the camera capture session's audio buffers (normal path — lets recording
///    and recognition share one microphone), via `append(_:)`
///  - its own AVAudioEngine tap (fallback when no capture session runs,
///    e.g. the simulator)
///
/// Like the web app's Web Speech adapter, sessions are restarted transparently
/// (on final results, errors, and a periodic timer for server-based
/// recognition). The aligner keeps its cursor across restarts, so they're
/// invisible to the user.
final class SpeechEngine: NSObject {
    enum Status: Equatable { case idle, listening, denied, unavailable, dictationDisabled, interrupted, error(String) }

    /// Last few spoken words (tail), delivered on the main thread.
    var onWords: (([String]) -> Void)?
    var onStatus: ((Status) -> Void)?

    private var recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ko-KR"))

    /// Switch the recognition locale (e.g. "ko-KR", "en-US"). Call before start.
    func setLocale(_ identifier: String) {
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: identifier))
    }
    private let queue = DispatchQueue(label: "speech.engine")
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var audioEngine: AVAudioEngine?
    /// True while this engine (not the capture session) owns the audio session.
    private var activatedSession = false
    private var audioObservers: [NSObjectProtocol] = []
    private var running = false
    private var restartTimer: Timer?
    private let tailWords = 8
    // SFSpeechRecognizer rewrites its partial transcription very aggressively
    // (far noisier than Web Speech interims). Throttling partials keeps that
    // churn from yanking the aligner around; finals always go through.
    private var lastPartialPush: CFTimeInterval = 0
    private let partialInterval: CFTimeInterval = 0.2
    private var lastPushedWords: [String] = []
    /// Newest partial held back by the throttle; delivered when the interval is
    /// up even if the reader has stopped talking by then.
    private var pendingWords: [String]?
    /// Bumped by every partial; lets the "nothing new for a beat" flush notice
    /// that it is out of date.
    private var partialCount = 0
    private let settleInterval: TimeInterval = 0.6
    private var sessionStartedAt: CFTimeInterval = 0
    /// Consecutive session failures with nothing recognized in between.
    /// `SFSpeechRecognitionTask` can fail instantly and forever (dictation
    /// switched off in Settings is the common one); restarting on every error
    /// spins a ~1000-restarts-per-second loop that burns battery and never
    /// recognizes a word, while the UI still reads "listening".
    private var failureStreak = 0
    private let maxFailureStreak = 6
    /// On-device recognition can be refused (kLSRErrorDomain 201) even when
    /// `supportsOnDeviceRecognition` says yes — the assets are present but the
    /// system won't hand them out. Server recognition often still works, so
    /// fall back once before declaring dictation dead.
    private var forceServerRecognition = false

    /// Wait before starting a new session after one ended with an error, and
    /// the failure streak that goes with it. A session that lived for a while
    /// ended normally (the reader paused and the recognizer gave up on the
    /// silence): counting that as a failure left the app deaf for up to 4 s
    /// after a pause, and for good after a few of them. Only sessions that die
    /// at once back off.
    static func retry(afterStreak streak: Int, sessionAge: TimeInterval) -> (streak: Int, delay: TimeInterval) {
        guard sessionAge < 1.0 else { return (0, 0) }
        return (streak + 1, min(0.25 * pow(2, Double(streak)), 4.0))
    }

    static func requestPermission() async -> Bool {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status == .authorized)
            }
        }
    }

    var isOnDevice: Bool { recognizer?.supportsOnDeviceRecognition ?? false }

    /// externalAudio: true when the capture session feeds buffers via append(_:).
    func start(externalAudio: Bool) {
        #if DEBUG
        print("SPX|start|external=\(externalAudio)|recognizer=\(recognizer != nil)|available=\(recognizer?.isAvailable ?? false)|onDevice=\(recognizer?.supportsOnDeviceRecognition ?? false)|locale=\(recognizer?.locale.identifier ?? "-")")
        #endif
        guard let recognizer, recognizer.isAvailable else {
            notify(.unavailable)
            return
        }
        queue.sync {
            running = true
            failureStreak = 0
            forceServerRecognition = false
            beginSessionLocked()
        }
        if !externalAudio {
            startAudioEngine()
        }
        // Server-based recognition dies around the 1-minute mark; rotate the
        // request before that. On-device has no cap, so no timer needed.
        if !isOnDevice {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.running else { return }
                self.restartTimer = Timer.scheduledTimer(withTimeInterval: 50, repeats: true) { [weak self] _ in
                    self?.restartSession()
                }
            }
        }
        notify(.listening)
    }

    func stop() {
        queue.sync {
            running = false
            endSessionLocked()
        }
        DispatchQueue.main.async { [weak self] in
            self?.restartTimer?.invalidate()
            self?.restartTimer = nil
        }
        stopAudioEngine()
        notify(.idle)
    }

    /// Called from the capture session's data queue.
    func append(_ sampleBuffer: CMSampleBuffer) {
        queue.async { [weak self] in
            guard let self else { return }
            #if DEBUG
            self.bufferCount += 1
            let now = CACurrentMediaTime()
            if now - self.lastBufferLog >= 1.0 {
                self.lastBufferLog = now
                print(String(format: "AUD|%.2f|buffers=%d|hasRequest=%d", now, self.bufferCount, self.request != nil ? 1 : 0))
                self.bufferCount = 0
            }
            #endif
            self.request?.appendAudioSampleBuffer(sampleBuffer)
        }
    }

    #if DEBUG
    private var bufferCount = 0
    private var lastBufferLog: CFTimeInterval = 0
    #endif

    // MARK: session lifecycle (on `queue`)

    /// Monotonic session tag. Cancelling a task fires its callback with an
    /// error; without this guard that stale callback would restart (and kill)
    /// the session that REPLACED it — an infinite restart loop with no
    /// recognition output. Callbacks from any session other than the current
    /// one are ignored.
    private var sessionID = 0

    private func beginSessionLocked() {
        sessionID += 1
        let id = sessionID
        sessionStartedAt = CACurrentMediaTime()
        pendingWords = nil
        lastPushedWords = []
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        let onDevice = recognizer?.supportsOnDeviceRecognition == true && !forceServerRecognition
        req.requiresOnDeviceRecognition = onDevice
        #if DEBUG
        print("SPX|session|id=\(id)|onDevice=\(onDevice)|auth=\(SFSpeechRecognizer.authorizationStatus().rawValue)|available=\(recognizer?.isAvailable ?? false)")
        #endif
        request = req
        task = recognizer?.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let result {
                // SFSpeech keeps REWRITING its most recent word(s) as more audio
                // arrives — the dominant source of alignment jitter. Drop the
                // newest segment from partials (finals are stable): the prompt
                // trails by ~one word, which the scroll's creep covers anyway.
                let segments = result.bestTranscription.segments
                let stable = result.isFinal ? segments[...] : segments.dropLast()
                let words = stable.suffix(self.tailWords).map(\.substring)
                let allWords = segments.suffix(self.tailWords).map(\.substring)
                let isFinal = result.isFinal
                self.queue.async {
                    guard id == self.sessionID else { return } // stale session
                    self.failureStreak = 0 // recognition is alive
                    let wait = self.partialInterval - (CACurrentMediaTime() - self.lastPartialPush)
                    if isFinal || wait <= 0 {
                        self.deliverLocked(words, isFinal: isFinal)
                    } else {
                        let scheduled = self.pendingWords != nil
                        self.pendingWords = words
                        if !scheduled {
                            self.queue.asyncAfter(deadline: .now() + wait) {
                                guard id == self.sessionID, let held = self.pendingWords else { return }
                                self.deliverLocked(held, isFinal: false)
                            }
                        }
                    }
                    if isFinal {
                        self.restartLocked(ifStill: id)
                        return
                    }
                    // The reader paused: the newest word won't be rewritten any
                    // more, so stop holding it back.
                    self.partialCount += 1
                    let count = self.partialCount
                    self.queue.asyncAfter(deadline: .now() + self.settleInterval) {
                        guard id == self.sessionID, count == self.partialCount else { return }
                        self.deliverLocked(allWords, isFinal: false)
                    }
                }
            }
            // An error can arrive together with a last partial; the session is
            // over either way. (A final result has already restarted it.)
            if let error, result?.isFinal != true {
                let ns = error as NSError
                #if DEBUG
                print("SPX|error|domain=\(ns.domain)|code=\(ns.code)|\(ns.localizedDescription)")
                #endif
                // "Siri and Dictation are disabled": every future session will
                // fail identically, and `recognizer.isAvailable` does NOT
                // report it — so detect it here and tell the user.
                if ns.domain == "kLSRErrorDomain", ns.code == 201 {
                    self.queue.async {
                        guard id == self.sessionID, self.running else { return }
                        // Retry once on the server recognizer before concluding
                        // that speech is off system-wide.
                        if !self.forceServerRecognition, self.recognizer?.supportsOnDeviceRecognition == true {
                            #if DEBUG
                            print("SPX|fallback|on-device refused, retrying server-based")
                            #endif
                            self.forceServerRecognition = true
                            self.endSessionLocked()
                            self.beginSessionLocked()
                            return
                        }
                        self.running = false
                        self.endSessionLocked()
                        DispatchQueue.main.async {
                            self.restartTimer?.invalidate()
                            self.restartTimer = nil
                        }
                        self.notify(.dictationDisabled)
                    }
                    return
                }
                self.queue.async {
                    guard id == self.sessionID, self.running else { return } // cancelled/stale
                    let next = Self.retry(afterStreak: self.failureStreak,
                                          sessionAge: CACurrentMediaTime() - self.sessionStartedAt)
                    self.failureStreak = next.streak
                    guard self.failureStreak <= self.maxFailureStreak else {
                        self.running = false
                        self.endSessionLocked()
                        self.notify(.error(AppSettings.tr("음성인식을 시작하지 못했어요")))
                        return
                    }
                    self.endSessionLocked()
                    guard next.delay > 0 else {
                        self.beginSessionLocked()
                        return
                    }
                    // Exponential backoff so a persistent failure costs a few
                    // retries, not a spin loop.
                    self.queue.asyncAfter(deadline: .now() + next.delay) {
                        guard self.running, id == self.sessionID else { return }
                        self.beginSessionLocked()
                    }
                }
            }
        }
    }

    /// On `queue`. Hand the latest words to the aligner; repeats carry no new
    /// information and are skipped.
    private func deliverLocked(_ words: [String], isFinal: Bool) {
        pendingWords = nil
        guard !words.isEmpty, words != lastPushedWords else { return }
        let now = CACurrentMediaTime()
        lastPartialPush = now
        lastPushedWords = words
        #if DEBUG
        print(String(format: "STT|%.2f|final=%d|%@", now, isFinal ? 1 : 0, words.joined(separator: " ")))
        #endif
        DispatchQueue.main.async { self.onWords?(words) }
    }

    private func endSessionLocked() {
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }

    /// On `queue`. Restart only if `id` is still the live session.
    private func restartLocked(ifStill id: Int) {
        guard running, id == sessionID else { return }
        endSessionLocked()
        beginSessionLocked()
    }

    private func restartSession() {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.endSessionLocked()
            self.beginSessionLocked()
        }
    }

    // MARK: own microphone (stage mode, simulator)

    /// Mic through AVAudioEngine when no capture session runs. The audio
    /// session is left active across the engine's own stop/start pairs
    /// (language switches restart it every few seconds); `releaseAudioSession`
    /// gives it back when the prompter closes.
    /// Our own audio session (stage mode): also what Picture-in-Picture needs
    /// to exist before it can start, voice or no voice.
    func activateAudioSessionIfNeeded() {
        guard !activatedSession else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            // mixWithOthers: never silence a live-stream or call app that the
            // reader is using alongside the prompter.
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            activatedSession = true
            observeAudioSession()
        } catch {
            #if DEBUG
            print("AUD|session failed|\(error.localizedDescription)")
            #endif
        }
    }

    private func startAudioEngine() {
        do {
            activateAudioSessionIfNeeded()
            let session = AVAudioSession.sharedInstance()
            _ = session

            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                guard let self else { return }
                self.queue.async { self.request?.append(buffer) }
            }
            engine.prepare()
            try engine.start()
            audioEngine = engine
        } catch {
            notify(.error(AppSettings.tr("마이크를 시작하지 못했어요") + ": \(error.localizedDescription)"))
        }
    }

    private func stopAudioEngine() {
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
    }

    /// Deactivate the audio session this engine activated (no-op otherwise).
    func releaseAudioSession() {
        guard activatedSession else { return }
        audioObservers.forEach(NotificationCenter.default.removeObserver)
        audioObservers = []
        activatedSession = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Phone calls, Siri, another app taking the mic, headset changes: the
    /// tap goes dead silently otherwise, with the pill still saying
    /// "listening".
    private func observeAudioSession() {
        let nc = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        audioObservers = [
            nc.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
                guard let self, self.running, self.audioEngine != nil || self.activatedSession else { return }
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                guard let raw, let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                #if DEBUG
                print("AUD|interruption|\(type == .began ? "began" : "ended")")
                #endif
                switch type {
                case .began:
                    self.notify(.interrupted)
                case .ended:
                    self.restartAudioEngine()
                @unknown default:
                    break
                }
            },
            nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
                guard let self, self.running, self.audioEngine != nil else { return }
                let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                guard let raw, let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
                      reason == .oldDeviceUnavailable || reason == .newDeviceAvailable else { return }
                self.restartAudioEngine() // the input format may have changed
            },
            nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { [weak self] _ in
                guard let self, self.running else { return }
                self.activatedSession = false // the system dropped it; set it up again
                self.restartAudioEngine()
            },
            nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
                guard let self, self.running, let engine = self.audioEngine, (note.object as? AVAudioEngine) === engine else { return }
                self.restartAudioEngine()
            },
        ]
    }

    private func restartAudioEngine() {
        guard running else { return }
        stopAudioEngine()
        startAudioEngine()
        restartSession()
        notify(.listening)
    }

    private func notify(_ status: Status) {
        DispatchQueue.main.async { self.onStatus?(status) }
    }
}
