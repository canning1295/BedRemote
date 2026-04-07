import Foundation
import SwiftData

/// A nightly sleep session record. Placeholder for future sleep data collection.
@Model
final class SleepSession {
    var date: Date
    var leftFirmness: Int
    var rightFirmness: Int
    var leftPresent: Bool
    var rightPresent: Bool
    // Future: breath rate, heart rate, sleep score
    var notes: String

    init(date: Date = .now,
         leftFirmness: Int = 0,
         rightFirmness: Int = 0,
         leftPresent: Bool = false,
         rightPresent: Bool = false,
         notes: String = "") {
        self.date = date
        self.leftFirmness = leftFirmness
        self.rightFirmness = rightFirmness
        self.leftPresent = leftPresent
        self.rightPresent = rightPresent
        self.notes = notes
    }
}
