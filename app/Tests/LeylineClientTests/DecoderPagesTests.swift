// SPDX-License-Identifier: Apache-2.0

import Foundation
import LeylineProto
import XCTest

@testable import LeylineClient

/// The Decoders place's rules: tabs by output shape, the jobs under a decoder, the record log
/// and its dedupe, the alerts in effect, the inspector's words, the trails and the labels file.
final class DecoderPagesTests: XCTestCase {
    func manifest(entities: Bool = true) -> Leyline_V1_DecoderManifest {
        var m = Leyline_V1_DecoderManifest()
        m.name = "ais"
        m.aliases = ["vessels"]
        m.outputs = entities ? [.shapeRecords, .shapeEntities] : [.shapeRecords]
        var sog = Leyline_V1_FieldHint()
        sog.name = "sog_kn"
        sog.type = .number
        sog.unit = "kn"
        sog.description_p = "speed over ground"
        var cog = Leyline_V1_FieldHint()
        cog.name = "cog_deg"
        cog.type = .number
        cog.unit = "deg"
        var name = Leyline_V1_FieldHint()
        name.name = "name"
        name.label = "Vessel name"
        name.type = .text
        m.fields = [sog, cog, name]
        return m
    }

    func record(_ id: String, seq: UInt64 = 0, device: String = "", kind: String = "")
        -> Leyline_V1_DecodeRecord
    {
        var r = Leyline_V1_DecodeRecord()
        r.recordID = id
        r.seq = seq
        r.deviceID = device
        r.kind = kind
        r.protocol = "ais"
        r.rssiDbfs = .nan
        r.snrDb = .nan
        return r
    }

    func job(_ id: String, decoder: String, state: Leyline_V1_JobState, source: String = "")
        -> Leyline_V1_Job
    {
        var j = Leyline_V1_Job()
        j.jobID = id
        j.state = state
        var d = Leyline_V1_DecodeConfig()
        d.decoder = decoder
        d.sourceUri = source
        j.config = .decode(d)
        return j
    }

    func testTabsFollowTheOutputShapesAndPositions() {
        XCTAssertEqual(DecoderTab.available(manifest(), anyPosition: false), [.log, .table])
        XCTAssertEqual(DecoderTab.available(manifest(), anyPosition: true), [.log, .table, .map])
        XCTAssertEqual(
            DecoderTab.available(manifest(entities: false), anyPosition: true), [.log, .map])
        XCTAssertEqual(DecoderTab.available(manifest(entities: false), anyPosition: false), [.log])
    }

    func testADecoderThatReportsPositionsShowsItsMapDisabledUntilTheFirstOne() {
        var m = manifest()
        m.display.positions = true
        XCTAssertEqual(DecoderTab.available(m, anyPosition: false), [.log, .table, .map])
        XCTAssertEqual(DecoderTab.available(m, anyPosition: true), [.log, .table, .map])
        XCTAssertFalse(DecoderTab.map.enabled(anyPosition: false))
        XCTAssertTrue(DecoderTab.map.enabled(anyPosition: true))
        XCTAssertTrue(DecoderTab.log.enabled(anyPosition: false))
        XCTAssertTrue(DecoderTab.table.enabled(anyPosition: false))
        XCTAssertEqual(DecoderTab.noPositions, "No positions yet")
    }

    func testAJobIsUnderItsDecoderByNameOrAliasAndATranscriptionIsNot() {
        let jobs = [
            job("job_1", decoder: "ais", state: .running),
            job("job_2", decoder: "vessels", state: .degraded),
            job("job_3", decoder: "ais", state: .cancelled),
            job("job_4", decoder: "ais", state: .running, source: "ley://recordings/job_0"),
            job("job_5", decoder: "aprs", state: .running),
        ]
        XCTAssertEqual(
            DecoderPages.jobs(of: manifest(), in: jobs).map(\.jobID), ["job_3", "job_2", "job_1"])
        XCTAssertEqual(
            DecoderPages.running(of: manifest(), in: jobs).map(\.jobID), ["job_2", "job_1"])
    }

