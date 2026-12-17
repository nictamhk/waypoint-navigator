import SwiftUI

struct StartupSplash: View {
    let stage: StartupStage
    let isReady: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsStatus = false

    private var showsWordmark: Bool {
        stage == .buildingStopLibrary || stage == .preparingHome || stage == .restoringDrive
    }

    var body: some View {
        GeometryReader { viewport in
            if viewport.size.width > viewport.size.height {
                HStack(spacing: 24) {
                    icon
                    details
                }
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ZStack {
                    Image("LaunchNativeArtwork")
                        .resizable()
                        .scaledToFill()
                        .frame(width: viewport.size.width, height: viewport.size.height)
                        .clipped()
                        .accessibilityHidden(true)
                    details
                        .frame(maxWidth: min(460, viewport.size.width - 40))
                        .position(x: viewport.size.width / 2, y: viewport.size.height / 2 + 91)
                }
            }
        }
        .ignoresSafeArea()
        .foregroundStyle(.white)
        .background { LaunchLandscape() }
        .task {
            do {
                try await Task.sleep(for: .seconds(3))
                showsStatus = true
            } catch {
                return
            }
        }
    }

    private var icon: some View {
        LaunchBrandIcon(size: 112, rounded: false)
    }

    private var details: some View {
        VStack(spacing: 6) {
            LaunchWordmark()
                .opacity(showsWordmark ? 1 : 0)
                .accessibilityHidden(!showsWordmark)
                .animation(reduceMotion || stage == .restoringDrive ? nil : .easeOut(duration: 0.2), value: showsWordmark)
            LaunchRouteLine(progress: stage.routeProgress)
            Text(status)
                .font(.callout.weight(.medium))
                .multilineTextAlignment(.center)
                .opacity(showsStatus && !isReady ? 1 : 0)
                .accessibilityHidden(!showsStatus || isReady)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var status: LocalizedStringKey {
        switch stage {
        case .openingDatabase: "Opening the route database…"
        case .checkingForDrive: "Checking for an interrupted drive…"
        case .loadingRoutes: "Loading saved routes…"
        case .buildingStopLibrary: "Preparing the Stop Library…"
        case .preparingHome: "Preparing Home…"
        case .restoringDrive: "Preparing your interrupted drive…"
        }
    }
}
