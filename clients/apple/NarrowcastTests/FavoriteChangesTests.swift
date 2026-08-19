import XCTest
import NarrowcastProtocol
@testable import Narrowcast

// A favourite is overwritten from the live radio state, and the confirm
// dialog has to say what that will actually change. Listing every field
// would bury the one line that matters — usually the squelch — so the diff
// carries only the fields that differ.
final class FavoriteChangesTests: XCTestCase {

    private func fav(freqHz: UInt64 = 118_100_000,
                     mode: DemodMode = .am,
                     squelchDb: Float = -80,
                     gainAuto: Bool = true,
                     gainDb: Float = 20) -> Favorite {
        Favorite(name: "TWR", freqHz: freqHz, mode: mode,
                 squelchDb: squelchDb, gainAuto: gainAuto, gainDb: gainDb)
    }

    func testIdenticalParametersProduceNoChanges() {
        XCTAssertEqual(fav().changes(to: fav()), [])
    }

    // Each line reads the way that control's own readout does: the squelch
    // slider is continuous and the auto-calibration lands on fractions, so
    // the app shows one decimal there and this must agree. Gain is whole dB,
    // as the gain row shows it.
    func testSquelchAloneIsTheOnlyLineReported() {
        let changes = fav().changes(to: fav(squelchDb: -62))
        XCTAssertEqual(changes, [Favorite.FieldChange(label: "Squelch", before: "-80.0 dB", after: "-62.0 dB")])
    }

    func testLeavingAutoGainReadsAsAutoToADecibelFigure() {
        let changes = fav().changes(to: fav(gainAuto: false, gainDb: 28))
        XCTAssertEqual(changes, [Favorite.FieldChange(label: "Gain", before: "auto", after: "28 dB")])
    }

    // Gain in dB is meaningless while the tuner is on auto, so a favourite
    // that was auto and stays auto must not report a change just because the
    // slider behind the switch sits somewhere else.
    func testGainDbIsIgnoredWhileBothSidesAreAuto() {
        XCTAssertEqual(fav(gainAuto: true, gainDb: 20).changes(to: fav(gainAuto: true, gainDb: 44)), [])
    }

    // A difference too small for the readout to show is not worth a line in a
    // dialog whose whole job is to say what will visibly change — it would
    // read as "28 dB -> 28 dB", which looks like a bug.
    func testADifferenceBelowTheReadoutsResolutionIsNotReported() {
        let a = fav(gainAuto: false, gainDb: 28.2)
        let b = fav(gainAuto: false, gainDb: 28.4)
        XCTAssertEqual(a.changes(to: b), [])
    }

    func testATenthOfADecibelOfSquelchIsReported() {
        let changes = fav(squelchDb: -62.4).changes(to: fav(squelchDb: -62.5))
        XCTAssertEqual(changes, [Favorite.FieldChange(label: "Squelch", before: "-62.4 dB", after: "-62.5 dB")])
    }

    func testFrequencyAndModeAreReportedTogether() {
        let changes = fav().changes(to: fav(freqHz: 121_500_000, mode: .nfm))
        XCTAssertEqual(changes, [
            Favorite.FieldChange(label: "Frequency", before: "118.100 MHz", after: "121.500 MHz"),
            Favorite.FieldChange(label: "Mode", before: "AM", after: "NFM"),
        ])
    }

    // The overwrite keeps the entry's identity: the chip must not lose its
    // name or its place in the bar because the squelch moved.
    func testReplacingParametersKeepsIdentityAndName() {
        let original = fav()
        let live = Favorite(name: "ignored", freqHz: 121_500_000, mode: .nfm,
                            squelchDb: -62, gainAuto: false, gainDb: 28)
        let updated = original.replacingParameters(from: live)

        XCTAssertEqual(updated.id, original.id)
        XCTAssertEqual(updated.name, "TWR")
        XCTAssertEqual(updated.freqHz, 121_500_000)
        XCTAssertEqual(updated.mode, .nfm)
        XCTAssertEqual(updated.squelchDb, -62)
        XCTAssertFalse(updated.gainAuto)
        XCTAssertEqual(updated.gainDb, 28)
    }
}
