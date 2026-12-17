import Foundation
import Testing
@testable import waypoint_navigator

@MainActor
struct OnboardingProgressTests {
    @Test func presentsOnFirstLaunchAndDefersForExistingUsersOrDrives() throws {
        try withDefaults { defaults in
            let progress = OnboardingProgress(defaults: defaults)
            #expect(progress.shouldPresent(existingUser: false, driveInProgress: false))
            #expect(!progress.shouldPresent(existingUser: true, driveInProgress: false))
            #expect(!progress.shouldPresent(existingUser: false, driveInProgress: true))

            progress.begin()
            let relaunched = OnboardingProgress(defaults: defaults)
            // A partially completed setup takes precedence over evidence of prior use.
            #expect(relaunched.shouldPresent(existingUser: true, driveInProgress: false))
            #expect(!relaunched.shouldPresent(existingUser: true, driveInProgress: true))
        }
    }

    @Test func completesAfterFivePagesAndPersistsAcrossLaunches() throws {
        try withDefaults { defaults in
            let progress = OnboardingProgress(defaults: defaults)
            #expect(progress.advance(from: .welcome) == .page(.location))
            #expect(progress.advance(from: .location) == .page(.routes))
            #expect(progress.advance(from: .routes) == .page(.drive))
            #expect(progress.advance(from: .drive) == .page(.profile))
            #expect(!progress.hasCompleted)
            #expect(progress.advance(from: .profile) == .completed)
            #expect(!OnboardingProgress(defaults: defaults).shouldPresent(existingUser: false, driveInProgress: false))
        }
    }

    @Test func skippingPersistsWithoutChangingStoredPreferences() throws {
        try withDefaults { defaults in
            defaults.set("Saved driver", forKey: "driverName")
            defaults.set("en,fr", forKey: "announcementLanguages")
            let progress = OnboardingProgress(defaults: defaults)
            progress.begin()
            #expect(progress.skip() == .completed)
            #expect(OnboardingProgress(defaults: defaults).hasCompleted)
            #expect(defaults.string(forKey: "driverName") == "Saved driver")
            #expect(defaults.string(forKey: "announcementLanguages") == "en,fr")
        }
    }

    private func withDefaults(_ work: (UserDefaults) throws -> Void) throws {
        let suite = "OnboardingProgressTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try work(defaults)
    }
}
