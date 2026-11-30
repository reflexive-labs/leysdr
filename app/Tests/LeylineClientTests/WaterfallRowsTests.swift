// SPDX-License-Identifier: Apache-2.0

// The waterfall's history rules (`WaterfallRows`): a row is drawn at the frequency it was
// captured at, and keeps the floor it was coloured from. The owner's complaint of 2026-11-29 was
// a waterfall whose old rows moved and recoloured on a mode change, a retune and during and after
// a transmission.

import Foundation
import LeylineProto
import XCTest

@testable import LeylineClient

final class WaterfallRowsTests: XCTestCase {
    private let bins = 2048
    private let rate: UInt64 = 2_400_000
    /// Samples a row at 30 rows a second.
    private var hop: UInt64 { rate / 30 }

    private func geometry(
        centre: UInt64 = 462_500_000, span: UInt64? = nil, generation: UInt64 = 1,
        capture: String = "cap_a"
    ) -> RowGeometry {
        RowGeometry(
            captureID: capture, centerHz: centre, spanHz: span ?? rate, generation: generation)
    }

    /// Appends `n` rows of `g` at median `median`, from `start`, and returns the next sample index.
    @discardableResult
    private func append(
        _ rows: inout WaterfallRows, _ n: Int, _ g: RowGeometry, median: Float, from start: UInt64
    ) -> UInt64 {
        var at = start
        for _ in 0..<n {
            rows.append(geometry: g, sampleIndex: at, medianDB: median)
            at += g.spanHz / 30
        }
        return at
    }

    // MARK: Projection

    func testARowCapturedAtOneCentreLandsAtItsFrequencyInAViewAtAnother() throws {
        // Captured at 462.5 MHz over 2.4 MHz (461.3 to 463.7), drawn in a view of the capture
        // after it moved to 463.0 MHz (461.8 to 464.2), 1200 pixels wide: 2 kHz a pixel.
        let row = geometry(centre: 462_500_000)
        let view: ClosedRange<UInt64> = 461_800_000...464_200_000
        let map = try XCTUnwrap(RowProjection.map(row: row, view: view, bins: bins))
        // The row's bin for 462.0 MHz is (462.0 - 461.3) / 2.4 * 2048 = 597.33; in the view
        // 462.0 MHz is pixel (462.0 - 461.8) / 0.002 = 100.
        let hzPerBin = Double(rate) / Double(bins)
        let at100 = try XCTUnwrap(
            RowProjection.bins(column: 100, width: 1200, map: map, bins: bins))
        XCTAssertEqual(at100.lowerBound, Int((462_000_000 - 461_300_000) / hzPerBin))
        // The row's high edge, 463.7 MHz, is pixel 950: from there right the row has nothing.
        XCTAssertNotNil(RowProjection.bins(column: 949, width: 1200, map: map, bins: bins))
        XCTAssertNil(RowProjection.bins(column: 950, width: 1200, map: map, bins: bins))
        XCTAssertNil(RowProjection.bins(column: 1199, width: 1200, map: map, bins: bins))
        XCTAssertEqual(
            RowProjection.bins(column: 949, width: 1200, map: map, bins: bins)?.upperBound,
            bins - 1)
    }

    func testARowFromAWiderCaptureIsDrawnNarrowerAfterTheRateRises() throws {
        // Captured at 1 MS/s, shown after the capture went to 2 MS/s on the same centre: the old
        // row covers the middle half of the view, and the pixels either side are the ground.
        let row = geometry(centre: 100_000_000, span: 1_000_000)
        let view: ClosedRange<UInt64> = 99_000_000...101_000_000
        let map = try XCTUnwrap(RowProjection.map(row: row, view: view, bins: bins))
        let width = 1000
        XCTAssertNil(RowProjection.bins(column: 0, width: width, map: map, bins: bins))
        XCTAssertNil(RowProjection.bins(column: 249, width: width, map: map, bins: bins))
        XCTAssertEqual(
            RowProjection.bins(column: 250, width: width, map: map, bins: bins)?.lowerBound, 0)
        XCTAssertEqual(
            RowProjection.bins(column: 749, width: width, map: map, bins: bins)?.upperBound,
            bins - 1)
        XCTAssertNil(RowProjection.bins(column: 750, width: width, map: map, bins: bins))
        // Each pixel covers about four bins of the narrower row: 2048 over 500 pixels.
        let mid = try XCTUnwrap(RowProjection.bins(column: 500, width: width, map: map, bins: bins))
        XCTAssertEqual(mid.count, 5, "the bins from the column's left edge to its right")
    }

