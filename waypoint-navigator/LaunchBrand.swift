import SwiftUI

struct LaunchLandscape: View {
    var body: some View {
        Image("LaunchLandscape")
            .resizable()
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }
}

struct LaunchBrandIcon: View {
    var size: CGFloat = 132
    var rounded = true

    var body: some View {
        Image("OnboardingIcon")
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: rounded ? size * 0.22 : 0))
            .accessibilityHidden(true)
    }
}

struct LaunchWordmark: View {
    var body: some View {
        VStack(spacing: 8) {
            Text("Stops Along")
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("onboarding.welcome")
            Text("Every journey has its stops")
                .font(.title3.italic())
        }
        .multilineTextAlignment(.center)
    }
}

struct LaunchRouteLine: View {
    let progress: Double
    var playsWelcomeSequence = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            ZStack {
                WelcomeRouteShape()
                    .trim(from: 0, to: progress)
                    .stroke(.white, style: StrokeStyle(lineWidth: 7, lineCap: .round, lineJoin: .round))
                    .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
                    .animation(animation(duration: playsWelcomeSequence ? 0.85 : StartupStage.routeAnimationSeconds), value: progress)
                station(.blue, x: width * 0.13, y: height * 0.76, reached: progress > 0, delay: 0)
                station(.orange, x: width * 0.5, y: height * 0.59, reached: progress >= 0.48, delay: 0.25)
                station(.yellow, x: width * 0.88, y: height * 0.29, reached: progress >= 1, delay: 0.55)
                Image(systemName: "mappin.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .red)
                    .font(.system(size: 28, weight: .semibold))
                    .offset(y: progress >= 1 || reduceMotion ? 0 : -9)
                    .position(x: width * 0.88, y: height * 0.13)
                    .opacity(progress >= 1 ? 1 : 0)
                    .animation(animation(duration: 0.22, delay: 0.65), value: progress >= 1)
            }
            .clipped()
        }
        .frame(height: 136)
        .accessibilityHidden(true)
    }

    private func station(_ color: Color, x: CGFloat, y: CGFloat, reached: Bool, delay: Double) -> some View {
        Circle().fill(.white)
            .overlay { Circle().strokeBorder(color, lineWidth: 4).padding(2) }
            .frame(width: 21, height: 21)
            .scaleEffect(reached || reduceMotion ? 1 : 0.76)
            .position(x: x, y: y)
            .opacity(reached ? 1 : 0)
            .animation(animation(duration: 0.23, delay: delay), value: reached)
    }

    private func animation(duration: Double, delay: Double = 0) -> Animation? {
        if reduceMotion { return nil }
        return .easeOut(duration: duration).delay(playsWelcomeSequence ? delay : 0)
    }
}

private struct WelcomeRouteShape: Shape {
    func path(in rect: CGRect) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * rect.width, y: y * rect.height) }
        var path = Path()
        path.move(to: point(0.13, 0.76))
        path.addQuadCurve(to: point(0.50, 0.59), control: point(0.25, 0.49))
        path.addCurve(to: point(0.88, 0.29), control1: point(0.70, 0.68), control2: point(0.83, 0.65))
        return path
    }
}
