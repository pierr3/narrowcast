import Foundation
import NarrowcastProtocol

// A saved freq + mode + squelch + gain bundle. One tap on a favorite chip
// dispatches all four commands to the server. Stored globally rather than
// per-server because a "144.800 NFM" preset is meaningful across any
// narrowcast deployment a user connects to.
public struct Favorite: Identifiable, Codable, Equatable, Hashable {
    public var id: UUID
    public var name: String
    public var freqHz: UInt64
    public var mode: DemodMode
    public var squelchDb: Float
    public var gainAuto: Bool
    public var gainDb: Float

    public init(id: UUID = UUID(),
                name: String,
                freqHz: UInt64,
                mode: DemodMode,
                squelchDb: Float,
                gainAuto: Bool,
                gainDb: Float) {
        self.id = id
        self.name = name
        self.freqHz = freqHz
        self.mode = mode
        self.squelchDb = squelchDb
        self.gainAuto = gainAuto
        self.gainDb = gainDb
    }

    public var freqMHz: Double { Double(freqHz) / 1_000_000 }
}

extension Favorite {
    public struct FieldChange: Equatable {
        public let label: String
        public let before: String
        public let after: String
    }

    /// What updating this favourite to `other`'s parameters would change,
    /// one line per differing field and nothing for the rest.
    ///
    /// Fields are compared as they are *displayed*, not as they are stored.
    /// The dialog exists to say what will visibly change, so a difference the
    /// readout cannot show is not one worth a line — it would render as
    /// "28 dB -> 28 dB" and read as a bug. Each field is formatted the way its
    /// own control shows it: the squelch slider is continuous and the
    /// auto-calibration lands on fractions, so it carries a decimal; the gain
    /// row shows whole dB, which is about the granularity a tuner offers
    /// anyway.
    func changes(to other: Favorite) -> [FieldChange] {
        var out: [FieldChange] = []
        func compare(_ label: String, _ before: String, _ after: String) {
            if before != after {
                out.append(FieldChange(label: label, before: before, after: after))
            }
        }
        compare("Frequency", Self.freqLabel(freqHz), Self.freqLabel(other.freqHz))
        compare("Mode", mode.label, other.mode.label)
        compare("Squelch", Self.squelchLabel(squelchDb), Self.squelchLabel(other.squelchDb))
        compare("Gain", gainLabel, other.gainLabel)
        return out
    }

    /// This favourite with `other`'s radio parameters and its own identity.
    /// The chip keeps its name and its place in the bar; only what the radio
    /// is doing is taken across.
    func replacingParameters(from other: Favorite) -> Favorite {
        var copy = self
        copy.freqHz = other.freqHz
        copy.mode = other.mode
        copy.squelchDb = other.squelchDb
        copy.gainAuto = other.gainAuto
        copy.gainDb = other.gainDb
        return copy
    }

    var gainLabel: String { gainAuto ? "auto" : "\(Int(gainDb)) dB" }

    private static func freqLabel(_ hz: UInt64) -> String {
        String(format: "%.3f MHz", Double(hz) / 1_000_000)
    }

    private static func squelchLabel(_ db: Float) -> String {
        String(format: "%.1f dB", db)
    }
}