    func testARowInAViewOfItsOwnSpanCoversEveryPixel() throws {
        let row = geometry()
        let lo = UInt64(row.loHz)
        let map = try XCTUnwrap(
            RowProjection.map(row: row, view: lo...(lo + rate), bins: bins))
        XCTAssertEqual(map.offset, 0, accuracy: 1e-9)
        XCTAssertEqual(map.scale, Double(bins), accuracy: 1e-9)
        for x in [0, 1, 511, 1023] {
            XCTAssertNotNil(RowProjection.bins(column: x, width: 1024, map: map, bins: bins))
        }
        XCTAssertNil(
            RowProjection.map(row: geometry(span: 0), view: lo...(lo + rate), bins: bins),
            "a row with no span draws as a gap")
    }

    // MARK: Geometry over a retune

    func testRowsJustAfterARetuneAreAGapAndTheRowsBeforeKeepTheirCentre() {
        var rows = WaterfallRows(capacity: 64)
        var at = append(
            &rows, 10, geometry(centre: 462_500_000, generation: 1), median: -90, from: 0)
        // The capture moved: for a quarter of a second its rows may hold samples of the old
        // centre labelled with the new one.
        let moved = geometry(centre: 463_000_000, generation: 2)
        at = append(&rows, 12, moved, median: -90, from: at)
        let held = rows.heldSlots
        let newest12 = held.prefix(12).map { rows.trusted[$0] }
        // 0.25 s at 2.4 MS/s is 600000 samples, 7.5 rows, measured from the last row at the old
        // centre: the first seven rows after it are gaps.
        XCTAssertEqual(newest12.reversed(), [false] * 7 + [true] * 5)
        XCTAssertTrue(held.suffix(10).allSatisfy { rows.trusted[$0] })
        XCTAssertTrue(
            held.suffix(10).allSatisfy { rows.geometry[$0]?.centerHz == 462_500_000 },
            "the old rows keep where they were captured")
        XCTAssertEqual(rows.geometry[held[0]]?.centerHz, 463_000_000)
    }

    func testARetuneThatCameBackIsStillARetune() {
        var rows = WaterfallRows(capacity: 64)
        let at = append(&rows, 10, geometry(generation: 1), median: -90, from: 0)
        append(&rows, 1, geometry(generation: 3), median: -90, from: at)
        XCTAssertFalse(rows.trusted[rows.heldSlots[0]])
        XCTAssertEqual(rows.levels.current?.reason, .retune)
    }

    func testAnotherCapturesRowsAreTrustedAndBeginAnEpoch() {
        var rows = WaterfallRows(capacity: 64)
        let at = append(&rows, 10, geometry(capture: "cap_a"), median: -90, from: 0)
        append(&rows, 1, geometry(centre: 146_000_000, capture: "cap_b"), median: -90, from: at)
        XCTAssertTrue(rows.trusted[rows.heldSlots[0]])
        XCTAssertEqual(rows.levels.current?.reason, .capture)
    }

    // MARK: Level epochs

