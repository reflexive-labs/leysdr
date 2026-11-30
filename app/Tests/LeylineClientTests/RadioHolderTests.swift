// SPDX-License-Identifier: Apache-2.0

import Foundation
import LeylineProto
import XCTest

@testable import LeylineClient

/// A radio another program holds, in the window's words: who holds it, by the features the daemon
/// reports, the sentence for each holder, and which one a restart of the engine clears.
final class RadioHolderTests: XCTestCase {
    static let daemonPID: Int64 = 100

    func held(by name: String? = nil, pid: Int64? = nil, id: String = "dev_1")
        -> Leyline_V1_DeviceDescriptor
    {
        var d = Leyline_V1_DeviceDescriptor()
        d.deviceID = id
        d.model = "HackRF Pro"
        d.state = .inUse
        d.features["held_externally"] = .with { $0.flag = true }
        if let name { d.features["held_by"] = .with { $0.text = name } }
        if let pid { d.features["held_by_pid"] = .with { $0.integer = pid } }
        return d
    }

    func holder(_ d: Leyline_V1_DeviceDescriptor) -> RadioHolder? {
        RadioHolder(d, daemonPID: Self.daemonPID)
    }

    func testTheHolderComesFromTheFeatures() {
        XCTAssertEqual(holder(held(by: "SDR++", pid: 412)), .otherProgram(name: "SDR++", pid: 412))
        XCTAssertEqual(holder(held(by: "leylined", pid: 2289)), .secondDaemon(pid: 2289))
        XCTAssertEqual(holder(held(by: "leylined", pid: Self.daemonPID)), .staleHandle)
        XCTAssertEqual(
            holder(held(pid: Self.daemonPID)), .staleHandle, "the pid decides, named or not")
        XCTAssertEqual(holder(held()), .unknown, "a daemon that could not tell")
        XCTAssertEqual(holder(held(by: "leylined")), .secondDaemon(pid: nil))
    }

    func testAnUnknownDaemonPidIsNeverTheHolder() {
        XCTAssertEqual(
            RadioHolder(held(by: "leylined", pid: 0), daemonPID: 0), .secondDaemon(pid: nil))
        XCTAssertEqual(
            RadioHolder(held(by: "SDR++", pid: 412), daemonPID: 0),
            .otherProgram(name: "SDR++", pid: 412))
    }

    func testARadioNotHeldExternallyHasNoHolder() {
        var ours = held(by: "SDR++", pid: 412)
        ours.features["held_externally"] = nil
        XCTAssertNil(holder(ours), "in use by Leyline itself")
        var free = held(by: "SDR++")
        free.state = .available
        XCTAssertNil(holder(free))
        var off = held()
        off.features["held_externally"] = .with { $0.flag = false }
        XCTAssertNil(holder(off))
    }

    func testTheSentences() {
        XCTAssertEqual(
            holder(held(by: "SDR++", pid: 412))?.sentence(radio: "HackRF Pro"),
            "SDR++ is using the HackRF Pro. Quit it, then try again.")
        XCTAssertEqual(
            holder(held(by: "leylined", pid: 2289))?.sentence(radio: "HackRF Pro"),
            "A second Leyline engine (pid 2289) is holding the HackRF Pro. Quit leylined 2289 in Activity Monitor, then try again."
        )
        XCTAssertEqual(
            RadioHolder.secondDaemon(pid: nil).sentence(radio: "HackRF Pro"),
            "A second Leyline engine is holding the HackRF Pro. Quit it, then try again.")
        XCTAssertEqual(
            RadioHolder.staleHandle.sentence(radio: "HackRF Pro"),
            "The engine lost its hold on the HackRF Pro. Restart the engine, or unplug the radio and plug it back in."
        )
        XCTAssertEqual(
            RadioHolder.unknown.sentence(radio: "HackRF Pro"),
            "Another program is using the HackRF Pro. Quit it, then try again.")
        XCTAssertEqual(
            RadioHolder.unknown.sentence(radio: ""),
            "Another program is using the radio. Quit it, then try again.")
        var driverOnly = held(by: "GQRX")
        driverOnly.model = ""
        driverOnly.driver = "rtlsdr"
        XCTAssertEqual(
            holder(driverOnly)?.sentence(for: driverOnly),
            "GQRX is using the rtlsdr. Quit it, then try again.")
    }

    func testNoPidIsShownForAnOrdinaryProgram() {
        let words = holder(held(by: "SDR++", pid: 412))!.sentence(radio: "HackRF Pro")
        XCTAssertFalse(words.contains("412"))
    }

    func testOnlyAStaleHandleOffersARestart() {
        XCTAssertTrue(RadioHolder.staleHandle.offersRestart)
        XCTAssertFalse(RadioHolder.secondDaemon(pid: 2289).offersRestart)
        XCTAssertFalse(RadioHolder.otherProgram(name: "SDR++", pid: 412).offersRestart)
        XCTAssertFalse(RadioHolder.unknown.offersRestart)
        XCTAssertEqual(RadioHolder.restartTitle, "Restart engine")
    }

