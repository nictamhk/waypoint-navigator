import SwiftUI

struct OnboardingProgress: DynamicProperty {
    enum Step: Int, CaseIterable {
        case welcome, location, routes, drive, profile
    }

    enum Transition: Equatable {
        case page(Step)
        case completed
    }

    @AppStorage private(set) var hasCompleted: Bool
    @AppStorage private(set) var hasStarted: Bool

    init(defaults: UserDefaults? = nil) {
        _hasCompleted = AppStorage(wrappedValue: false, "onboardingCompleted", store: defaults)
        _hasStarted = AppStorage(wrappedValue: false, "onboardingStarted", store: defaults)
    }

    func shouldPresent(existingUser: Bool, driveInProgress: Bool) -> Bool {
        !hasCompleted && !driveInProgress && (hasStarted || !existingUser)
    }

    func begin() { hasStarted = true }

    func advance(from step: Step) -> Transition {
        if let next = Step(rawValue: step.rawValue + 1) { return .page(next) }
        return finish()
    }

    @discardableResult
    func skip() -> Transition { finish() }

    @discardableResult
    func finish() -> Transition {
        hasCompleted = true
        return .completed
    }
}
