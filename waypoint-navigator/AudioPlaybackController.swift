import AVFoundation

@MainActor protocol AnnouncementPlayback: AnyObject {
    func play(_ parts: [SpeechPart], completion: @escaping (Bool) -> Void) throws
    func stop()
    func releaseAudio()
}

@MainActor final class AudioPlaybackController: NSObject, AnnouncementPlayback, AVSpeechSynthesizerDelegate {
    private let speech = AVSpeechSynthesizer()
    private let audio = AVAudioSession.sharedInstance()
    private var activated = false
    private var interrupted = false
    private var last: ObjectIdentifier?
    private var completion: ((Bool) -> Void)?

    override init() {
        super.init()
        speech.delegate = self
        speech.usesApplicationAudioSession = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(interruption), name: AVAudioSession.interruptionNotification, object: audio)
        center.addObserver(self, selector: #selector(routeChanged), name: AVAudioSession.routeChangeNotification, object: audio)
        center.addObserver(self, selector: #selector(mediaReset), name: AVAudioSession.mediaServicesWereResetNotification, object: audio)
    }

    func play(_ parts: [SpeechPart], completion: @escaping (Bool) -> Void) throws {
        guard !interrupted, !parts.isEmpty else { throw CancellationError() }
        if !activated {
            try audio.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers])
            try audio.setActive(true)
            activated = true
        }
        self.completion = completion
        for part in parts {
            let utterance = AVSpeechUtterance(string: part.text)
            utterance.voice = Self.preferredVoice(for: part.voice)
            utterance.preUtteranceDelay = part.pauseBefore
            utterance.postUtteranceDelay = part.pauseAfter
            last = ObjectIdentifier(utterance)
            speech.speak(utterance)
        }
    }

    private static func preferredVoice(for language: String) -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == language }
        return voices.first { $0.quality == .premium }
            ?? voices.first { $0.quality == .enhanced }
            ?? voices.first { $0.quality == .default }
            ?? AVSpeechSynthesisVoice(language: language)
            ?? (language == "zh-HK" ? AVSpeechSynthesisVoice(language: "yue-HK") : nil)
    }

    func stop() {
        last = nil
        completion = nil
        speech.stopSpeaking(at: .immediate)
        releaseAudio()
    }

    func releaseAudio() {
        guard activated else { return }
        try? audio.setActive(false, options: .notifyOthersOnDeactivation)
        activated = false
    }

    private func finish(_ success: Bool) {
        let handler = completion
        last = nil
        completion = nil
        handler?(success)
    }

    @objc nonisolated private func interruption(_ note: Notification) {
        guard let value = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
        Task { @MainActor in
            interrupted = value == AVAudioSession.InterruptionType.began.rawValue
            if interrupted { abortPlayback() }
        }
    }

    @objc nonisolated private func routeChanged(_ note: Notification) {
        let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
            Task { @MainActor in abortPlayback() }
        }
    }

    @objc nonisolated private func mediaReset() {
        Task { @MainActor in interrupted = false; abortPlayback() }
    }

    private func abortPlayback() {
        let handler = completion
        stop()
        handler?(false)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let identity = ObjectIdentifier(utterance)
        Task { @MainActor in
            if last == identity { finish(true) }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let identity = ObjectIdentifier(utterance)
        Task { @MainActor in
            if last == identity { abortPlayback() }
        }
    }
}
