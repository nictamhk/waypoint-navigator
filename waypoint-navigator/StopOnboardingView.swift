import CoreLocation
import MapKit
import NavigationCore
import SwiftUI
import UIKit

struct StopOnboardingView: View {
    let locationManager: LocationManager
    let onboarding: OnboardingProgress
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    @Environment(\.locale) private var locale
    @AppStorage(OnboardingCity.preferenceKey) private var cityID = ""
    @State private var step: OnboardingProgress.Step = .welcome
    @State private var usesCity = false
    @State private var showsCities = false
    @State private var showsWelcome = false
    @State private var demoSoundEnabled = true
    @State private var profile = Profile()
    @FocusState private var focusedProfileField: ProfileField?

    private enum ProfileField: Hashable { case driver, company }

    private var requestsLocation: Bool {
        step == .location && locationManager.authorizationStatus == .notDetermined && !usesCity
    }

    private var canContinueWhileCaching: Bool { step == .location && locationManager.isAuthorized }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TransitOnboardingProgress(step: step)
                Spacer(minLength: 12)
                Button("Skip") {
                    onboarding.skip()
                    onDismiss()
                }
                .accessibilityIdentifier("onboarding.skip")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .frame(maxWidth: 680)
            Group {
                if step == .drive {
                    OnboardingDriveDemo(soundEnabled: $demoSoundEnabled)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            switch step {
                            case .welcome: OnboardingWelcome()
                            case .location: locationPage
                            case .routes: OnboardingRouteModes()
                            case .drive: EmptyView()
                            case .profile: profilePage
                            }
                        }
                        .frame(maxWidth: 600)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity)
                    }
                    .defaultScrollAnchor(step == .welcome ? .center : .top, for: .alignment)
                    .scrollDismissesKeyboard(.interactively)
                }
            }
            .id(step)
            .frame(maxHeight: .infinity)

            HStack {
                if let previous = OnboardingProgress.Step(rawValue: step.rawValue - 1) {
                    Button("Back", systemImage: "chevron.left") { step = previous }
                        .accessibilityIdentifier("onboarding.back")
                }
                Spacer()
                primaryButton
                    .buttonStyle(OnboardingContinueStyle(highlighted: canContinueWhileCaching))
                    .accessibilityIdentifier("onboarding.continue")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: 680)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(.white)
        .tint(.white)
        .background { LaunchLandscape() }
        .allowsHitTesting(!showsWelcome)
        .accessibilityHidden(showsWelcome)
        .overlay {
            if showsWelcome {
                OnboardingDriverWelcome(driverName: profile.driverName) {
                    showsWelcome = false
                    advance()
                }
            }
        }
        .sheet(isPresented: $showsCities) { OnboardingCityPicker(selection: $cityID) }
        .interactiveDismissDisabled()
    }

    @ViewBuilder private var primaryButton: some View {
        if requestsLocation {
            Button("Allow Location", systemImage: "location.fill", action: locationManager.requestWhenInUseAuthorization)
        } else if canContinueWhileCaching {
            Button("Continue", systemImage: "arrow.right", action: advance)
                .accessibilityHint("Map downloads continue in the background.")
        } else if step == .profile {
            Button("Finish Setup", systemImage: "checkmark") {
                focusedProfileField = nil
                if profile.hasBadge { showsWelcome = true } else { advance() }
            }
        } else {
            Button("Continue", systemImage: "arrow.right", action: advance)
        }
    }

    private func advance() {
        if step == .profile { profile.saveChanges() }
        switch onboarding.advance(from: step) {
        case .page(let next): step = next
        case .completed: onDismiss()
        }
    }

    private var locationPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            OnboardingHeading("Set Up Location", symbol: "location.circle.fill",
                              description: "Allow location to find routes near you and prepare maps for your area.")
            if locationManager.isAuthorized {
                Label("You can continue. Map downloads run in the background.", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.mint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            OnboardingCacheMap(coordinate: cacheMapCoordinate, showsUserLocation: locationManager.isAuthorized)
            if locationManager.isAuthorized {
                Label("Preparing maps up to 20 km from your location", systemImage: "map")
                    .font(.headline)
                if locationManager.accuracyAuthorization == .reducedAccuracy {
                    Text("Approximate location is enough for maps. Drives need Precise Location for reliable announcements and route matching.")
                        .foregroundStyle(.white.opacity(0.9))
                    settingsButton
                }
            } else if usesCity || locationManager.isDenied {
                Text("Choose a city to centre the map and prepare maps for that area. You can continue without choosing one.")
                    .foregroundStyle(.white.opacity(0.9))
                Button { showsCities = true } label: {
                    Label {
                        if let city = OnboardingCity.selected(cityID) {
                            Text(city.title(in: locale))
                        } else {
                            Text("Choose a City")
                        }
                    } icon: {
                        Image(systemName: "building.2")
                    }
                }
                .buttonStyle(.bordered)
                if locationManager.isDenied {
                    settingsButton
                } else {
                    Button("Allow Location", action: locationManager.requestWhenInUseAuthorization)
                }
            } else {
                Button("Use a City Instead") { usesCity = true }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var cacheMapCoordinate: GeoCoordinate? {
        if locationManager.isAuthorized { return locationManager.userCoordinate.map(GeoCoordinate.init) }
        return OnboardingCity.selected(cityID)?.coordinate
    }

    private var settingsButton: some View {
        Button("Open Settings", systemImage: "gearshape") {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
        .buttonStyle(.bordered)
    }

    private var profilePage: some View {
        VStack(alignment: .leading, spacing: 14) {
            OnboardingHeading("Make It Yours", symbol: "person.crop.rectangle",
                              description: "Set up your driver profile and announcement languages.")
            Text("Drive Profile").font(.headline)
            VStack(alignment: .leading, spacing: 10) {
                profileField("Driver Name", text: $profile.driver, contentType: .name, field: .driver)
                profileField("Company Name", text: $profile.company, contentType: .organizationName, field: .company)
            }
            .padding(14)
            .background(.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 17))
            if profile.hasBadge {
                TransitEmployeeBadge(driver: profile.driverName, company: profile.companyName)
            }
            AnnouncementLanguageOptions(order: $profile.order, customLanguages: $profile.languages, compact: true)
        }
    }

    private func profileField(_ title: LocalizedStringKey, text: Binding<String>,
                              contentType: UITextContentType, field: ProfileField) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.subheadline.weight(.semibold))
            TextField(title, text: text)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.words)
                .textContentType(contentType)
                .foregroundStyle(Color.primary)
                .tint(.accentColor)
                .focused($focusedProfileField, equals: field)
        }
    }

    private struct Profile {
        private let defaults = UserDefaults.standard
        private let originalDriver: String
        private let originalCompany: String
        private let originalOrder: AnnouncementOrder
        private let originalLanguages: String?
        var driver: String
        var company: String
        var order: AnnouncementOrder
        var languages: String?

        init() {
            let defaults = UserDefaults.standard
            originalDriver = defaults.string(forKey: DrivePreferences.driverKey) ?? ""
            originalCompany = defaults.string(forKey: DrivePreferences.companyKey) ?? ""
            originalOrder = defaults.string(forKey: DrivePreferences.orderKey).flatMap(AnnouncementOrder.init(rawValue:)) ?? .automatic
            originalLanguages = defaults.string(forKey: DrivePreferences.customLanguagesKey)
            driver = originalDriver
            company = originalCompany
            order = originalOrder
            languages = originalLanguages
        }

        var driverName: String { driver.trimmingCharacters(in: .whitespacesAndNewlines) }
        var companyName: String { company.trimmingCharacters(in: .whitespacesAndNewlines) }
        var hasBadge: Bool { !driverName.isEmpty && !companyName.isEmpty }

        func saveChanges() {
            if driver != originalDriver, !driverName.isEmpty { defaults.set(driverName, forKey: DrivePreferences.driverKey) }
            if company != originalCompany, !companyName.isEmpty { defaults.set(companyName, forKey: DrivePreferences.companyKey) }
            if order != originalOrder { defaults.set(order.rawValue, forKey: DrivePreferences.orderKey) }
            if languages != originalLanguages { defaults.set(languages, forKey: DrivePreferences.customLanguagesKey) }
        }
    }
}

