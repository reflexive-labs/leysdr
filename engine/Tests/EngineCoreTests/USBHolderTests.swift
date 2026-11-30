// SPDX-License-Identifier: GPL-3.0-or-later

// Who holds a radio: the IORegistry string, the choice among interface clients, the DEVICE_BUSY
// sentence, and the registry publishing the holder of a held radio.

import Foundation
import Synchronization
import XCTest
@testable import EngineCore

final class USBHolderTests: XCTestCase {
    func testParsesUserClientCreator() {
        XCTAssertEqual(USBHolder.parseCreator("pid 2273, leylined"), USBHolder(pid: 2273, name: "leylined"))
        XCTAssertEqual(USBHolder.parseCreator("pid 412, SDR++"), USBHolder(pid: 412, name: "SDR++"))
        XCTAssertEqual(USBHolder.parseCreator("pid 9, Google Chrome Helper"), USBHolder(pid: 9, name: "Google Chrome Helper"))
        XCTAssertNil(USBHolder.parseCreator(""))
        XCTAssertNil(USBHolder.parseCreator("pid , leylined"))
        XCTAssertNil(USBHolder.parseCreator("pid 12"))
        XCTAssertNil(USBHolder.parseCreator("pid 12, "))
        XCTAssertNil(USBHolder.parseCreator("process 12, x"))
    }

    /// Another process wins over a stale client of our own; ours is named when it is alone.
    func testChoosesAnotherProcessOverOurOwn() {
        let ours = USBHolder(pid: 100, name: "leylined"), sdr = USBHolder(pid: 412, name: "SDR++")
        XCTAssertEqual(USBHolder.choose([ours, sdr], ownPID: 100), sdr)
        XCTAssertEqual(USBHolder.choose([sdr, ours], ownPID: 100), sdr)
        XCTAssertEqual(USBHolder.choose([ours], ownPID: 100), ours)
        XCTAssertNil(USBHolder.choose([], ownPID: 100))
    }

    func testHeldMessages() {
        XCTAssertEqual(USBHolder.heldMessage(radio: "HackRF Pro", holder: USBHolder(pid: 412, name: "SDR++"), ownPID: 100),
                       "SDR++ (pid 412) has the HackRF Pro; quit it and retry")
        XCTAssertEqual(USBHolder.heldMessage(radio: "HackRF Pro", holder: USBHolder(pid: 2289, name: "leylined"), ownPID: 100),
                       "a second leylined (pid 2289) has the HackRF Pro; only one daemon should run. Quit it and retry")
        XCTAssertEqual(USBHolder.heldMessage(radio: "HackRF Pro", holder: USBHolder(pid: 100, name: "leylined"), ownPID: 100),
                       "the daemon is holding a stale handle on the HackRF Pro; restart the daemon or replug the radio")
        XCTAssertEqual(USBHolder.heldMessage(radio: "HackRF Pro", holder: nil, ownPID: 100),
                       "another program has the HackRF Pro (rtl_tcp, SDR++, GQRX?); quit it and retry")
        XCTAssertEqual(USBHolder.heldMessage(radio: "", holder: nil, ownPID: 100),
                       "another program has the radio (rtl_tcp, SDR++, GQRX?); quit it and retry")
    }

    func testReadsHolderFromFeatures() {
        XCTAssertEqual(USBHolder(features: ["held_by": .text("SDR++"), "held_by_pid": .integer(412)]),
                       USBHolder(pid: 412, name: "SDR++"))
        XCTAssertNil(USBHolder(features: ["held_by": .text("SDR++")]))
        XCTAssertNil(USBHolder(features: [:]))
    }

    /// A serial nothing has is not found, on every platform.
    func testLookupOfUnknownSerialFindsNobody() {
        XCTAssertNil(USBHolder.lookup(serial: "no-such-serial-\(UInt32.random(in: 0...UInt32.max))", driver: "hackrf"))
        XCTAssertNil(USBHolder.lookup(serial: "", driver: "rtlsdr"))
    }

    /// The registry names a held HackRF's holder, follows it when it changes (including to the
    /// daemon's own stale handle), keeps it through a pass inside the backoff, and drops it when
    /// the radio is free.
    func testRegistryPublishesAndClearsHolder() async throws {
        let serial = "0000000000000000147865de28826cdf"
        let holder = Mutex<USBHolder?>(USBHolder(pid: 412, name: "SDR++"))
        let registry = DefaultDeviceRegistry(pollIntervalMs: 1_000, enumerateHardware: false) { s, driver in
            XCTAssertEqual(s, serial)
            XCTAssertEqual(driver, HackRFDevice.driverName)
            return holder.withLock { $0 }
        }
        var events = registry.events().makeAsyncIterator()
        let busy = HackRFProbe(serial: serial, model: "HackRF", probed: false, openError: -1_000)

        _ = await registry.advanceTickAndProbeGate()
        await registry.applyHackRFProbes([busy])
        guard case .arrived(let held) = try await next(&events) else { return XCTFail("expected arrived") }
        XCTAssertEqual(held.state, .inUse)
        XCTAssertEqual(held.features["held_externally"], .flag(true))
        XCTAssertEqual(held.features["held_by"], .text("SDR++"))
        XCTAssertEqual(held.features["held_by_pid"], .integer(412))

        // A pass that did not probe (inside the backoff) keeps the holder last seen.
        await registry.applyHackRFProbes([HackRFProbe(serial: serial, model: "HackRF", probed: false)])
        let kept = await registry.devices.first
        XCTAssertEqual(kept?.features["held_by"], .text("SDR++"))

        // The holder becomes our own stale handle: still IN_USE and held, named as the daemon.
        holder.withLock { $0 = USBHolder(pid: getpid(), name: "leylined") }
        await registry.applyHackRFProbes([busy])
        guard case .changed(let stale) = try await next(&events) else { return XCTFail("expected changed") }
        XCTAssertEqual(stale.state, .inUse)
        XCTAssertEqual(stale.features["held_externally"], .flag(true))
        XCTAssertEqual(stale.features["held_by"], .text("leylined"))
        XCTAssertEqual(stale.features["held_by_pid"], .integer(Int64(getpid())))

        holder.withLock { $0 = nil }
        await registry.applyHackRFProbes([HackRFProbe(serial: serial, model: "HackRF Pro")])
        guard case .changed(let free) = try await next(&events) else { return XCTFail("expected changed") }
        XCTAssertEqual(free.state, .available)
        XCTAssertNil(free.features["held_externally"])
        XCTAssertNil(free.features["held_by"])
        XCTAssertNil(free.features["held_by_pid"])
    }
}
