import XCTest
@testable import NarrowcastClient

// The three numbers that decide whether listening is smooth, and the
// measurement they came from.
//
// Measured over the relay with cmd/linkprobe, 180 s and 6 real transmissions:
// frames arrive late against a 20 ms clock by 1.9 ms at the median, 171.6 ms
// at p95, 248.1 ms at p99 and 312.9 ms at worst. A buffer shorter than that
// runs dry, and a dry buffer is the hole a listener complains about:
//
//     60 ms → 13.83% of frames arrive too late
//    120 ms →  8.69%
//    200 ms →  3.20%
//    300 ms →  0.15%
//    400 ms →  0.00%
//
// The old tuning was a 60 ms preroll under a 120 ms standing-latency ceiling —
// the first two rows of that table.
final class PlayoutTuningTests: XCTestCase {

    private let rate = 16000
    private func frames(_ ms: Int) -> Int { rate * ms / 1000 }
    private func ms(_ frames: Int) -> Int { frames * 1000 / rate }

    // The headline requirement. The path needs roughly a quarter-second of
    // cushion, so a quarter-second of cushion has to be allowed to *stay* —
    // and the standing-latency rule is what decides that. At the old 120 ms
    // target this backlog was shed as excess every window, which is why the
    // buffer could never reach the size the network was asking for.
    func testACushionThePathNeedsIsNotShedAsStandingLatency() {
        var budget = PlayoutTuning.standard.makeBudget(sampleRate: rate)
        let needed = frames(PlayoutTuning.measuredP99LatenessMs)

        var now = 0.0
        var refused = 0
        // 30 s — six windows of the standing-latency rule.
        for _ in 0..<1500 {
            if !budget.admit(queuedFrames: needed, now: now) { refused += 1 }
            now += 0.02
        }
        XCTAssertEqual(refused, 0,
                       "a backlog of \(PlayoutTuning.measuredP99LatenessMs) ms is what the measured path needs, not excess to shed")
    }

    // The preroll has to fit under the standing-latency ceiling, or the
    // cushion is excess the moment it is built and the first window sheds it.
    func testTheInitialCushionFitsUnderTheStandingCeiling() {
        let tuning = PlayoutTuning.standard
        XCTAssertLessThan(tuning.prerollMs, tuning.targetLatencyMs)
    }

    func testTheCushionCoversThePathThatWasMeasured() {
        XCTAssertGreaterThanOrEqual(PlayoutTuning.standard.prerollMs,
                                    PlayoutTuning.measuredP99LatenessMs,
                                    "a preroll below the measured p99 starts every transmission already behind")
    }

    // Bounded above, so a stall cannot park the listener seconds behind the
    // radio. Monitoring tolerates being late; it does not tolerate being late
    // by an amount that keeps growing.
    func testTheWorstCaseStaysWellUnderASecond() {
        XCTAssertLessThanOrEqual(PlayoutTuning.standard.maxLatencyMs, 1000)
    }

    func testARunawayBacklogIsStillShedToTarget() {
        var budget = PlayoutTuning.standard.makeBudget(sampleRate: rate)
        let tuning = PlayoutTuning.standard

        XCTAssertFalse(budget.admit(queuedFrames: frames(tuning.maxLatencyMs + 200), now: 0))
        XCTAssertTrue(budget.isShedding)

        var now = 0.02
        var backlog = frames(tuning.maxLatencyMs)
        while budget.isShedding && now < 5 {
            _ = budget.admit(queuedFrames: backlog, now: now)
            backlog -= frames(20)
            now += 0.02
        }
        XCTAssertFalse(budget.isShedding, "shedding should stop once the backlog reaches target")
        XCTAssertLessThanOrEqual(ms(backlog), tuning.targetLatencyMs + 20)
    }
}
