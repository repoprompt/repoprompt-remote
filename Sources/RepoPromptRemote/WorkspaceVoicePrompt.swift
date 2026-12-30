import AVFoundation
import OSLog
import WebRTC

/// Output-only, deliberately separate from WebRTC's duplex audio unit. All calls on main.
@MainActor
final class WorkspaceVoicePrompt: NSObject, AVSpeechSynthesizerDelegate {
    private static let log = Logger(subsystem: "com.repoprompt.remote", category: "WorkspaceVoiceAudio")
    private let synthesizer = AVSpeechSynthesizer()
    private var utterance: AVSpeechUtterance?
    private var timeout: Task<Void, Never>?
    private var completion: (() -> Void)?
    private var ownsActivation = false
    private var promptStyleObservation: NSKeyValueObservation?

    override init() {
        super.init()
        synthesizer.usesApplicationAudioSession = true
        synthesizer.delegate = self
    }

    func play(_ text: String, onFinish: @escaping () -> Void) -> Bool {
        let rtc = RTCAudioSession.sharedInstance()
        rtc.lockForConfiguration()
        defer { rtc.unlockForConfiguration() }
        let session = rtc.session
        // The manual audio flag isn't a teardown acknowledgement. Don't race WebRTC's
        // release or borrow its activation. .short/.none don't allow spoken updates.
        guard !rtc.isAudioEnabled, !rtc.isActive, !ownsActivation,
              session.promptStyle == .normal else { return false }
        do {
            try rtc.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers])
            guard session.promptStyle == .normal else { return false }
            try rtc.setActive(true)
            ownsActivation = true
        } catch {
            Self.log.notice("Workspace Voice output activation was unavailable.")
            return false
        }
        guard session.promptStyle == .normal else {
            deactivateLocked(rtc)
            return false
        }
        let speech = AVSpeechUtterance(string: text)
        utterance = speech
        completion = onFinish
        promptStyleObservation = session.observe(\.promptStyle, options: [.new]) { [weak self] _, change in
            guard let style = change.newValue, style != .normal else { return }
            DispatchQueue.main.async { [weak self] in
                guard AVAudioSession.sharedInstance().promptStyle != .normal else { return }
                self?.stop()
            }
        }
        synthesizer.speak(speech)
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            self?.stop()
        }
        return true
    }

    func stop() {
        let finished = completion
        let hadSpeech = utterance != nil
        utterance = nil
        completion = nil
        promptStyleObservation = nil
        timeout?.cancel()
        timeout = nil
        if hadSpeech { synthesizer.stopSpeaking(at: .immediate) }
        if ownsActivation {
            let rtc = RTCAudioSession.sharedInstance()
            rtc.lockForConfiguration()
            deactivateLocked(rtc)
            rtc.unlockForConfiguration()
        }
        finished?()
    }

    private func deactivateLocked(_ rtc: RTCAudioSession) {
        guard ownsActivation else { return }
        ownsActivation = false
        do {
            try rtc.setActive(false) // Balances our activation; WebRTC requests notify-others.
        } catch {
            Self.log.error("Workspace Voice output session deactivation reported an error.")
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        didStop(utterance)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        didStop(utterance)
    }

    private nonisolated func didStop(_ utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        DispatchQueue.main.async { [weak self] in
            guard let self, let utterance = self.utterance, ObjectIdentifier(utterance) == id else { return }
            self.stop()
        }
    }
}