    func testTheFloorSettlesOverTheFirstSecondThenHolds() {
        var rows = WaterfallRows(capacity: 256)
        // The first rows are drawn with the median of the medians so far.
        var at = append(&rows, 5, geometry(), median: -90, from: 0)
        XCTAssertEqual(rows.floorDB(slot: rows.heldSlots[0]), -90)
        XCTAssertFalse(rows.levels.current?.settled ?? true)
        at = append(&rows, 26, geometry(), median: -88, from: at)
        XCTAssertTrue(rows.levels.current?.settled ?? false, "a second of rows has passed")
        let settled = rows.floorDB(slot: rows.heldSlots[0])
        XCTAssertEqual(settled, -88, "the median of the epoch's medians, rounded")
        XCTAssertTrue(
            rows.heldSlots.allSatisfy { rows.floorDB(slot: $0) == settled },
            "the settled floor is the epoch's, the first rows' included")
        // A transmission lifts the band's median by 20 dB for ten seconds: nothing moves.
        at = append(&rows, 300, geometry(), median: -68, from: at)
        XCTAssertEqual(rows.levels.begun, 1)
        XCTAssertTrue(rows.heldSlots.allSatisfy { rows.floorDB(slot: $0) == settled })
        // And after it the floor is where it was.
        append(&rows, 30, geometry(), median: -95, from: at)
        XCTAssertTrue(rows.heldSlots.allSatisfy { rows.floorDB(slot: $0) == settled })
    }

    func testAFloorChangeNeverRecoloursEarlierRows() {
        var rows = WaterfallRows(capacity: 512)
        var at = append(&rows, 40, geometry(), median: -90, from: 0)
        let first = rows.heldSlots.map { rows.floorDB(slot: $0) }
        rows.gainChanged()
        at = append(&rows, 40, geometry(), median: -70, from: at)
        XCTAssertEqual(rows.levels.begun, 2)
        XCTAssertEqual(rows.levels.current?.reason, .gain)
        let older = Array(rows.heldSlots.suffix(40))
        XCTAssertEqual(older.map { rows.floorDB(slot: $0) }, first)
        XCTAssertEqual(rows.floorDB(slot: rows.heldSlots[0]), -70)
        _ = at
    }

    func testANewEpochIsDrawnWithTheFloorBeforeUntilItSettles() {
        var rows = WaterfallRows(capacity: 512)
        var at = append(&rows, 40, geometry(), median: -90, from: 0)
        rows.gainChanged()
        at = append(&rows, 3, geometry(), median: -60, from: at)
        let newest = rows.heldSlots[0]
        XCTAssertEqual(
            rows.floorDB(slot: newest), -90, "no flash: the epoch before's floor, never NaN")
        XCTAssertFalse(rows.floorDB(slot: newest).isNaN)
        append(&rows, 30, geometry(), median: -60, from: at)
        XCTAssertEqual(rows.floorDB(slot: newest), -60, "the epoch's rows take its settled floor")
    }

    func testTheFirstRowsAfterARetuneAreNeitherNaNNorMeasured() {
        var rows = WaterfallRows(capacity: 512)
        let at = append(&rows, 40, geometry(generation: 1), median: -90, from: 0)
        append(&rows, 3, geometry(centre: 463_000_000, generation: 2), median: -40, from: at)
        XCTAssertEqual(rows.levels.current?.reason, .retune)
        for slot in rows.heldSlots.prefix(3) {
            XCTAssertEqual(rows.floorDB(slot: slot), -90)
        }
        XCTAssertNil(rows.levels.current?.settledDB, "a gap row is not measured")
    }

    func testARateChangeBeginsARateEpoch() {
        var rows = WaterfallRows(capacity: 512)
        let at = append(&rows, 40, geometry(generation: 1), median: -90, from: 0)
        append(&rows, 1, geometry(span: 8_000_000, generation: 2), median: -90, from: at)
        XCTAssertEqual(rows.levels.current?.reason, .rate)
    }