    func testAJobsDetailIsItsStatusElseItsFailure() {
        var j = job("job_1", decoder: "ais", state: .running)
        j.statusDetail = "12 records, last 3 s ago"
        XCTAssertEqual(DecoderPages.stateWord(j), "Running")
        XCTAssertEqual(DecoderPages.detail(j), "12 records, last 3 s ago")
        j.state = .failed
        j.statusDetail = ""
        j.error.message = "no radio here can hear 161.975 MHz"
        XCTAssertEqual(DecoderPages.stateWord(j), "Failed")
        XCTAssertEqual(DecoderPages.detail(j), "no radio here can hear 161.975 MHz")
    }

    /// The red line shows only a reason the placement sentence does not already give: a job
    /// declined for the placement's own reason adds nothing, one that failed otherwise shows.
    func testTheFailedLineShowsOnlyAReasonThePlacementDoesNotGive() {
        let reason =
            "NESDR SMArt v5 cannot tune to 1090.000 MHz (a file radio plays what it recorded)"
        let placement = reason + "."
        var j = Leyline_V1_Job()
        j.state = .failed
        j.statusDetail = reason
        XCTAssertNil(DecoderPages.failedLine(newest: j, placement: placement))
        j.statusDetail = "the plugin exited with status 70"
        XCTAssertEqual(
            DecoderPages.failedLine(newest: j, placement: placement),
            "Failed: the plugin exited with status 70")
        j.state = .cancelled
        XCTAssertNil(DecoderPages.failedLine(newest: j, placement: placement))
        XCTAssertNil(DecoderPages.failedLine(newest: nil, placement: placement))
    }

    /// The empty log asks for Start only when Start can be pressed.
    func testTheEmptyLogAsksForStartOnlyWhenItCanBePressed() {
        XCTAssertEqual(
            DecoderPages.emptyLogWords(historyLoaded: true, listening: false, canStart: true),
            "Nothing heard in the last day. Start the decoder to listen.")
        XCTAssertEqual(
            DecoderPages.emptyLogWords(historyLoaded: true, listening: false, canStart: false),
            "Nothing heard in the last day.")
        XCTAssertEqual(
            DecoderPages.emptyLogWords(historyLoaded: true, listening: true, canStart: false),
            "Listening. Nothing decoded yet.")
        XCTAssertEqual(
            DecoderPages.emptyLogWords(historyLoaded: false, listening: false, canStart: true),
            "Reading the last day's records…")
    }

    func testTheLogKeepsEachRecordOnceNewestFirst() {
        var log = RecordLog(limit: 3)
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        // Live records arrive before the history lands, and the history holds one of them.
        let live = log.insert([
            RecordEntry(record: record("rec_c", seq: 3), at: t + 30, dated: true)
        ])
        XCTAssertEqual(live.count, 1)
        let added = log.insert([
            RecordEntry(record: record("rec_c", seq: 3), at: t + 30, dated: true),
            RecordEntry(record: record("rec_b", seq: 2), at: t + 20, dated: true),
            RecordEntry(record: record("rec_a", seq: 1), at: t + 10, dated: true),
        ])
        XCTAssertEqual(added.map(\.id), ["rec_b", "rec_a"])
        XCTAssertEqual(log.entries.map(\.id), ["rec_c", "rec_b", "rec_a"])
        log.insert([RecordEntry(record: record("rec_d", seq: 4), at: t + 40, dated: true)])
        XCTAssertEqual(log.entries.map(\.id), ["rec_d", "rec_c", "rec_b"])
        // The oldest went past the limit, so it may come back.
        XCTAssertEqual(
            log.insert([RecordEntry(record: record("rec_a", seq: 1), at: t, dated: true)]).count, 1)
        XCTAssertEqual(log.entries.count, 3)
    }

    func testARecordIsDatedThroughThePagesAnchorElseWhenItArrived() {
        var r = record("rec_a")
        r.time.captureID = "cap_1"
        r.time.sampleIndex = 2_400_000
        var a = Leyline_V1_RecordAnchor()
        a.anchor.captureID = "cap_1"
        a.anchor.sampleRate = 2_400_000
        a.anchor.hostTimeNs = 1_800_000_000_000_000_000
        let fallback = Date(timeIntervalSince1970: 5)
        let e = RecordEntry.dated(r, anchors: [a], fallback: fallback)
        XCTAssertTrue(e.dated)
        XCTAssertEqual(e.at.timeIntervalSince1970, 1_800_000_001, accuracy: 1e-6)
        let other = RecordEntry.dated(r, anchors: [], fallback: fallback)
        XCTAssertFalse(other.dated)
        XCTAssertEqual(other.at, fallback)
    }

