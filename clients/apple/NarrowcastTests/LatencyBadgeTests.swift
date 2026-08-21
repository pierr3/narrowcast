import XCTest
import SwiftUI
import NarrowcastClient
@testable import Narrowcast

// The delay badge went red on a healthy stream the moment the jitter buffer
// was resized, because its thresholds were written against the old tuning and
// nothing tied the two together. They are derived from PlayoutTuning now, so
// the next change to the buffer moves them with it.
final class LatencyBadgeTests: XCTestCase {

    private let tuning = PlayoutTuning.standard

    // A stream doing exactly what it was designed to do must not look broken.
    func testTheDesignedCushionReadsAsHealthy() {
        XCTAssertEqual(LatencyBadge.tint(bufferedMs: tuning.prerollMs), .secondary)
        XCTAssertEqual(LatencyBadge.tint(bufferedMs: tuning.targetLatencyMs), .secondary)
    }

    // Between the standing ceiling and the burst cap the buffer is deeper than
    // it should need to be, but it is inside what the player allows: worth
    // noticing, not worth alarming about.
    func testAboveTheStandingCeilingIsAWarning() {
        XCTAssertEqual(LatencyBadge.tint(bufferedMs: tuning.targetLatencyMs + 100), .yellow)
    }

    // Past the cap the player is shedding, so the link is not keeping up.
    func testPastTheBurstCapIsRed() {
        XCTAssertEqual(LatencyBadge.tint(bufferedMs: tuning.maxLatencyMs + 50), .red)
    }

    // The badge shows what the listener feels, which includes the output
    // route — 150-200 ms on AirPods. That delay is real but it is not the
    // buffer's doing and no shed packet shortens it, so it must not colour the
    // badge. Otherwise every Bluetooth listener sees red on a perfect stream.
    func testBluetoothRouteLatencyDoesNotColourTheBadge() {
        let buffered = tuning.prerollMs
        let displayed = buffered + 200
        XCTAssertEqual(LatencyBadge.tint(bufferedMs: buffered), .secondary)
        XCTAssertGreaterThan(displayed, tuning.targetLatencyMs,
                             "the displayed total is meant to exceed the buffer here")
    }
}
