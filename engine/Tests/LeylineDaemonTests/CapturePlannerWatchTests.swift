// SPDX-License-Identifier: GPL-3.0-or-later

// `CapturePlanner.shareWatch`: whether a held watch can share a capture a person is listening on by
// moving it under their channel, against hand-built ledgers. The geometry: it fits by moving the
// centre; it fits only at a faster rate; it cannot fit; a recording or a decoder stops the move; a
// file radio cannot move; and the minute's back-off stops every move but the first.

import EngineCore
import Foundation
@testable import LeylineServer
import LeylineProto
import XCTest

final class CapturePlannerWatchTests: XCTestCase {
    private static let now: Int64 = 1_000_000_000_000_000_000
    private static let dev = DeviceID().string
    private static let watch = "job_watch"

    private func dongle(driver: String = "rtlsdr") -> Leyline_V1_DeviceDescriptor {
        .with {
            $0.deviceID = Self.dev
            $0.driver = driver
            $0.model = "NESDR SMArt v5"
            $0.state = .available
            $0.tuningRanges = [.with { $0.minHz = 24_000_000; $0.maxHz = 1_766_000_000 }]
            $0.sampleRates = [1_024_000, 2_048_000, 2_400_000, 3_200_000]
        }
    }

    private func hackrf() -> Leyline_V1_DeviceDescriptor {
        .with {
            $0.deviceID = Self.dev
            $0.driver = "hackrf"
            $0.model = "HackRF One"
            $0.state = .available
            $0.tuningRanges = [.with { $0.minHz = 1_000_000; $0.maxHz = 6_000_000_000 }]
            $0.sampleRates = [2_000_000, 2_400_000, 4_000_000, 8_000_000, 10_000_000, 12_500_000, 16_000_000, 20_000_000]
        }
    }

    private func fileRadio(at hz: UInt64) -> Leyline_V1_DeviceDescriptor {
        .with {
            $0.deviceID = Self.dev
            $0.driver = FilePlaybackDevice.driverName
            $0.model = "ht.cu8"
            $0.state = .available
            $0.tuningRanges = [.with { $0.minHz = hz; $0.maxHz = hz }]
            $0.sampleRates = [2_400_000]
        }
    }

    private func capture(at hz: UInt64, rate: UInt64 = 2_400_000, claims: [Leyline_V1_Claim], wroteAgoS: Int64? = nil) -> Leyline_V1_Capture {
        .with {
            $0.captureID = "cap_a"
            $0.deviceID = Self.dev
            $0.centerHz = hz
            $0.sampleRate = rate
            $0.state = .captureActive
            $0.claims = claims
            if let ago = wroteAgoS { $0.activity.lastInteractiveWriteNs = Self.now - ago * 1_000_000_000 }
        }
    }

    private func person(_ kind: String = "cli", at hz: UInt64) -> Leyline_V1_Claim {
        .with {
            $0.claimID = "clm_person"
            $0.holder = .with { $0.kind = kind; $0.clientID = "\(kind)_1" }
            $0.kind = .claimChannel
            $0.priority = .priorityPerson
            $0.covers = .with { $0.frequencyHz = hz; $0.bandwidthHz = 12_500 }
        }
    }

    private func presence() -> Leyline_V1_Claim {
        .with {
            $0.claimID = "clm_here"
            $0.holder = .with { $0.kind = "cli"; $0.clientID = "cli_1" }
            $0.kind = .claimListen
            $0.priority = .priorityPerson
        }
    }

    private func jobClaim(_ job: String, kind: Leyline_V1_ClaimKind, covers hz: UInt64? = nil, centred: UInt64? = nil,
                          rate: UInt64 = 0) -> Leyline_V1_Claim
    {
        .with {
            $0.claimID = "clm_\(job)"
            $0.holder = .with { $0.kind = "job"; $0.clientID = job }
            $0.kind = kind
            $0.priority = .priorityJob
            $0.sampleRateHz = rate
            if let hz { $0.covers = .with { $0.frequencyHz = hz; $0.bandwidthHz = 12_500 } }
            if let centred { $0.centred = .with { $0.frequencyHz = centred; $0.toleranceHz = 0 } }
        }
    }

