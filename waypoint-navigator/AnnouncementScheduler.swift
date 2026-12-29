import Foundation

@MainActor final class AnnouncementScheduler {
    private let playback: any AnnouncementPlayback
    var valid: (Announcement) -> Bool = { _ in false }
    var onCompleted: (Announcement) -> Void = { _ in }
    private(set) var active: Announcement?
    private(set) var pending: Announcement?
    private(set) var lastOutcome: Announcement?
    private var startedWelcomeSessionID: UUID?
    private var startedTerminusSessionID: UUID?

    init(playback: any AnnouncementPlayback) { self.playback = playback }

    func submit(_ event: Announcement) {
        guard valid(event) else { record(event, .discarded); return }
        guard active != nil else { play(event); return }
        if let pending, pending.kinds.contains(.terminus), pending.stop == event.stop,
           event.kinds.contains(.reminder) { record(event, .discarded); return }
        clearPending()
        pending = event
    }

    func clearPending() {
        if let pending { record(pending, .discarded) }
        pending = nil
    }

    func revalidate() {
        if let pending, !valid(pending) { clearPending() }
    }

    func needsTerminus(for sessionID: UUID) -> Bool {
        startedTerminusSessionID != sessionID
    }

    func needsWelcome(for sessionID: UUID) -> Bool {
        startedWelcomeSessionID != sessionID
    }

    func restoreWelcome(for sessionID: UUID) {
        startedWelcomeSessionID = sessionID
    }

    func finishAtDestination(with terminus: Announcement?) {
        clearPending()
        if active?.kinds.contains(.terminus) == true { return }
        stop()
        if let terminus, needsTerminus(for: terminus.sessionID) { play(terminus) }
    }

    func stop() {
        clearPending()
        if let active { record(active, .discarded) }
        active = nil
        playback.stop()
    }

    private func record(_ event: Announcement, _ status: Announcement.Status) {
        var result = event
        result.status = status
        lastOutcome = result
    }

    private func play(_ event: Announcement) {
        active = event
        active?.status = .playing
        let previousWelcomeSessionID = startedWelcomeSessionID
        let previousTerminusSessionID = startedTerminusSessionID
        if event.kinds.contains(.welcome) { startedWelcomeSessionID = event.sessionID }
        if event.kinds.contains(.terminus) { startedTerminusSessionID = event.sessionID }
        do {
            try playback.play(event.parts) { [weak self] success in
                self?.finished(event, success: success)
            }
        } catch {
            startedWelcomeSessionID = previousWelcomeSessionID
            startedTerminusSessionID = previousTerminusSessionID
            finished(event, success: false)
        }
    }

    private func finished(_ event: Announcement, success: Bool) {
        guard active?.id == event.id else { return }
        active = nil
        record(event, success ? .completed : .discarded)
        if success {
            // Arrival may clear pending speech before the next event can play.
            onCompleted(event)
        } else {
            clearPending()
        }
        revalidate()
        if let next = pending {
            pending = nil
            play(next)
        } else { playback.releaseAudio() }
    }
}