    func testAReLevelBeginsAnEpochAtTheNextRow() {
        var rows = WaterfallRows(capacity: 512)
        let at = append(&rows, 40, geometry(), median: -90, from: 0)
        rows.relevel()
        XCTAssertEqual(rows.levels.begun, 1, "nothing changes until a row arrives")
        append(&rows, 40, geometry(), median: -84, from: at)
        XCTAssertEqual(rows.levels.begun, 2)
        XCTAssertEqual(rows.levels.current?.reason, .relevel)
        XCTAssertEqual(rows.floorDB(slot: rows.heldSlots[0]), -84)
        XCTAssertEqual(rows.floorDB(slot: rows.heldSlots[79]), -90)
    }

    /// A mode, bandwidth or squelch change is a write to the channel, never to the capture, so
    /// the capture's rows carry the same tuning across it, and the waterfall has nothing to
    /// begin an epoch on: the rows' tuning, a gain change and a re-level are all it listens to.
    func testRowsOfOneTuningStayInOneEpochWhateverTheChannelDoes() {
        var rows = WaterfallRows(capacity: 512)
        append(&rows, 200, geometry(), median: -90, from: 0)
        XCTAssertEqual(rows.levels.begun, 1)
        XCTAssertTrue(rows.heldSlots.allSatisfy { rows.trusted[$0] })
    }

    func testEpochsNoHeldRowNamesAreForgotten() {
        var rows = WaterfallRows(capacity: 16)
        var at: UInt64 = 0
        for _ in 0..<10 {
            rows.relevel()
            at = append(&rows, 8, geometry(), median: -90, from: at)
        }
        XCTAssertLessThanOrEqual(rows.levels.epochs.count, 3)
        XCTAssertTrue(rows.heldSlots.allSatisfy { !rows.floorDB(slot: $0).isNaN })
    }

    // MARK: State

    func testTheStateAnswerSaysWhatTheWaterfallHolds() {
        var rows = WaterfallRows(capacity: 64)
        let at = append(
            &rows, 10, geometry(centre: 462_500_000, generation: 1), median: -90, from: 0)
        append(&rows, 2, geometry(centre: 463_000_000, generation: 2), median: -90, from: at)
        let s = ControlWaterfall(rows: rows, accumulation: "ROW_MAX", looksPerRow: 4)
        XCTAssertEqual(s.rows, 12)
        XCTAssertEqual(s.gapRows, 2)
        XCTAssertEqual(s.epochs, 2)
        XCTAssertEqual(s.epochReason, "retune")
        XCTAssertEqual(s.floorDB, -90)
        XCTAssertEqual(s.centersHz, [463_000_000, 462_500_000])
    }

    // MARK: Decode

    func testFFTRowsCarryTheirFramesTuningOrTheDescriptors() async throws {
        let (frames, feed) = AsyncThrowingStream<Leyline_V1_Frame, any Error>.makeStream()
        feed.yield(
            .with {
                $0.seq = 1
                $0.payload = Data([120])
                $0.centerHz = 463_000_000
                $0.spanHz = 2_400_000
                $0.tuningGeneration = 7
            })
        feed.yield(
            .with {
                $0.seq = 2
                $0.payload = Data([120])
            })
        feed.finish()
        let desc = Leyline_V1_StreamDescriptor.with {
            $0.centerHz = 462_500_000
            $0.spanHz = 2_000_000
        }
        var got: [FFTRow] = []
        for try await row in BulkDecode.fftRows(frames, format: .dbU8, buffer: 8, descriptor: desc)
        {
            got.append(row)
        }
        XCTAssertEqual(got.map(\.centerHz), [463_000_000, 462_500_000])
        XCTAssertEqual(got.map(\.spanHz), [2_400_000, 2_000_000])
        XCTAssertEqual(got.map(\.tuningGeneration), [7, 0])
    }
}

extension Array {
    fileprivate static func * (lhs: [Element], rhs: Int) -> [Element] {
        Array((0..<rhs).flatMap { _ in lhs })
    }
}