    private func share(_ range: ClosedRange<UInt64>, _ device: Leyline_V1_DeviceDescriptor, _ cap: Leyline_V1_Capture,
                       jobs: [Leyline_V1_Job] = [], asked: Bool = true) -> CapturePlanner.WatchShare
    {
        let state = Leyline_V1_GetStateResponse.with {
            $0.devices = [device]
            $0.captures = [cap]
            $0.jobs = jobs
        }
        return CapturePlanner.shareWatch(range: range, capture: cap, holder: Self.watch, state: state, nowNs: Self.now, asked: asked)
    }

    private func reason(_ share: CapturePlanner.WatchShare) -> String {
        if case .cannot(let why, _, _) = share { return why }
        return ""
    }

    // MARK: It fits

    func testARangeWatchableAsTheCaptureIsMovesNothing() {
        let cap = capture(at: 146_000_000, claims: [person(at: 146_000_000)])
        XCTAssertEqual(share(146_240_000 ... 146_900_000, dongle(), cap), .asIs)
    }

    /// A terminal on 146.52 MHz at the centre, a watch of 146.4 to 146.6 MHz: the range clears the
    /// DC hole 200 kHz up, the nearest centre that does, and the channel stays well inside the span.
    func testFitsByMovingTheCentre() {
        let cap = capture(at: 146_520_000, claims: [person(at: 146_520_000)])
        XCTAssertEqual(share(146_400_000 ... 146_600_000, dongle(), cap), .move(centerHz: 146_720_000, sampleRateHz: 2_400_000))
    }

    /// The app on GMRS channel 18, a watch of the 462 MHz channels around it.
    func testFitsAChannelInsideTheRange() {
        let cap = capture(at: 462_625_000, claims: [person("app", at: 462_625_000)])
        guard case .move(let centre, let rate) = share(462_543_750 ... 462_731_250, dongle(), cap) else {
            return XCTFail("the app's channel inside the range should share")
        }
        XCTAssertEqual(rate, 2_400_000)
        XCTAssertTrue(SessionCaptureAllocator.watchable(462_543_750 ... 462_731_250, centerHz: centre, sampleRate: rate))
        XCTAssertLessThanOrEqual(abs(Int64(centre) - 462_625_000) + 6_250, Int64(0.45 * 2_400_000), "the channel stays in the flat part of the span")
    }

    /// The whole of GMRS (462.55 to 467.725 MHz) beside the app's channel on a HackRF at 2.4 MSPS:
    /// nothing below 16 MSPS has a window that wide, and at 16 MSPS the nearest centre puts the band
    /// above it.
    func testFitsOnlyAtAFasterRate() {
        let cap = capture(at: 462_625_000, claims: [person("app", at: 462_625_000)])
        XCTAssertEqual(share(462_550_000 ... 467_725_000, hackrf(), cap), .move(centerHz: 461_750_000, sampleRateHz: 16_000_000))
    }

    /// An RTL-SDR is never raised above 2.4 MSPS for a share: above it a dongle drops samples.
    func testADongleIsNotRaisedPastItsDefaultRate() {
        let cap = capture(at: 146_520_000, claims: [person(at: 146_520_000)])
        let why = reason(share(146_000_000 ... 147_000_000, dongle(driver: "rtltcp"), cap))
        XCTAssertTrue(why.contains("do not fit in one capture of NESDR SMArt v5 at up to 2.4 MSPS"), why)
    }

    // MARK: It does not

    func testCannotFitAChannelTooFarAway() {
        let cap = capture(at: 146_520_000, claims: [person(at: 146_520_000)])
        let result = share(462_550_000 ... 462_725_000, dongle(), cap)
        XCTAssertEqual(reason(result), "a terminal is listening on 146.520 MHz, and 462.550 MHz to 462.725 MHz and 146.520 MHz do not fit in one capture of NESDR SMArt v5 at up to 2.4 MSPS")
        guard case .cannot(_, let code, let blocking) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(code, EngineError.Code.deviceBusy)
        XCTAssertEqual(blocking.map(\.claimID), ["clm_person"])
    }

    func testAnIQRecordingStopsTheMove() {
        let rec = jobClaim("job_rec", kind: .claimIq, covers: 146_520_000, rate: 2_400_000)
        let cap = capture(at: 146_520_000, claims: [person(at: 146_520_000), rec])
        let jobs = [Leyline_V1_Job.with { $0.jobID = "job_rec"; $0.state = .running; $0.record = .init() }]
        let result = share(146_400_000 ... 146_600_000, dongle(), cap, jobs: jobs)
        XCTAssertEqual(reason(result), "an IQ recording is running on this radio (job_rec), and moving the radio's centre to fit 146.400 MHz to 146.600 MHz beside it would glitch it")
    }