    func testAlertsInEffectAreThoseWhoseWindowHoldsNowOnceEach() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let ns = { (s: Double) in Int64((now.timeIntervalSince1970 + s) * 1e9) }
        var current = record("rec_1", device: "KEC61", kind: "alert")
        current.validity.startNs = ns(-600)
        current.validity.endNs = ns(1800)
        var repeated = current
        repeated.recordID = "rec_2"
        var over = record("rec_3", device: "KEC61", kind: "alert")
        over.validity.startNs = ns(-7200)
        over.validity.endNs = ns(-60)
        over.fields["org"] = .with { $0.text = "WXR" }
        var open = record("rec_4", device: "KEC62", kind: "alert")
        open.validity.startNs = 0
        let plain = record("rec_5", device: "KEC61")
        let entries = [current, repeated, over, open, plain].map {
            RecordEntry(record: $0, at: now, dated: true)
        }
        XCTAssertEqual(
            DecoderPages.alerts(entries, display: nil, now: now).map(\.id), ["rec_1", "rec_4"])
        XCTAssertEqual(
            DecoderPages.untilWords(current, timeZone: TimeZone(identifier: "UTC")!),
            "until "
                + DecoderPages.clock(
                    now + 1800, seconds: false, timeZone: TimeZone(identifier: "UTC")!))
        XCTAssertNil(DecoderPages.untilWords(open))
    }

    func testTheInspectorsFieldsCarryTheHintsUnitsAndDescriptions() {
        let fields: [String: Leyline_V1_FieldValue] = [
            "name": .with { $0.text = "EVER GIVEN" },
            "sog_kn": .with { $0.number = 12.34567891 },
            "cog_deg": .with { $0.number = 254 },
            "mmsi": .with { $0.integer = 366_999_101 },
            "alive": .with { $0.flag = false },
        ]
        let rows = DecoderPages.fieldRows(fields, manifest: manifest())
        XCTAssertEqual(rows.map(\.name), ["sog_kn", "cog_deg", "name", "mmsi"])
        // The hint's label where it has one, else the name.
        XCTAssertEqual(rows.map(\.label), ["sog_kn", "cog_deg", "Vessel name", "mmsi"])
        XCTAssertEqual(rows.map(\.value), ["12.345679 kn", "254°", "EVER GIVEN", "366999101"])
        XCTAssertEqual(rows[0].description, "speed over ground")
    }

    /// The open Raw group shows eight lines, 64 bytes, and leaves the rest for "Show all".
    func testRawShowsEightLinesUntilShowAll() {
        let short = Data(repeating: 0xab, count: 64)
        XCTAssertEqual(DecoderPages.rawShown(short, all: false).lines.count, 8)
        XCTAssertFalse(DecoderPages.rawShown(short, all: false).cut)
        let long = Data(repeating: 0xab, count: 65)
        XCTAssertEqual(DecoderPages.rawShown(long, all: false).lines.count, 8)
        XCTAssertTrue(DecoderPages.rawShown(long, all: false).cut)
        XCTAssertEqual(DecoderPages.rawShown(long, all: true).lines.count, 9)
        XCTAssertFalse(DecoderPages.rawShown(long, all: true).cut)
    }

    /// The transmitter and kind columns take a place only while some record in the log has one.
    func testLogColumnsAppearWithARecordThatHasOne() {
        func entry(_ id: String, device: String = "", kind: String = "") -> RecordEntry {
            var r = Leyline_V1_DecodeRecord()
            r.recordID = id
            r.deviceID = device
            r.kind = kind
            return RecordEntry(record: r, at: Date(timeIntervalSince1970: 0), dated: true)
        }
        XCTAssertEqual(
            DecoderPages.logColumns([]), DecoderPages.LogColumns(name: false, kind: false))
        let speech = [entry("a"), entry("b")]
        XCTAssertEqual(
            DecoderPages.logColumns(speech), DecoderPages.LogColumns(name: false, kind: false))
        XCTAssertEqual(
            DecoderPages.logColumns(speech + [entry("c", device: "N0CALL-3")]),
            DecoderPages.LogColumns(name: true, kind: false))
        XCTAssertEqual(
            DecoderPages.logColumns(speech + [entry("d", kind: "position")]),
            DecoderPages.LogColumns(name: false, kind: true))
    }

    /// A record flagged `continues` is drawn as a continuation only under the piece before it:
    /// the same job's record one seq earlier. Newest first, as the log holds them.
    func testAContinuationIsAContinuingRecordUnderThePieceBeforeIt() {
        func entry(_ id: String, job: String = "job_a", seq: UInt64, continues: Bool = false)
            -> RecordEntry
        {
            var r = Leyline_V1_DecodeRecord()
            r.recordID = id
            r.jobID = job
            r.seq = seq
            if continues { r.fields["continues"] = .with { $0.flag = true } }
            return RecordEntry(record: r, at: Date(timeIntervalSince1970: 0), dated: true)
        }
        let log = [
            entry("f", seq: 7, continues: true),  // its piece before, seq 6, is not in the log
            entry("e", job: "job_b", seq: 5, continues: true),  // another job's record above
            entry("d", seq: 5, continues: true),
            entry("c", seq: 4, continues: true),
            entry("b", seq: 3),
            entry("a", seq: 2, continues: true),  // the oldest: no row above it
        ]
        XCTAssertEqual(DecoderPages.continuations(log), ["c", "d"])
        XCTAssertEqual(DecoderPages.continuations([]), [])
    }

    func testAContinuationsTimeIsInItsTooltip() {
        var r = Leyline_V1_DecodeRecord()
        r.recordID = "a"
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let at = cal.date(
            from: DateComponents(year: 2026, month: 11, day: 12, hour: 19, minute: 42, second: 11))!
        let dated = RecordEntry(record: r, at: at, dated: true)
        XCTAssertEqual(
            DecoderPages.logRowHelp(dated, continuation: true),
            "19:42:11, continuing the record above")
        XCTAssertEqual(DecoderPages.logRowHelp(dated, continuation: false), "")
        let undated = RecordEntry(record: r, at: at, dated: false)
        XCTAssertEqual(
            DecoderPages.logRowHelp(undated, continuation: false),
            "No anchor dates this record: the time is when it reached the window")
        XCTAssertTrue(
            DecoderPages.logRowHelp(undated, continuation: true).hasPrefix(
                "19:42:11, continuing the record above. No anchor"))
    }

    /// Raw is left out when its bytes are the UTF-8 of a line already shown; binary stays.
    func testRawThatRepeatsAShownLineIsLeftOut() {
        let text = "N0CALL-2, checking in from the north side, no traffic."
        XCTAssertFalse(DecoderPages.showsRaw(Data(text.utf8), shown: [text, "en"]))
        XCTAssertFalse(DecoderPages.showsRaw(Data("en".utf8), shown: [text, "en"]))
        XCTAssertTrue(DecoderPages.showsRaw(Data(text.utf8), shown: ["N0CALL-2"]))
        XCTAssertTrue(DecoderPages.showsRaw(Data(text.utf8), shown: [text + " "]))
        // An ADS-B frame is not UTF-8; an APRS frame that is says more than the summary.
        XCTAssertTrue(
            DecoderPages.showsRaw(Data([0x8d, 0x48, 0x40, 0xd6, 0x20, 0x2c]), shown: [text]))
        XCTAssertTrue(
            DecoderPages.showsRaw(
                Data("N0CALL-3>APRS,WIDE2-1:!4903.50N/07201.75W-".utf8), shown: ["N0CALL-3"]))
        XCTAssertFalse(DecoderPages.showsRaw(Data(), shown: [""]))
    }

    /// Speech's summary is `{text}`: the text is the line above the fields, so it is not listed
    /// again. A field that is only part of the summary stays.
    func testAFieldTheSummaryAlreadyShowsIsLeftOut() {
        let fields: [String: Leyline_V1_FieldValue] = [
            "text": .with { $0.text = "N0CALL, checking in" },
            "name": .with { $0.text = "EVER GIVEN" },
        ]
        let rows = DecoderPages.fieldRows(
            fields, manifest: manifest(), summary: "N0CALL, checking in")
        XCTAssertEqual(rows.map(\.name), ["name"])
        XCTAssertEqual(
            DecoderPages.fieldRows(
                fields, manifest: manifest(), summary: "EVER GIVEN · N0CALL, checking in"
            ).map(\.name), ["name", "text"])
        XCTAssertEqual(
            DecoderPages.fieldRows(
                ["text": .with { $0.text = "hello" }], manifest: manifest(), summary: "hello"),
            [], "nothing left, no Fields group")
    }

    func testColumnHeadsAreLeyTracks() {
        XCTAssertEqual(DecoderPages.columnHead("sog_kn", manifest: manifest()), "SOG (kn)")
        XCTAssertEqual(DecoderPages.columnHead("cog_deg", manifest: manifest()), "COG (°)")
        XCTAssertEqual(DecoderPages.columnHead("call_sign", manifest: manifest()), "CALL SIGN")
        XCTAssertTrue(DecoderPages.columnIsNumeric("sog_kn", manifest: manifest()))
        XCTAssertFalse(DecoderPages.columnIsNumeric("name", manifest: manifest()))
    }

    /// A column's precision is not part of its head, its numeric test or the name column's.
    func testAColumnsPrecisionIsNotPartOfItsHead() {
        XCTAssertEqual(DecoderPages.columnHead("sog_kn:1", manifest: manifest()), "SOG (kn)")
        XCTAssertTrue(DecoderPages.columnIsNumeric("cog_deg:0", manifest: manifest()))
        var d = Leyline_V1_DecoderDisplay()
        d.columns = ["callsign:0", "altitude_ft:0"]
        d.entityName = "[{callsign}]"
        XCTAssertEqual(DecoderPages.tableColumns(d), ["altitude_ft:0"])
        XCTAssertEqual(
            DecoderPages.tableHeads(["sog_kn:1"], manifest: manifest()),
            ["TRANSMITTER", "SOG (kn)", "SEEN", "LAST HEARD", "LATEST"])
    }

    /// The altitude reads in the decoder's own unit when it sends `altitude_<unit>`, else in the
    /// promoted metres.
    func testAltitudeIsInTheDecodersOwnUnit() {
        var m = manifest()
        var ft = Leyline_V1_FieldHint()
        ft.name = "altitude_ft"
        ft.type = .number
        ft.unit = "ft"
        m.fields.append(ft)
        let f = ["altitude_ft": Leyline_V1_FieldValue.with { $0.number = 36000 }]
        XCTAssertEqual(
            DecoderPages.altitudeWords(metres: 10972.8, fields: f, manifest: m), "36000 ft")
        // No hint: the unit is the name's suffix.
        XCTAssertEqual(
            DecoderPages.altitudeWords(metres: 10972.8, fields: f, manifest: manifest()),
            "36000 ft")
        XCTAssertEqual(
            DecoderPages.altitudeWords(metres: 124.4, fields: [:], manifest: m), "124 m")
        let metres = ["altitude_m": Leyline_V1_FieldValue.with { $0.number = 99 }]
        XCTAssertEqual(
            DecoderPages.altitudeWords(metres: 124.4, fields: metres, manifest: m), "124 m")
    }

    /// The Decoders place writes a frequency in a sentence in MHz, at 1090 MHz too, and the
    /// header names the job's state and frequency without its detail.
    func testFrequenciesInTheDecodersPlaceAreInMHz() {
        XCTAssertEqual(DecoderPages.frequencyWords(1_090_000_000), "1090.000 MHz")
        XCTAssertEqual(DecoderPages.frequencyWords(462_612_500), "462.6125 MHz")
        XCTAssertEqual(DecoderPages.frequencyWords(144_390_000), "144.390 MHz")
        XCTAssertEqual(DecoderPlacement.mhz(1_090_600_000), "1090.600 MHz")
        var j = job("job_1", decoder: "adsb", state: .running)
        if case .decode(var d)? = j.config {
            d.frequencyHz = 1_090_000_000
            j.config = .decode(d)
        }
        j.statusDetail = "decoding with adsb: no records yet"
        XCTAssertEqual(DecoderPages.headerWords(j), "Running · 1090.000 MHz")
    }

    func testAgesAreCoarsenedAsAPersonSaysThem() {
        XCTAssertEqual(DecoderPages.agoWords(0.5), "just now")
        XCTAssertEqual(DecoderPages.agoWords(12), "12 s ago")
        XCTAssertEqual(DecoderPages.agoWords(250), "4 min ago")
        XCTAssertEqual(DecoderPages.agoWords(3 * 3600 + 5), "3 h ago")
        XCTAssertEqual(DecoderPages.agoWords(-5), "just now")
    }

    func testRawBytesAreHexEightALine() {
        let d = Data((0..<18).map { UInt8($0 * 15) })
        XCTAssertEqual(
            DecoderPages.hexLines(d),
            ["00 0f 1e 2d 3c 4b 5a 69", "78 87 96 a5 b4 c3 d2 e1", "f0 ff"])
    }

    func testTransmittersAreListedByTheirNameThenID() {
        var table = EntityTable()
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        for (i, id) in ["A1F002", "A1F010", "A1F001", "A1F003"].enumerated() {
            table.apply(record("rec_\(i)", device: id, kind: "position"), at: t + Double(i))
        }
        let names = ["A1F001": "LEY101", "A1F002": "LEY20", "A1F010": "LEY3", "A1F003": "LEY3"]
        let rows = DecoderPages.byName(table.rows) { names[$0.deviceID] ?? $0.deviceID }
        // Numbers in a name sort as a person reads them: LEY3 before LEY20, before LEY101.
        XCTAssertEqual(rows.map(\.deviceID), ["A1F003", "A1F010", "A1F002", "A1F001"])
    }

    func testTheTableLeavesOutTheColumnTheNameShows() {
        var d = Leyline_V1_DecoderDisplay()
        d.columns = ["callsign", "altitude_ft", "squawk"]
        d.entityName = "[{callsign}]"
        XCTAssertEqual(DecoderPages.tableColumns(d), ["altitude_ft", "squawk"])
        d.entityName = "{callsign} {squawk}"
        XCTAssertEqual(DecoderPages.tableColumns(d), ["callsign", "altitude_ft", "squawk"])
        d.entityName = "[{name}]"
        XCTAssertEqual(DecoderPages.tableColumns(d), ["callsign", "altitude_ft", "squawk"])
        d.entityName = ""
        XCTAssertEqual(DecoderPages.tableColumns(d), ["callsign", "altitude_ft", "squawk"])
        XCTAssertEqual(DecoderPages.tableColumns(nil), [])
    }

    func testSignalWordsNameWhatWasMeasured() {
        var r = record("rec_1")
        XCTAssertNil(DecoderPages.signalWords(r))
        r.rssiDbfs = -42.13
        XCTAssertEqual(DecoderPages.signalWords(r), "-42.1 dBFS")
        r.snrDb = 18
        XCTAssertEqual(DecoderPages.signalWords(r), "-42.1 dBFS · 18.0 dB SNR")
    }

    func testATrailKeepsTheLastFiftyDistinctPositions() {
        var table = EntityTable()
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<60 {
            var r = record("rec_\(i)", device: "A1F001", kind: "position")
            r.position.latitude = 37 + Double(i) / 100
            r.position.longitude = -122
            table.apply(r, at: t + Double(i))
            // The same position again adds nothing.
            table.apply(r, at: t + Double(i) + 0.5)
        }
        var heading = record("rec_v", device: "A1F001", kind: "velocity")
        heading.fields["track_deg"] = .with { $0.number = 284 }
        table.apply(heading, at: t + 100)
        let e = try! XCTUnwrap(table.rows.first)
        XCTAssertEqual(e.trail.count, EntityTable.trailLength)
        XCTAssertEqual(e.trail.first?.latitude ?? 0, 37.10, accuracy: 1e-9)
        XCTAssertEqual(e.trail.last?.latitude ?? 0, 37.59, accuracy: 1e-9)
        XCTAssertEqual(e.count, 121)
        XCTAssertEqual(e.heading, 284)
    }

    func testTheSidebarListsEachDecoderOnce() {
        var a = manifest()
        a.name = "speech"
        var b = a
        b.version = "scripted"
        var c = manifest()
        c.display.title = "Vessels"
        XCTAssertEqual(DecoderPages.listed([a, b, c]).map(\.name), ["speech", "ais"])
        XCTAssertEqual(DecoderPages.title(c), "Vessels")
        XCTAssertEqual(DecoderPages.title(a), "speech")
    }

    // MARK: The labels file

    func testLabelsRoundTripTheFileLeyWrites() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("labels.json").path
        // As go/pkg/labels writes it; the map key wins over the entry's own id.
        try Data(
            #"{"labels":{"N0CALL-9":{"device_id":"x","name":"Bob's car","protocol":"aprs","updated_ns":5},"A1F001":{"device_id":"A1F001","name":"Medevac","updated_ns":6}}}"#
                .utf8
        ).write(to: URL(fileURLWithPath: path))
        var store = LabelStore(path: path)
        XCTAssertThrowsError(try store.set(deviceID: "a", name: "b", protocolName: ""))
        try store.load()
        XCTAssertEqual(store.name(of: "N0CALL-9"), "Bob's car")
        XCTAssertEqual(store.labels["N0CALL-9"]?.deviceID, "N0CALL-9")
        store.now = { Date(timeIntervalSince1970: 1_800_000_000) }
        try store.set(deviceID: "366999101", name: "  Pilot boat ", protocolName: "ais")
        try store.set(deviceID: "A1F001", name: "", protocolName: "adsb")
        var again = LabelStore(path: path)
        try again.load()
        XCTAssertEqual(again.name(of: "366999101"), "Pilot boat")
        XCTAssertEqual(again.labels["366999101"]?.protocolName, "ais")
        XCTAssertEqual(again.labels["366999101"]?.updatedNs, 1_800_000_000_000_000_000)
        XCTAssertNil(again.name(of: "A1F001"))
        let text = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(text.contains(#""device_id" : "366999101""#), text)
        XCTAssertFalse(text.contains(#""protocol" : """#), text)
    }

    func testAMalformedLabelsFileIsNotWrittenOver() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("labels.json").path
        try Data("{not json".utf8).write(to: URL(fileURLWithPath: path))
        var store = LabelStore(path: path)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.set(deviceID: "a", name: "b", protocolName: ""))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "{not json")
    }

    func testTheLabelsPathIsLeysOwn() {
        XCTAssertEqual(
            LabelStore.defaultPath(environment: ["LEYLINE_LABELS": "/tmp/l.json"]), "/tmp/l.json")
        #if os(macOS)
            XCTAssertEqual(
                LabelStore.defaultPath(environment: ["HOME": "/Users/x"]),
                "/Users/x/Library/Application Support/Leyline/labels.json")
        #endif
    }

    /// testdata/decoders/head-cases.json, which `ley track`'s test reads too: a column is headed
    /// by its hint's label, else its name, with the hint's unit (DA-18).
    func testColumnHeadsFollowTheSharedVectors() throws {
        struct Hint: Decodable {
            var name: String
            var label: String?
            var type: String
            var unit: String?
        }
        struct Case: Decodable {
            var name: String
            var column: String
            var hint: Hint?
            var head: String
            var numeric: Bool
        }
        struct File: Decodable { var cases: [Case] }
        let url = DecoderVectorsTests.dir.appendingPathComponent("head-cases.json")
        let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
        XCTAssertFalse(file.cases.isEmpty)
        for c in file.cases {
            var m = Leyline_V1_DecoderManifest()
            if let h = c.hint {
                let type = try XCTUnwrap(
                    Leyline_V1_FieldType(
                        rawValue: [
                            "TEXT": 1, "INTEGER": 2, "NUMBER": 3,
                            "FLAG": 4, "DATA": 5,
                        ][h.type] ?? -1), "\(c.name): type \(h.type)")
                m.fields = [
                    .with {
                        $0.name = h.name
                        $0.label = h.label ?? ""
                        $0.type = type
                        $0.unit = h.unit ?? ""
                    }
                ]
            }
            XCTAssertEqual(DecoderPages.columnHead(c.column, manifest: m), c.head, c.name)
            XCTAssertEqual(DecoderPages.columnIsNumeric(c.column, manifest: m), c.numeric, c.name)
        }
    }
}
