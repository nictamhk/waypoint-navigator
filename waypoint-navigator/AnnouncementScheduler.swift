import Foundation

@MainActor final class AnnouncementScheduler {
    private let playback: any AnnouncementPlayback
    var valid: (Announcement) -> Bool = { _ in false }
    private(set) var active: Announcement?
    private(set) var pending: Announcement?
    private(set) var lastOutcome: Announcement?

    init(playback: any AnnouncementPlayback) { self.playback = playback }

    func submit(_ event: Announcement) {
        guard valid(event) else { record(event, .discarded); return }
        guard active != nil else { play(event); return }
        if let pending, pending.kinds.contains(.terminus), pending.stop == event.stop,
           event.kinds == [.reminder] { record(event, .discarded); return }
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
        do {
            try playback.play(event.parts) { [weak self] success in
                self?.finished(event, success: success)
            }
        } catch { finished(event, success: false) }
    }

    private func finished(_ event: Announcement, success: Bool) {
        guard active?.id == event.id else { return }
        active = nil
        record(event, success ? .completed : .discarded)
        if !success { clearPending() }
        revalidate()
        if let next = pending {
            pending = nil
            play(next)
        } else { playback.releaseAudio() }
    }
}