    func testAnAudioRecordingStopsTheMove() {
        let rec = jobClaim("job_rec", kind: .claimChannel, covers: 146_520_000)
        let cap = capture(at: 146_520_000, claims: [person(at: 146_520_000), rec])
        let jobs = [Leyline_V1_Job.with { $0.jobID = "job_rec"; $0.state = .running; $0.record = .init() }]
        XCTAssertTrue(reason(share(146_400_000 ... 146_600_000, dongle(), cap, jobs: jobs)).hasPrefix("a recording is running on this radio (job_rec)"))
    }

    func testAnIQDecoderStopsTheMove() {
        let dec = jobClaim("job_dec", kind: .claimIq, centred: 146_520_000, rate: 2_400_000)
        let cap = capture(at: 146_520_000, claims: [person(at: 146_520_000), dec])
        let jobs = [Leyline_V1_Job.with { $0.jobID = "job_dec"; $0.state = .running; $0.decode = .with { $0.decoder = "ism" } }]
        XCTAssertEqual(reason(share(146_400_000 ... 146_600_000, dongle(), cap, jobs: jobs)),
                       "another job is reading this radio (decode ism), and moving the radio's centre would move the band it reads")
    }

    /// A decoder on a channel of its own moves with the capture as the person's channel does.
    func testADecodersChannelMovesWithTheCapture() {
        let dec = jobClaim("job_aprs", kind: .claimChannel, covers: 146_550_000)
        let cap = capture(at: 146_520_000, claims: [person(at: 146_520_000), dec])
        let jobs = [Leyline_V1_Job.with { $0.jobID = "job_aprs"; $0.state = .running; $0.decode = .with { $0.decoder = "aprs" } }]
        XCTAssertEqual(share(146_400_000 ... 146_600_000, dongle(), cap, jobs: jobs), .move(centerHz: 146_720_000, sampleRateHz: 2_400_000))
    }

    func testAFileRadioCannotMove() {
        let cap = capture(at: 146_520_000, claims: [person(at: 146_520_000)])
        XCTAssertEqual(reason(share(146_400_000 ... 146_600_000, fileRadio(at: 146_520_000), cap)),
                       "ht.cu8 plays a recording made at 146.520 MHz and cannot move, and a watch there cannot see 146.400 MHz to 146.600 MHz")
    }

    func testASweepHoldsTheRadio() {
        let sweep = jobClaim("job_scan", kind: .claimSweep)
        let cap = capture(at: 146_520_000, claims: [person(at: 146_520_000), sweep])
        XCTAssertTrue(reason(share(146_400_000 ... 146_600_000, dongle(), cap)).hasPrefix("a scan is sweeping NESDR SMArt v5"))
    }

    // MARK: The minute's back-off

    /// The first placement is the person's own ask, so their write 10 s ago does not stop it; a
    /// later one waits for the minute, and says where it will move.
    func testTheBackOffStopsEveryMoveButTheFirst() {
        let cap = capture(at: 146_520_000, claims: [person(at: 146_520_000), presence()], wroteAgoS: 10)
        XCTAssertEqual(share(146_400_000 ... 146_600_000, dongle(), cap, asked: true), .move(centerHz: 146_720_000, sampleRateHz: 2_400_000))
        XCTAssertEqual(reason(share(146_400_000 ... 146_600_000, dongle(), cap, asked: false)),
                       "both fit once the radio's centre moves to 146.720 MHz, which it does once nobody has tuned the radio for a minute (the last was 10 s ago)")
        let later = capture(at: 146_520_000, claims: [person(at: 146_520_000), presence()], wroteAgoS: 61)
        XCTAssertEqual(share(146_400_000 ... 146_600_000, dongle(), later, asked: false), .move(centerHz: 146_720_000, sampleRateHz: 2_400_000))
    }

    func testTheSharersInWords() {
        let cap = capture(at: 462_625_000, claims: [person("app", at: 462_625_000), jobClaim("job_aprs", kind: .claimChannel, covers: 462_700_000),
                                                    jobClaim(Self.watch, kind: .claimIq, covers: 462_640_000)])
        XCTAssertEqual(CapturePlanner.sharers(cap, holder: Self.watch), "the app's channel on 462.625 MHz and another job's channel on 462.700 MHz")
    }
}
