import SwiftUI
import UIKit

struct ScheduleDeviationStyle {
    static let delayedTint = Color(red: 0.58, green: 0.08, blue: 0.08)
    static let earlyTint = Color(red: 0.06, green: 0.28, blue: 0.64)

    let seconds: TimeInterval?

    var label: String { label(forTripOutcome: false) }
    var tripOutcomeLabel: String { label(forTripOutcome: true) }

    private func label(forTripOutcome: Bool) -> String {
        guard let deviation = seconds, let minutes = Int(exactly: (abs(deviation) / 60).rounded()) else {
            return forTripOutcome ? String(localized: "No timing") : "—"
        }
        if forTripOutcome {
            if minutes == 0 { return String(localized: "On Time") }
            return deviation > 0 ? String(localized: "Delay +\(minutes) mins") : String(localized: "Early -\(minutes) mins")
        }
        if minutes == 0 { return "On time" }
        return deviation > 0 ? "Delay +\(minutes) min" : "Early -\(minutes) min"
    }

    var background: Color {
        guard let deviation = seconds, deviation.isFinite else {
            return Color.secondary.opacity(0.15)
        }
        if abs(deviation) < 30 {
            return Color(red: 0.83, green: 0.95, blue: 0.84)
        }
        let minutes = abs(deviation) / 60
        let intensity = sqrt(min(max(minutes / 15, 0), 1))
        if deviation > 0 {
            return Self.interpolate(from: Color(red: 1, green: 0.93, blue: 0.93),
                                    to: Self.delayedTint,
                                    fraction: intensity)
        }
        return Self.interpolate(from: Color(red: 0.92, green: 0.96, blue: 1),
                                to: Self.earlyTint,
                                fraction: intensity)
    }

    var foreground: Color {
        guard let deviation = seconds, deviation.isFinite else { return .primary }
        if abs(deviation) < 30 {
            return Color(red: 0.02, green: 0.38, blue: 0.12)
        }
        return Self.tintedForeground(for: background, delayed: deviation > 0)
    }

    private static func interpolate(from: Color, to: Color, fraction: Double) -> Color {
        let lightTraits = UITraitCollection(userInterfaceStyle: .light)
        let start = UIColor(from).resolvedColor(with: lightTraits).cgColor.components ?? [0, 0, 0, 1]
        let end = UIColor(to).resolvedColor(with: lightTraits).cgColor.components ?? [0, 0, 0, 1]
        let amount = min(max(fraction, 0), 1)
        return Color(red: start[0] + (end[0] - start[0]) * amount,
                     green: start[1] + (end[1] - start[1]) * amount,
                     blue: start[2] + (end[2] - start[2]) * amount)
    }

    private static func tintedForeground(for color: Color, delayed: Bool) -> Color {
        let lightTraits = UITraitCollection(userInterfaceStyle: .light)
        let components = UIColor(color).resolvedColor(with: lightTraits).cgColor.components ?? [1, 1, 1, 1]
        func linear(_ component: CGFloat) -> Double {
            let value = Double(component)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(components[0])
            + 0.7152 * linear(components[1])
            + 0.0722 * linear(components[2])
        if delayed {
            return luminance > 0.179
                ? Color(red: 0.55, green: 0.025, blue: 0.025)
                : Color(red: 1, green: 0.82, blue: 0.82)
        }
        return luminance > 0.179
            ? Color(red: 0.015, green: 0.36, blue: 0.10)
            : Color(red: 0.78, green: 1, blue: 0.80)
    }
}