    func testTheStateWordsSayWhoHasIt() {
        XCTAssertEqual(
            RadioHolder.otherProgram(name: "SDR++", pid: nil).stateWords,
            "connected, in use by SDR++")
        XCTAssertEqual(
            RadioHolder.secondDaemon(pid: 1).stateWords, "connected, in use by a second engine")
        XCTAssertEqual(RadioHolder.staleHandle.stateWords, "connected, held by the engine")
        XCTAssertEqual(RadioHolder.unknown.stateWords, "connected, in use by another program")
    }

    static let raw =
        "SDR++ (pid 412) has the HackRF Pro; quit it and retry"

    func reason(
        code: String = "DEVICE_BUSY", message: String = raw, target: String = "",
        deviceID: String? = nil, devices: [Leyline_V1_DeviceDescriptor]
    ) -> String {
        RadioHolder.reason(
            code: code, message: message, target: target, deviceID: deviceID, devices: devices,
            daemonPID: Self.daemonPID)
    }

    func testABusyRefusalOnAHeldRadioIsTheHoldersSentence() {
        let d = held(by: "SDR++", pid: 412)
        let sentence = "SDR++ is using the HackRF Pro. Quit it, then try again."
        XCTAssertEqual(reason(devices: [d]), sentence, "the one radio held")
        XCTAssertEqual(reason(target: "dev_1", devices: [d]), sentence)
        XCTAssertEqual(reason(deviceID: "dev_1", devices: [d]), sentence)
        XCTAssertEqual(
            reason(code: "", message: Self.raw, deviceID: "dev_1", devices: [d]), sentence,
            "a failed job that carries no code")
    }

    func testOtherRefusalsKeepTheDaemonsWords() {
        let d = held(by: "SDR++", pid: 412)
        XCTAssertEqual(
            reason(code: "FREQ_OUT_OF_RANGE", message: "out of range", devices: [d]),
            "out of range")
        XCTAssertEqual(reason(code: "DEVICE_BUSY", message: "", devices: []), "DEVICE_BUSY")
        var free = d
        free.features = [:]
        free.state = .inUse
        XCTAssertEqual(
            reason(message: "a recording has the radio", devices: [free]),
            "a recording has the radio", "busy with Leyline's own work")
        let other = held(by: "GQRX", id: "dev_2")
        XCTAssertEqual(
            reason(
                message: "a recording has the radio", deviceID: "dev_1", devices: [free, other]),
            "a recording has the radio", "the radio acted on is not the held one")
        XCTAssertEqual(
            reason(target: "dev_1", deviceID: "dev_2", devices: [free, other]), Self.raw,
            "the target names the radio")
    }

    func testOnlyABusyRefusalOnAHeldRadioSaysItself() {
        let d = held(by: "SDR++", pid: 412)
        let busy = LeylineError(code: "DEVICE_BUSY", message: Self.raw)
        XCTAssertTrue(RadioHolder.saysItself(busy, deviceID: "dev_1", devices: [d]))
        XCTAssertTrue(
            RadioHolder.saysItself(busy, deviceID: nil, devices: [d]), "the one radio held")
        XCTAssertFalse(
            RadioHolder.saysItself(
                LeylineError(code: "FREQ_OUT_OF_RANGE", message: "out of range"),
                deviceID: "dev_1", devices: [d]),
            "another refusal is shown")
        var free = d
        free.features = [:]
        XCTAssertFalse(
            RadioHolder.saysItself(busy, deviceID: "dev_1", devices: [free]),
            "busy with Leyline's own work: the chip says nothing of it")
        let other = held(by: "GQRX", id: "dev_2")
        XCTAssertFalse(
            RadioHolder.saysItself(busy, deviceID: "dev_1", devices: [free, other]),
            "the radio acted on is not the held one")
    }

    func testTheErrorFormReadsItsTarget() {
        let d = held(by: "leylined", pid: Self.daemonPID)
        let e = LeylineError(code: "DEVICE_BUSY", message: Self.raw, target: "dev_1")
        XCTAssertEqual(
            RadioHolder.reason(e, deviceID: nil, devices: [d], daemonPID: Self.daemonPID),
            "The engine lost its hold on the HackRF Pro. Restart the engine, or unplug the radio and plug it back in."
        )
    }

    func testRadioHealthSaysWhoHoldsIt() {
        let d = held(by: "SDR++", pid: 412)
        XCTAssertEqual(
            RadioHealth.stateWords(d, daemonPID: Self.daemonPID), "connected, in use by SDR++")
        XCTAssertEqual(
            RadioHealth.tooltip(name: "HackRF Pro", device: d, daemonPID: Self.daemonPID),
            "SDR++ is using the HackRF Pro. Quit it, then try again.")
        var ours = d
        ours.features = [:]
        XCTAssertEqual(RadioHealth.stateWords(ours), "connected, in use")
        XCTAssertEqual(RadioHealth.tooltip(name: "HackRF Pro", device: ours), "HackRF Pro")
    }
}
