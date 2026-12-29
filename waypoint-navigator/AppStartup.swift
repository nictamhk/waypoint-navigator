import Foundation
import NavigationCore
import Observation

nonisolated enum StartupStage: Equatable, Sendable {
    static let routeAnimationSeconds = 0.26

    case openingDatabase
    case checkingForDrive
    case loadingRoutes
    case buildingStopLibrary
    case preparingHome
    case restoringDrive

    var routeProgress: Double {
        switch self {
        // Wait to animate until the recovery lookup rules out a pending drive.
        case .openingDatabase, .checkingForDrive, .restoringDrive: 0
        case .loadingRoutes: 0.24
        case .buildingStopLibrary: 0.66
        case .preparingHome: 1
        }
    }
}

nonisolated struct StartupResult: Sendable {
    var routes: [SavedRoute] = []
    var stopLibrary = StopLibrary()
    var recentRouteIDs: [UUID] = []
    var interruptedDrive: InterruptedDrive?
    var existingUse: Bool?
    var libraryError: String?
    var recoveryError: String?
}

@MainActor @Observable
final class AppStartup {
    struct Presentation {
        let navigation: AppNavigation
        let existingUse: Bool?
    }

    private static var hasStartedScene = false
    private(set) var showsSplash = !AppStartup.hasStartedScene
    private(set) var stage: StartupStage = .openingDatabase
    private(set) var isReady = false
    private(set) var presentation: Presentation?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var splashUsesReducedMotion: Bool?
    @ObservationIgnored private var finalStageShownAt: ContinuousClock.Instant?

    func start() {
        guard task == nil, presentation == nil else { return }
        showsSplash = !Self.hasStartedScene
        Self.hasStartedScene = true
        let storedPreferences = Bundle.main.bundleIdentifier.flatMap {
            UserDefaults.standard.persistentDomain(forName: $0)
        } ?? [:]
        let profileKeys = [DrivePreferences.driverKey, DrivePreferences.companyKey, DrivePreferences.orderKey,
                           DrivePreferences.customLanguagesKey, DrivePreferences.bilingualNamesKey, "roadTripUsesOpenStreetMap"]
        let hasProfile = profileKeys.contains { storedPreferences[$0] != nil }
        task = Task.detached(priority: .userInitiated) { [weak self] in
            let result = await StartupLoader.load(database: .local, hasProfile: hasProfile) { [weak self] stage in
                await self?.report(stage)
            }
            await self?.finish(result)
        }
    }

    func splashDidAppear(reduceMotion: Bool) {
        guard splashUsesReducedMotion == nil else { return }
        splashUsesReducedMotion = reduceMotion
        if stage == .preparingHome { finalStageShownAt = .now }
    }

    private func report(_ stage: StartupStage) {
        self.stage = stage
        if stage == .preparingHome, splashUsesReducedMotion != nil { finalStageShownAt = .now }
    }

    private func finish(_ result: StartupResult) async {
        let ready = Presentation(navigation: AppNavigation(startup: result), existingUse: result.existingUse)
        isReady = true
        if showsSplash, result.interruptedDrive == nil, result.libraryError == nil, result.recoveryError == nil,
           let reduceMotion = splashUsesReducedMotion, let finalStageShownAt {
            let animation = reduceMotion ? Duration.zero : .seconds(StartupStage.routeAnimationSeconds)
            let handoff = finalStageShownAt + animation + .milliseconds(120)
            if handoff > .now { try? await ContinuousClock().sleep(until: handoff) }
        }
        presentation = ready
        task = nil
    }
}

enum StartupLoader {
    nonisolated static func load(database: RouteDatabase, hasProfile: Bool,
                                 report: @Sendable (StartupStage) async -> Void) async -> StartupResult {
        var result = StartupResult()
        let db: SQLiteDatabase
        do {
            db = try database.connection()
        } catch {
            result.libraryError = error.localizedDescription
            return result
        }

        await report(.checkingForDrive)
        do {
            result.interruptedDrive = try DriveHistoryStore(database: database).interruptedDrive(at: .now, in: db)
        } catch {
            result.recoveryError = error.localizedDescription
        }

        let isRecovering = result.interruptedDrive != nil
        await report(isRecovering ? .restoringDrive : .loadingRoutes)
        do {
            result.routes = SavedRouteStore.sortedByRouteNumber(try database.loadAll(in: db))
            result.recentRouteIDs = try database.recentRouteIDs(in: db)
        } catch {
            result.libraryError = error.localizedDescription
        }

        if !isRecovering { await report(.buildingStopLibrary) }
        result.stopLibrary = StopLibrary(routes: result.routes)
        if !isRecovering { await report(.preparingHome) }
        if hasProfile || isRecovering || !result.routes.isEmpty {
            result.existingUse = true
        } else if result.libraryError == nil, result.recoveryError == nil {
            do {
                result.existingUse = try db.query("""
                    SELECT EXISTS(SELECT 1 FROM routes) OR EXISTS(SELECT 1 FROM runs WHERE mode = 'live')
                    """).first?.first?.int == 1
            } catch {
                result.libraryError = error.localizedDescription
            }
        }
        return result
    }
}