private struct OnboardingDriverWelcome: View {
    let driverName: String
    let onContinue: () -> Void

    @Environment(\.locale) private var locale
    @State private var playback = AudioPlaybackController()

    private var greeting: String {
        String(localized: LocalizedStringResource("Welcome aboard, \(driverName)!", locale: locale))
    }

    private var sendOff: String {
        String(localized: LocalizedStringResource("We wish you a pleasant journey.", locale: locale))
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                LaunchBrandIcon(size: 64)
                Text(greeting)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(sendOff)
                    .font(.body)
                Button("Let's Go", systemImage: "arrow.right", action: onContinue)
                    .buttonStyle(OnboardingContinueStyle(highlighted: false))
                    .padding(.top, 4)
            }
            .multilineTextAlignment(.center)
            .foregroundStyle(.white)
            .padding(24)
            .frame(maxWidth: 360)
            .background {
                RoundedRectangle(cornerRadius: 26)
                    .fill(LinearGradient(colors: [Color(red: 0.03, green: 0.29, blue: 0.56),
                                                  Color(red: 0.02, green: 0.32, blue: 0.27)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .strokeBorder(.white.opacity(0.45), lineWidth: 1)
            }
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
        .background { Color.black.opacity(0.48).ignoresSafeArea() }
        .task {
            let language = AnnouncementLanguage(interfaceLocale: locale)
            let message = [greeting, sendOff].joined(separator: language == .yue ? "" : " ")
            try? playback.play([SpeechPart(text: message, voice: language.voice)]) { _ in
                playback.releaseAudio()
            }
        }
        .onDisappear { playback.stop() }
    }
}

struct TransitEmployeeBadge: View {
    @Binding private var driver: String
    @Binding private var company: String
    private let allowsEditing: Bool
    private let statistics: TripHistoryStore.DriverBadgeMetrics?

    init(driver: String, company: String) {
        _driver = .constant(driver)
        _company = .constant(company)
        allowsEditing = false
        statistics = nil
    }

    init(driver: Binding<String>, company: Binding<String>, statistics: TripHistoryStore.DriverBadgeMetrics?) {
        _driver = driver
        _company = company
        allowsEditing = true
        self.statistics = statistics
    }

    var body: some View {
        HStack(alignment: .center, spacing: 15) {
            Image(systemName: "bus.fill")
                .font(.title2)
                .padding(12)
                .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Group {
                    if allowsEditing {
                        BadgeNameField(title: "Company Name", name: $company,
                                       fallback: DrivePreferences.defaultCompany, contentType: .organizationName)
                    } else {
                        Text(company)
                    }
                }
                .font(.subheadline.weight(.semibold))
                Group {
                    if allowsEditing {
                        BadgeNameField(title: "Driver Name", name: $driver,
                                       fallback: DrivePreferences.defaultDriver, contentType: .name)
                    } else {
                        Text(driver)
                    }
                }
                .font(.title2.bold())
                Text("Driver").font(.caption).textCase(.uppercase)
                if let statistics {
                    let hours = Measurement(value: statistics.duration / 3_600, unit: UnitDuration.hours)
                        .formatted(.measurement(width: .wide, usage: .asProvided,
                                                numberFormatStyle: .number.precision(.fractionLength(0...1))))
                    let lines = String(localized: "\(statistics.lines) lines")
                    let stops = String(localized: "\(statistics.stops) stops")
                    Text("Driven \(hours) | Served \(lines), \(stops)")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.9))
                    if !statistics.frequentLines.isEmpty {
                        RouteChipRows {
                            ForEach(statistics.frequentLines) { line in
                                RouteNumberChip(number: line.number, color: line.color, compact: true)
                                    .accessibilityLabel("Route \(line.number)")
                            }
                        }
                        .padding(.top, 2)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .foregroundStyle(.white)
        .background {
            RoundedRectangle(cornerRadius: 16)
                .fill(LinearGradient(colors: [Color(red: 0.04, green: 0.22, blue: 0.53),
                                              Color(red: 0.02, green: 0.34, blue: 0.37)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        .accessibilityElement(children: allowsEditing ? .contain : .combine)
        .accessibilityIdentifier("driver.badge")
    }
}

private struct BadgeNameField: View {
    let title: LocalizedStringKey
    @Binding var name: String
    let fallback: String
    let contentType: UITextContentType
    @State private var draft: String?
    @FocusState private var focused: Bool

    var body: some View {
        TextField(title, text: Binding(get: { draft ?? name }, set: { draft = $0 }),
                  prompt: Text(title).foregroundStyle(.white.opacity(0.7)))
            .textFieldStyle(.plain)
            .textInputAutocapitalization(.words)
            .textContentType(contentType)
            .submitLabel(.done)
            .tint(.white)
            .focused($focused)
            .padding(.trailing, 24)
            .overlay(alignment: .trailing) {
                Button {
                    focused = true
                } label: {
                    Image(systemName: "pencil")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.7))
                        .frame(width: 22, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
            }
            .onSubmit {
                saveDraft()
                focused = false
            }
            .onChange(of: focused) { _, isFocused in
                if !isFocused { saveDraft() }
            }
            .onDisappear(perform: saveDraft)
    }

    private func saveDraft() {
        guard let draft else { return }
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        name = trimmed.isEmpty ? fallback : trimmed
        self.draft = nil
    }
}

private struct TransitOnboardingProgress: View {
    let step: OnboardingProgress.Step
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let colors: [Color] = [.blue, .teal, .green, .orange, .red]

    var body: some View {
        GeometryReader { geometry in
            let span = max(0, geometry.size.width - 28)
            let interval = span / CGFloat(colors.count - 1)
            ZStack(alignment: .topLeading) {
                Capsule().fill(.secondary.opacity(0.22))
                    .frame(width: span, height: 4)
                    .position(x: 14 + span / 2, y: 32)
                Capsule().fill(Color.accentColor)
                    .frame(width: interval * CGFloat(step.rawValue), height: 4)
                    .offset(x: 14, y: 30)
                ForEach(colors.indices, id: \.self) { index in
                    let reached = index <= step.rawValue
                    Circle().fill(.background).overlay {
                        Circle().strokeBorder(reached ? colors[index] : Color.secondary.opacity(0.4), lineWidth: 3)
                    }
                    .frame(width: 14, height: 14)
                    .position(x: 14 + interval * CGFloat(index), y: 32)
                }
                Image(systemName: "mappin.circle.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .red)
                    .position(x: 14 + interval * CGFloat(step.rawValue), y: 12)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: step)
        }
        .frame(maxWidth: 420)
        .frame(height: 41)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Onboarding progress")
        .accessibilityValue("Step \(step.rawValue + 1) of \(colors.count)")
    }
}

struct OnboardingHeading: View {
    let title: LocalizedStringKey
    let symbol: String
    let description: LocalizedStringKey

    init(_ title: LocalizedStringKey, symbol: String, description: LocalizedStringKey) {
        self.title = title
        self.symbol = symbol
        self.description = description
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Image(systemName: symbol)
                .font(.largeTitle)
                .foregroundStyle(.cyan)
                .accessibilityHidden(true)
            Text(title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
            Text(description).foregroundStyle(.white.opacity(0.9))
        }
    }
}

private struct OnboardingWelcome: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawsRoute = false

    var body: some View {
        VStack(spacing: 12) {
            LaunchBrandIcon()
                .shadow(color: .black.opacity(0.24), radius: 14, y: 6)
            LaunchWordmark()
            LaunchRouteLine(progress: drawsRoute || reduceMotion ? 1 : 0, playsWelcomeSequence: true)
            Text("Build routes, follow your stops, and hear automatic announcements as you drive.")
                .font(.callout)
                .padding(.horizontal, 8)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .onAppear { drawsRoute = true }
    }
}

private struct OnboardingRouteModes: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsModes = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            OnboardingHeading("Build Your Route", symbol: "point.topleft.down.to.point.bottomright.curvepath",
                              description: "Choose a route-building mode for the trip you have in mind.")
            mode("Manual", symbol: "mappin.and.ellipse", color: .cyan,
                 description: "Place and arrange each stop yourself.", index: 0)
            mode("Automatic", symbol: "wand.and.stars", color: .mint,
                 description: "Choose a start and destination. Stops Along suggests stops along the way.", index: 1)
            mode("Road Trip", symbol: "road.lanes", color: .yellow,
                 description: "Plan a longer intercity drive with stops spaced for the journey.", index: 2)
        }
        .onAppear { showsModes = true }
    }

    private func mode(_ title: LocalizedStringKey, symbol: String, color: Color,
                      description: LocalizedStringKey, index: Int) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.title2)
                .foregroundStyle(color)
                .frame(width: 48, height: 48)
                .background(color.opacity(0.13), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline)
                Text(description).font(.subheadline).foregroundStyle(.white.opacity(0.9))
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 16))
        .opacity(showsModes || reduceMotion ? 1 : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.336).delay(Double(index) * 0.156), value: showsModes)
    }
}

private struct OnboardingContinueStyle: ButtonStyle {
    let highlighted: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline.weight(.bold))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(minHeight: 48)
            .foregroundStyle(highlighted ? Color(red: 0.04, green: 0.19, blue: 0.20) : .white)
            .background {
                Capsule().fill(
                    LinearGradient(colors: highlighted ? [Color(red: 0.72, green: 1, blue: 0.83),
                                                          Color(red: 0.38, green: 0.92, blue: 0.73)]
                                                       : [Color(red: 0.02, green: 0.42, blue: 0.80),
                                                          Color(red: 0.02, green: 0.24, blue: 0.61)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .strokeBorder(.white.opacity(0.85), lineWidth: 2)
                .shadow(color: .black.opacity(0.27), radius: 7, y: 4)
            }
            .opacity(configuration.isPressed ? 0.76 : 1)
    }
}
