import SwiftUI

/// A range of the source video that will be kept on export.
struct Segment: Identifiable, Equatable {
    let id = UUID()
    var start: Double
    var end: Double
    var isEnabled = true
    var colorIndex: Int

    var duration: Double { max(0, end - start) }

    func contains(_ time: Double) -> Bool { time >= start && time <= end }

    static let palette: [Color] = [.blue, .green, .orange, .purple, .pink, .teal, .yellow, .indigo]
    var color: Color { Segment.palette[colorIndex % Segment.palette.count] }
}

enum TimeFormat {
    /// `HH:MM:SS.mmm`
    static func string(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "--:--:--.---" }
        let totalMillis = milliseconds(seconds)
        let ms = totalMillis % 1000
        let totalSeconds = totalMillis / 1000
        let h = totalSeconds / 3600
        let m = (totalSeconds % 3600) / 60
        let s = totalSeconds % 60
        return String(format: "%02d:%02d:%02d.%03d", h, m, s, ms)
    }

    /// For VoiceOver and sentences, in the user's language: `1 minute, 5.25 seconds`. As exact as
    /// `string`: at high frame rates, frames are only a few milliseconds apart.
    static func spoken(_ seconds: Double, locale: Locale = .current) -> String {
        guard seconds.isFinite else { return "" }
        return Duration.milliseconds(milliseconds(seconds)).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .wide, fractionalPart: .init(lengthLimits: 0...3))
            .locale(locale))
    }

    /// Rounded in one place: at 240 fps, some frames start at half a millisecond.
    private static func milliseconds(_ seconds: Double) -> Int { Int((max(0, seconds) * 1000).rounded()) }

    static func spokenRange(from start: Double, to end: Double) -> Text {
        Text("\(spoken(start)) to \(spoken(end))", comment: "VoiceOver value of a segment: its start and end time, such as “5 seconds to 1 minute, 2 seconds”.")
    }

    /// `spoken` rounds anything less to 0 seconds.
    static let shortestSpoken = 0.0005

    /// File-name friendly variant: `HH.MM.SS.mmm`
    static func fileStamp(_ seconds: Double) -> String {
        string(seconds).replacingOccurrences(of: ":", with: ".")
    }
}
