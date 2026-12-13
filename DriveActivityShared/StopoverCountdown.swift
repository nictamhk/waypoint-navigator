import SwiftUI

struct StopoverCountdown: View {
    let departure: Date

    var body: some View {
        Text(timerInterval: min(.now, departure)...departure, countsDown: true)
            .monospacedDigit()
    }
}
