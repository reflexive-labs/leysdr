// SPDX-License-Identifier: GPL-3.0-or-later

// The carrier fold (CarrierFold.swift) against recorded detection sequences: what a monitor on
// the daemon published, line by line with when it arrived (`fixtures/detections/*.ndjson`). The
// expected carriers in `*.expected.json` are what `ley monitor`'s fold prints for the same lines
// (go/internal/cli/monitor_fold_test.go checks the file against the Go code), so the two folds
// agree on the same input. `testRecordDetectionSequences` wrote the sequences, from a daemon
// playing the fixtures, and writes them again when LEYLINE_RECORD_DETECTIONS names a directory.

import EngineCore
import Foundation
@testable import LeylineServer
import LeylineProto
import XCTest

final class CarrierFoldTests: XCTestCase {
    // MARK: The recorded sequences

    struct Line: Decodable {
        var t_ms: Int64
        var center_hz: UInt64
        var bandwidth_hz: UInt32
        var snr_db: Double
        var looks: UInt32
        var looks_possible: UInt32
    }

    struct Expected: Decodable {
        struct Row: Decodable {
            var center_hz: UInt64
            var first_ms: Int64
            var last_ms: Int64
            var peak_snr_db: Double
        }
        var min_snr_db: Double
        var skirt_db: Double
        var carriers: [Row]
    }

    private func lines(_ name: String) throws -> [Line] {
        let text = try String(contentsOfFile: fixturePath("detections/\(name).ndjson"), encoding: .utf8)
        return try text.split(separator: "\n").map { try JSONDecoder().decode(Line.self, from: Data($0.utf8)) }
    }

    private func expected(_ name: String) throws -> Expected {
        let data = try Data(contentsOf: URL(fileURLWithPath: fixturePath("detections/\(name).expected.json")))
        return try JSONDecoder().decode(Expected.self, from: data)
    }

    private static func sighting(_ l: Line) -> CarrierFold.Sighting {
        .init(centerHz: l.center_hz, bandwidthHz: l.bandwidth_hz, snrDB: l.snr_db, looks: l.looks, looksPossible: l.looks_possible)
    }

    /// Folds a sequence with the hang as long as the file, so nothing goes down: the carriers that
    /// went up are the rows `ley monitor` prints.
    private func assertAgreesWithTheGoFold(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let want = try expected(name)
        var fold = CarrierFold(rules: .init(minSNRDB: want.min_snr_db, hangNs: .max / 2, skirtDB: want.skirt_db))
        var upIDs: [Int] = []
        for l in try lines(name) {
            for change in fold.add(Self.sighting(l), at: l.t_ms * 1_000_000) where change.edge == .up {
                upIDs.append(change.carrier.id)
            }
        }
        let got = fold.carriers.filter { upIDs.contains($0.id) }
        XCTAssertEqual(got.map(\.centerHz), want.carriers.map(\.center_hz), "centres", file: file, line: line)
        for (g, w) in zip(got, want.carriers) {
            XCTAssertEqual(g.firstNs / 1_000_000, w.first_ms, "first seen of \(w.center_hz)", file: file, line: line)
            XCTAssertEqual(g.lastNs / 1_000_000, w.last_ms, "last seen of \(w.center_hz)", file: file, line: line)
            XCTAssertEqual(g.peakSNRDB, w.peak_snr_db, accuracy: 1e-9, "peak SNR of \(w.center_hz)", file: file, line: line)
        }
    }

    func testScanBandFoldsAsLeyMonitorDoes() throws {
        try assertAgreesWithTheGoFold("scan_band")
    }

    func testBandKeyedFoldsAsLeyMonitorDoes() throws {
        try assertAgreesWithTheGoFold("band_keyed")
    }

    /// With the default 2 s hang the keyed carrier has an up and a down for every transmission:
    /// band_keyed keys at 1.0-3.0 s and 5.5-6.5 s of an 8 s loop, so a 12 s watch holds three.
    func testBandKeyedHasAnEdgePairPerTransmission() throws {
        var fold = CarrierFold(rules: .init())
        var edges: [(CarrierFold.Edge, Int64, UInt64)] = []
        var last: Int64 = 0
        for l in try lines("band_keyed") {
            let ns = l.t_ms * 1_000_000
            // The daemon expires on a tick between detections; every 100 ms here.
            while last + 100_000_000 < ns {
                last += 100_000_000
                edges += fold.expire(at: last).map { ($0.edge, last, $0.carrier.centerHz) }
            }
            edges += fold.add(Self.sighting(l), at: ns).map { ($0.edge, ns, $0.carrier.centerHz) }
        }
        edges += fold.drain().map { ($0.edge, last, $0.carrier.centerHz) }
        let ups = edges.filter { $0.0 == .up }
        let downs = edges.filter { $0.0 == .down }
        XCTAssertEqual(ups.count, 3, "\(edges)")
        XCTAssertEqual(downs.count, 3, "\(edges)")
        for e in edges { XCTAssertEqual(Double(e.2), 146_400_000, accuracy: 10_000) }
        // Up, down, up, down: each down is at least the hang after its up's last sighting.
        XCTAssertEqual(edges.map(\.0), [.up, .down, .up, .down, .up, .down])
    }

