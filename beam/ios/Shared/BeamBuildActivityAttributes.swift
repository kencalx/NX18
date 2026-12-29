// Shared ActivityKit attributes for NX 18 Beam's Dynamic Island & Lock Screen Live Activity.
// Compiled into both NX18BeamIOS and NX18BuildActivity.
import ActivityKit
import Foundation

struct NX18BuildActivityAttributes: ActivityAttributes, Sendable {
    struct ContentState: Codable, Hashable, Sendable {
        var stage: String
        var fraction: Double
        var speedText: String
        var etaText: String
        var isFinished: Bool
        var isFailed: Bool

        init(
            stage: String,
            fraction: Double,
            speedText: String,
            etaText: String,
            isFinished: Bool = false,
            isFailed: Bool = false
        ) {
            self.stage = stage
            self.fraction = min(max(fraction, 0.0), 1.0)
            self.speedText = speedText
            self.etaText = etaText
            self.isFinished = isFinished
            self.isFailed = isFailed
        }
    }

    let titleID: String
    let gameTitle: String
    let operationKind: String   // "Remote Build", "Wi-Fi Transfer", "SideStore Refresh", "Separate IPA"
    let packagingMode: String   // "In Beam", "Separate App"
}
