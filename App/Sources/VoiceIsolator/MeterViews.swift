import SwiftUI

/// Plain meter row (the processed output). `trailing` keeps the same space as the mic
/// row's "Clipped" label, so both bars share one scale when stacked.
struct LevelRow: View {
    let label: String
    let level: Float
    var trailing: CGFloat = 0

    var body: some View {
        HStack {
            Text(label).font(.caption).frame(width: 64, alignment: .leading)
            LevelMeter(level: level)
            if trailing > 0 { Color.clear.frame(width: trailing, height: 1) }
        }
    }
}

/// The mic meter with its level guide (Caleb, 10 Dec 2026): the target zone for speech
/// peaks, a peak-hold marker, and "Clipped" for 3 s after the true peak reaches -1 dBFS.
/// The label's space is always kept, so the row never jumps.
struct MicLevelRow: View {
    let label: String
    let level: Float
    let peakHold: Float
    let clipped: Bool
    static let clippedWidth: CGFloat = 50

    var body: some View {
        HStack {
            Text(label).font(.caption).frame(width: 64, alignment: .leading)
            LevelMeter(level: level, peakHold: peakHold, showTarget: true)
                .help("Speak so the peaks land in the marked zone (about -12 to -6 dBFS). Red means too loud.")
            Text("Clipped")
                .font(.caption.bold())
                .foregroundStyle(.red)
                .opacity(clipped ? 1 : 0)
                .frame(width: Self.clippedWidth, alignment: .trailing)
                .accessibilityHidden(!clipped)
        }
    }
}

struct LevelMeter: View {
    let level: Float
    var peakHold: Float = 0
    var showTarget = false

    /// Map -60...0 dBFS onto the bar.
    static func fraction(_ level: Float) -> CGFloat {
        CGFloat(max(0, min(1, (20 * log10(max(level, 1e-6)) + 60) / 60)))
    }
    static func fraction(dB: Float) -> CGFloat { CGFloat(max(0, min(1, (dB + 60) / 60))) }

    /// Green up to the top of the target zone, orange above it, red at clipping.
    static func color(_ level: Float) -> Color {
        let db = 20 * log10(max(level, 1e-6))
        if level >= MicMeter.clipLevel { return .red }
        if db > MicMeter.targetPeakDB.upperBound { return .orange }
        return .green
    }

    var body: some View {
        let fill = Self.fraction(level)
        let peak = Self.fraction(peakHold)
        let zoneLo = Self.fraction(dB: MicMeter.targetPeakDB.lowerBound)
        let zoneHi = Self.fraction(dB: MicMeter.targetPeakDB.upperBound)
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.2))
                if showTarget {
                    // Target zone for speech peaks: tinted under the bar...
                    Rectangle()
                        .fill(Color.green.opacity(0.28))
                        .frame(width: w * (zoneHi - zoneLo))
                        .offset(x: w * zoneLo)
                }
                RoundedRectangle(cornerRadius: 3)
                    .fill(Self.color(level))
                    .frame(width: w * fill)
                if showTarget {
                    // ...and outlined over it, so it stays visible while the bar is in it.
                    Rectangle()
                        .stroke(Color.primary.opacity(0.45), lineWidth: 1)
                        .frame(width: w * (zoneHi - zoneLo))
                        .offset(x: w * zoneLo)
                }
                if peak > 0 {
                    Rectangle()
                        .fill(peakHold >= MicMeter.clipLevel ? Color.red : Color.primary.opacity(0.75))
                        .frame(width: 2)
                        .offset(x: max(0, w * peak - 2))
                }
            }
        }
        .frame(height: showTarget ? 10 : 8)
    }
}

/// How well a mic's voice training recognises him, in plain words.
struct VoiceCheckView: View {
    let check: VoiceCheck?

    var body: some View {
        switch check {
        case nil, .checking?:
            Text("Checking how well it recognises you...")
                .font(.caption).foregroundStyle(.secondary)
        case let .failed(reason)?:
            Text("Couldn't check how well it recognises you: \(reason)")
                .font(.caption).foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        case let .ready(p)?:
            VStack(alignment: .leading, spacing: 2) {
                Text(p.qualityLine)
                    .font(.callout)
                    .foregroundStyle(p.quality == .poor ? Color.red : (p.quality == .fair ? Color.orange : Color.green))
                Text(String(format: "Counts as you from a voice match of %.2f.", p.threshold)
                     + (p.quality == .poor ? " Retrain recommended: in a quiet moment, speak as you do when dictating." : ""))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let advice = p.levelAdvice {
                    Text(advice)
                        .font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
