import Foundation

/// How much audio to hold before playing it, and how much backlog to tolerate
/// once playing. One tuning, no user-facing choice: the app is meant to work
/// out of the box for someone listening on a phone, over mobile data, through
/// Bluetooth earbuds, and that is the case these numbers are sized for.
///
/// They come from a measurement rather than a guess. `cmd/linkprobe` records
/// how late each audio frame arrives against the 20 ms clock the radio
/// produces them on, within a transmission — so a closed squelch is not
/// mistaken for a stall. Over the relay, 180 s and 6 real transmissions:
///
///     median 1.9 ms · p95 171.6 ms · p99 248.1 ms · worst 312.9 ms
///
/// A buffer shorter than the lateness runs dry, and a dry buffer is the hole
/// the listener actually complains about. Against that trace:
///
///      60 ms → 13.83% of frames arrive too late
///     120 ms →  8.69%
///     200 ms →  3.20%
///     300 ms →  0.15%
///     400 ms →  0.00%
///
/// The previous tuning was a 60 ms cushion under a 120 ms standing-latency
/// ceiling: the first two rows. Worse than either row alone, because the two
/// interact. That ceiling is not a cap on a buffer which would otherwise sit
/// still — PlayoutBudget sheds any backlog that stays above it, so every time
/// jitter handed the client the cushion it needed, the client threw it away
/// within a window and went back to 120 ms. It could never hold the size the
/// network was asking for.
///
/// Note what is not being traded away. It is latency to the listener and
/// almost nothing else: the radio is unchanged, and half a second behind a
/// transmission costs nothing when the job is monitoring rather than talking
/// back. A hole in a callsign costs the whole transmission.
public struct PlayoutTuning: Sendable {

    /// Audio held before playback starts, and rebuilt whenever the queue runs
    /// dry between transmissions. Covers the measured p99 lateness, so a
    /// transmission does not begin already behind.
    public let prerollMs: Int

    /// The most standing latency tolerated indefinitely, and the level a shed
    /// drains down to. Above the preroll, so the cushion is never itself
    /// mistaken for excess, and above the measured p99 so a path this jittery
    /// is allowed to keep what it needs.
    public let targetLatencyMs: Int

    /// Backlog ceiling. A stall past this is shed in one cut rather than left
    /// to park the listener further and further behind. Well inside a second:
    /// being late is fine, being late by a growing amount is not.
    public let maxLatencyMs: Int

    /// The p99 the tuning is sized against. Named so the tests can assert the
    /// relationship rather than restate the constant.
    public static let measuredP99LatenessMs = 248

    public static let standard = PlayoutTuning(
        prerollMs: 300,
        targetLatencyMs: 400,
        maxLatencyMs: 800
    )

    public init(prerollMs: Int, targetLatencyMs: Int, maxLatencyMs: Int) {
        self.prerollMs = prerollMs
        self.targetLatencyMs = targetLatencyMs
        self.maxLatencyMs = maxLatencyMs
    }

    public func makeBudget(sampleRate: Int) -> PlayoutBudget {
        PlayoutBudget(maxFrames: sampleRate * maxLatencyMs / 1000,
                      targetFrames: sampleRate * targetLatencyMs / 1000)
    }

    /// Preroll expressed in Opus packets, which is how the player counts it.
    public func prerollPackets(frameMs: Int = 20) -> Int { prerollMs / frameMs }
}
