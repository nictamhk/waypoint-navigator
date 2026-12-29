import UIKit

/// The idle timer is app-wide. Overlapping requests share it until the last one finishes.
@MainActor
enum ScreenAwake {
    private static var requests: Set<UUID> = []
    private static var previousSetting = false

    static func acquire(_ id: UUID) {
        if requests.isEmpty {
            previousSetting = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
        }
        requests.insert(id)
    }

    static func release(_ id: UUID) {
        guard requests.remove(id) != nil, requests.isEmpty else { return }
        UIApplication.shared.isIdleTimerDisabled = previousSetting
    }

    static func during<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T {
        let id = UUID()
        acquire(id)
        defer { release(id) }
        return try await operation()
    }
}
