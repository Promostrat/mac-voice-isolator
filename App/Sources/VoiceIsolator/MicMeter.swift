import Foundation

/// The mic meter's level guide and the live voice readout (Promostrat fork, Caleb
/// 10 Dec 2026). Pure functions, so the app and the test bench share them.
/// The meter shows the true sample peak (the input callback's largest absolute sample
/// since the last tick), so the clip test and the target zone compare like with like.
enum MicMeter {
    static let peakHoldSeconds = 2.0
    /// -1 dBFS: at or above this the recording is clipping, or about to.
    static let clipLevel: Float = 0.891
    static let clipShowSeconds = 3.0
    /// Speech peaks should land here (dBFS): loud enough for the voice match, with room
    /// before clipping.
    static let targetPeakDB: ClosedRange<Float> = -12 ... -6
    /// The meter timer's rate, and how many of its ticks pass between readout updates
    /// (15 / 4: under 4 changes a second).
    static let ticksPerSecond = 15.0
    static let readoutEveryTicks = 4

    /// A new higher peak is held for `peakHoldSeconds`, then the marker falls about 40 dB
    /// a second (2.6 dB per tick) and shows nothing below -66 dBFS, like the bar.
    static func peakHold(peak: Float, held: Float, now: Date, holdUntil: inout Date) -> Float {
        if peak > 0 && peak >= held {
            holdUntil = now.addingTimeInterval(peakHoldSeconds)
            return peak
        }
        guard now >= holdUntil else { return held }
        let fallen = max(peak, held * 0.74)
        return fallen < 0.0005 ? 0 : fallen
    }

    /// "Voice match 0.62 · you · gate open", for the panel.
    static func readout(_ m: VoiceGate.LiveMatch) -> String {
        guard m.usesVoiceMatch else { return "Level gate: \(m.open ? "open" : "closed")" }
        let gate = m.open ? "gate open" : "gate closed"
        guard m.hearingSpeech else { return "Voice match: listening… · \(gate)" }
        guard let sim = m.similarity else { return "Voice match: checking… · \(gate)" }
        return String(format: "Voice match %.2f · %@ · %@", sim, sim >= m.threshold ? "you" : "not you", gate)
    }
}
