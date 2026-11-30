// SPDX-License-Identifier: GPL-3.0-or-later

// The fold a watch keeps its carriers in (MonitorRunner.swift, `MonitorFold`): a watch with an end
// keeps each carrier's strongest reading and counts its chances from the start, as `ley monitor`
// reports them, and a watch with no end forgets a carrier that has gone, so the next transmission
// on its frequency has an SNR and look counts of its own. The second is the held monitor's, which
// had published a 9 dB carrier at 70 dB because a strong one had used the channel since the watch
// began, and every carrier at "on air 0%" three hours in.

@testable import EngineCore
import Foundation
@testable import LeylineServer
import XCTest

final class MonitorFoldTests: XCTestCase {
    private static let capture = CaptureID()
    /// 10 MSPS at 30 rows a second.
    private static let rowSamples: UInt64 = 333_333
    private static let twoSeconds: UInt64 = 20_000_000

    private func time(row: Int) -> SampleTime {
        SampleTime(captureID: Self.capture, sampleIndex: UInt64(row) * Self.rowSamples)
    }

    private func hit(_ hz: UInt64, _ snr: Double) -> SpectrumDetect.Hit {
        SpectrumDetect.Hit(centerHz: hz, bandwidthHz: 9_000, snrDB: snr, floorDBFS: -71, peakBin: 572)
    }

    /// Rows `rows` of a watch, each with one hit at `hz` and `snr`; the carrier as last published.
    private func hear(_ fold: inout MonitorFold, rows: Range<Int>, _ hz: UInt64, _ snr: Double) -> ScanHit? {
        var last: ScanHit?
        for row in rows {
            fold.beginRow(at: time(row: row))
            last = fold.add(hit(hz, snr), at: time(row: row))
        }
        return last
    }

    private func quiet(_ fold: inout MonitorFold, rows: Range<Int>) {
        for row in rows { fold.beginRow(at: time(row: row)) }
    }

    /// A watch with an end keeps the strongest reading and counts every row of the watch: the
    /// numbers `ley monitor` prints.
    func testAWatchWithAnEndKeepsTheStrongestReadingForTheWholeWatch() {
        var fold = MonitorFold()
        _ = hear(&fold, rows: 0 ..< 60, 462_625_000, 70)
        quiet(&fold, rows: 60 ..< 240)
        let weak = hear(&fold, rows: 240 ..< 300, 462_625_000, 9)
        XCTAssertEqual(weak?.snrDB, 70, "the carrier's peak over the watch")
        XCTAssertEqual(weak?.looks, 120)
        XCTAssertEqual(weak?.looksPossible, 300, "every believed row was a chance to detect it")
        XCTAssertEqual(weak?.firstSeen.sampleIndex, 0)
        XCTAssertEqual(fold.finish().count, 1)
        XCTAssertEqual(fold.forgotten, 0)
    }

    /// A watch that forgets publishes a later, weaker transmission as what it is.
    func testAWatchThatForgetsReadsTheNextTransmissionOnItsOwn() {
        var fold = MonitorFold(forgetAfterSamples: Self.twoSeconds)
        let strong = hear(&fold, rows: 0 ..< 60, 462_625_000, 70)
        XCTAssertEqual(strong?.snrDB, 70)
        XCTAssertEqual(strong?.looks, 60)
        XCTAssertEqual(strong?.looksPossible, 60)
        // Six seconds of nothing: longer than the two it remembers a carrier for.
        quiet(&fold, rows: 60 ..< 240)
        let weak = hear(&fold, rows: 240 ..< 300, 462_625_000, 9)
        XCTAssertEqual(weak?.snrDB, 9, "the strong transmission's reading is not this one's")
        XCTAssertEqual(weak?.looks, 60)
        XCTAssertEqual(weak?.looksPossible, 60, "its chances are the rows since it was first seen")
        XCTAssertEqual(weak?.firstSeen.sampleIndex, time(row: 240).sampleIndex)
        XCTAssertEqual(fold.forgotten, 1)
        XCTAssertEqual(fold.finish().count, 1)
    }

    /// A pause shorter than the hang is the same transmission, and the rows it missed count.
    func testAShortPauseIsOneCarrier() {
        var fold = MonitorFold(forgetAfterSamples: Self.twoSeconds)
        _ = hear(&fold, rows: 0 ..< 30, 462_625_000, 40)
        quiet(&fold, rows: 30 ..< 60)
        let again = hear(&fold, rows: 60 ..< 90, 462_625_000, 30)
        XCTAssertEqual(again?.snrDB, 40)
        XCTAssertEqual(again?.looks, 60)
        XCTAssertEqual(again?.looksPossible, 90, "heard in two rows of every three")
        XCTAssertEqual(fold.forgotten, 0)
    }

    /// Forgetting one carrier leaves the others' counts alone.
    func testForgettingOneCarrierLeavesItsNeighbour() {
        var fold = MonitorFold(forgetAfterSamples: Self.twoSeconds)
        _ = hear(&fold, rows: 0 ..< 10, 462_550_000, 12)
        var steady: ScanHit?
        for row in 10 ..< 200 {
            fold.beginRow(at: time(row: row))
            steady = fold.add(hit(462_700_000, 25), at: time(row: row))
        }
        XCTAssertEqual(fold.forgotten, 1)
        XCTAssertEqual(steady?.centerHz, 462_700_000)
        XCTAssertEqual(steady?.looks, 190)
        XCTAssertEqual(steady?.looksPossible, 190)
        XCTAssertEqual(fold.finish().map(\.centerHz), [462_700_000])
    }
}