    // MARK: The rules, one at a time

    private let narrow: UInt32 = 12_500

    func testANearbyReadingJoinsTheCarrierAndKeepsTheStrongestCentre() {
        var fold = CarrierFold(rules: .init(minSNRDB: 8))
        XCTAssertEqual(fold.add(.init(centerHz: 462_562_500, bandwidthHz: narrow, snrDB: 20), at: 0).map(\.edge), [.up])
        XCTAssertEqual(fold.add(.init(centerHz: 462_564_000, bandwidthHz: narrow, snrDB: 25), at: 100).count, 0)
        XCTAssertEqual(fold.carriers.count, 1)
        XCTAssertEqual(fold.carriers[0].centerHz, 462_564_000)
        XCTAssertEqual(fold.carriers[0].peakSNRDB, 25)
        // 12.5 kHz away is another channel: a carrier of its own.
        _ = fold.add(.init(centerHz: 462_587_500, bandwidthHz: narrow, snrDB: 20), at: 200)
        XCTAssertEqual(fold.carriers.count, 2)
    }

    func testAWeakCarrierGoesUpOnceItClearsTheMinimum() {
        var fold = CarrierFold(rules: .init(minSNRDB: 10))
        XCTAssertTrue(fold.add(.init(centerHz: 146_400_000, bandwidthHz: narrow, snrDB: 6), at: 0).isEmpty)
        XCTAssertEqual(fold.add(.init(centerHz: 146_400_000, bandwidthHz: narrow, snrDB: 12), at: 10).map(\.edge), [.up])
        XCTAssertTrue(fold.add(.init(centerHz: 146_400_000, bandwidthHz: narrow, snrDB: 14), at: 20).isEmpty, "one up per carrier")
    }

    func testMinHoldWaitsForTheCarrierToStay() {
        var fold = CarrierFold(rules: .init(minHoldNs: 1_000))
        XCTAssertTrue(fold.add(.init(centerHz: 146_400_000, bandwidthHz: narrow, snrDB: 20), at: 0).isEmpty)
        XCTAssertTrue(fold.add(.init(centerHz: 146_400_000, bandwidthHz: narrow, snrDB: 20), at: 999).isEmpty)
        XCTAssertEqual(fold.add(.init(centerHz: 146_400_000, bandwidthHz: narrow, snrDB: 20), at: 1_000).map(\.edge), [.up])
    }

    func testASkirtOfAStrongCarrierNeverGoesUp() {
        var fold = CarrierFold(rules: .init())
        _ = fold.add(.init(centerHz: 462_625_000, bandwidthHz: narrow, snrDB: 40), at: 0)
        XCTAssertTrue(fold.add(.init(centerHz: 462_650_000, bandwidthHz: narrow, snrDB: 12), at: 1).isEmpty, "28 dB down, one channel over")
        XCTAssertEqual(fold.add(.init(centerHz: 462_600_000, bandwidthHz: narrow, snrDB: 21), at: 2).map(\.edge), [.up],
                       "19 dB down is a carrier of its own")
        XCTAssertEqual(fold.add(.init(centerHz: 462_725_000, bandwidthHz: narrow, snrDB: 12), at: 3).map(\.edge), [.up],
                       "100 kHz away is past a skirt's reach")
    }

    func testAnExcludedCarrierNeverGoesUpButStillOwnsItsSkirt() {
        var fold = CarrierFold(rules: .init(exclude: [462_620_000 ... 462_630_000]))
        XCTAssertTrue(fold.add(.init(centerHz: 462_625_000, bandwidthHz: narrow, snrDB: 40), at: 0).isEmpty)
        XCTAssertTrue(fold.add(.init(centerHz: 462_650_000, bandwidthHz: narrow, snrDB: 12), at: 1).isEmpty)
    }

    func testDownAfterTheHangAndAComebackIsANewCarrier() {
        var fold = CarrierFold(rules: .init(hangNs: 2_000))
        let first = fold.add(.init(centerHz: 146_400_000, bandwidthHz: narrow, snrDB: 20), at: 0)
        XCTAssertTrue(fold.expire(at: 1_999).isEmpty)
        let down = fold.expire(at: 2_000)
        XCTAssertEqual(down.map(\.edge), [.down])
        XCTAssertEqual(down.first?.carrier.id, first.first?.carrier.id)
        XCTAssertTrue(fold.carriers.isEmpty)
        let again = fold.add(.init(centerHz: 146_400_000, bandwidthHz: narrow, snrDB: 20), at: 3_000)
        XCTAssertEqual(again.map(\.edge), [.up])
        XCTAssertNotEqual(again.first?.carrier.id, first.first?.carrier.id)
    }

    func testACarrierThatNeverWentUpGoesQuietly() {
        var fold = CarrierFold(rules: .init(minSNRDB: 30, hangNs: 10))
        _ = fold.add(.init(centerHz: 146_400_000, bandwidthHz: narrow, snrDB: 20), at: 0)
        XCTAssertTrue(fold.expire(at: 10).isEmpty)
        XCTAssertTrue(fold.carriers.isEmpty)
    }

    func testRulesTakeTheTriggersZerosAsTheDefaults() {
        var trigger = Leyline_V1_CarrierTrigger()
        var rules = CarrierFold.Rules(trigger)
        XCTAssertEqual(rules.minSNRDB, 8)
        XCTAssertEqual(rules.hangNs, 2_000_000_000)
        XCTAssertEqual(rules.minHoldNs, 0)
        trigger.minSnrDb = 12
        trigger.minHoldMs = 300
        trigger.hangMs = 5000
        trigger.exclude = [.with { $0.minHz = 462_550_000; $0.maxHz = 462_575_000 }]
        rules = CarrierFold.Rules(trigger)
        XCTAssertEqual(rules.minSNRDB, 12)
        XCTAssertEqual(rules.minHoldNs, 300_000_000)
        XCTAssertEqual(rules.hangNs, 5_000_000_000)
        XCTAssertEqual(rules.exclude, [462_550_000 ... 462_575_000])
    }

    // MARK: Recording the sequences

    /// Plays each fixture into a monitor and writes what reached the telemetry plane, one line a
    /// detection with when it arrived after the monitor started: the input `ley monitor` folds.
    /// Skipped unless LEYLINE_RECORD_DETECTIONS names the directory to write to.
    func testRecordDetectionSequences() async throws {
        guard let out = ProcessInfo.processInfo.environment["LEYLINE_RECORD_DETECTIONS"], !out.isEmpty else {
            throw XCTSkip("set LEYLINE_RECORD_DETECTIONS to a directory to record the sequences")
        }
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        for (name, ms) in [("scan_band", Int64(4000)), ("band_keyed", Int64(12_000))] {
            let lines = try await record(fixture: name, forMs: ms)
            try (lines.joined(separator: "\n") + "\n").write(toFile: out + "/\(name).ndjson", atomically: true, encoding: .utf8)
        }
    }

    private actor Lines {
        var all: [String] = []
        func add(_ s: String) { all.append(s) }
    }

    private func record(fixture name: String, forMs ms: Int64) async throws -> [String] {
        guard FileManager.default.fileExists(atPath: fixturePath("\(name).cf32")) else { throw XCTSkip("fixture missing") }
        let lines = Lines()
        try await withDaemon { c in
            var attach = Leyline_V1_AttachFileDeviceRequest()
            attach.path = fixturePath("\(name).cf32")
            attach.loop = true
            _ = try await c.control.attachFileDevice(attach, metadata: testMetadata)
            try await Task.sleep(nanoseconds: 200_000_000)
            var sub = Leyline_V1_TelemetrySubscription()
            sub.types = [.detection]
            let start = ContinuousClock.now
            let subTask = Task {
                try? await c.telemetry.subscribe(sub, metadata: testMetadata) { response in
                    for try await m in response.messages {
                        guard case .detection(let d) = m.body else { continue }
                        let t = start.duration(to: .now)
                        let tMs = t.components.seconds * 1000 + t.components.attoseconds / 1_000_000_000_000_000
                        let snr = String(format: "%.4f", d.snrDb)
                        await lines.add("{\"t_ms\":\(tMs),\"center_hz\":\(d.centerHz),\"bandwidth_hz\":\(d.bandwidthHz),\"snr_db\":\(snr),\"looks\":\(d.looks),\"looks_possible\":\(d.looksPossible)}")
                    }
                }
            }
            try await Task.sleep(nanoseconds: 200_000_000)
            var config = Leyline_V1_MonitorConfig()
            config.range.minHz = 146_240_000
            config.range.maxHz = 146_900_000
            config.durationMs = ms
            let job = try await c.jobs.startJob(.with { $0.config = .monitor(config) }, metadata: testMetadata)
            var final = job
            while final.state == .running {
                try await Task.sleep(nanoseconds: 100_000_000)
                final = try await c.jobs.getJob(.with { $0.jobID = job.jobID }, metadata: testMetadata)
            }
            try await Task.sleep(nanoseconds: 300_000_000)
            subTask.cancel()
        }
        return await lines.all
    }
}
