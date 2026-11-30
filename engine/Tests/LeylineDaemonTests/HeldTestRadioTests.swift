// SPDX-License-Identifier: GPL-3.0-or-later

// `leylined --test-held-radio` (HeldTestDevice): the check scenes' radio that another program,
// or the daemon itself, holds. It lists as a held dongle does and refuses a capture with the
// same DEVICE_BUSY sentence.

import EngineCore
import Foundation
@testable import LeylineServer
import LeylineProto
import XCTest

final class HeldTestRadioTests: XCTestCase {
    func testTheFlagsSpellings() throws {
        XCTAssertEqual(try HeldTestDevice.Spec.parse("HackRF One,SDR++,4242"),
                       .init(model: "HackRF One", holder: .process(name: "SDR++", pid: 4242)))
        XCTAssertEqual(try HeldTestDevice.Spec.parse("RTL-SDR Blog V4, self"),
                       .init(model: "RTL-SDR Blog V4", holder: .daemon))
        XCTAssertEqual(try HeldTestDevice.Spec.parse("NESDR"), .init(model: "NESDR", holder: .unnamed))
        for bad in ["", ",SDR++,1", "HackRF,SDR++", "HackRF,SDR++,0", "HackRF,SDR++,x", "HackRF,,4", "a,b,1,2"] {
            XCTAssertThrowsError(try HeldTestDevice.Spec.parse(bad), bad)
        }
    }

    /// Each radio lists IN_USE and held, marked as a fixture, with its holder; the daemon's own
    /// is named by the daemon's pid. A capture on either is refused with the holder's sentence.
    func testAHeldTestRadioListsAsHeldAndRefusesACapture() async throws {
        let specs: [HeldTestDevice.Spec] = [
            .init(model: "HackRF One", holder: .process(name: "SDR++", pid: 4242)),
            .init(model: "RTL-SDR Blog V4", holder: .daemon),
        ]
        try await withDaemon(heldTestRadios: specs) { c in
            let state = try await c.control.getState(Leyline_V1_GetStateRequest(), metadata: testMetadata)
            XCTAssertEqual(testDevices(state.devices).count, 2)
            let other = try XCTUnwrap(state.devices.first { $0.model == "HackRF One" })
            let stale = try XCTUnwrap(state.devices.first { $0.model == "RTL-SDR Blog V4" })
            for d in [other, stale] {
                XCTAssertEqual(d.driver, HeldTestDevice.driverName)
                XCTAssertEqual(d.state, .inUse)
                XCTAssertEqual(d.features["held_externally"]?.flag, true)
                XCTAssertEqual(d.features[HeldTestDevice.fixtureFeature]?.flag, true)
            }
            XCTAssertEqual(other.features["held_by"]?.text, "SDR++")
            XCTAssertEqual(other.features["held_by_pid"]?.integer, 4242)
            XCTAssertEqual(stale.features["held_by"]?.text, "leylined")
            XCTAssertEqual(stale.features["held_by_pid"]?.integer, Int64(getpid()))

            let refusals = [
                (other, "SDR++ (pid 4242) has the HackRF One; quit it and retry"),
                (stale, "the daemon is holding a stale handle on the RTL-SDR Blog V4; restart the daemon or replug the radio"),
            ]
            for (d, sentence) in refusals {
                var request = Leyline_V1_CreateCaptureRequest()
                request.deviceID = d.deviceID
                request.centerHz = 146_000_000
                do {
                    _ = try await c.control.createCapture(request, metadata: testMetadata)
                    XCTFail("a held test radio never opens")
                } catch {
                    let (code, detail) = errorCode(error)
                    XCTAssertEqual(code, "DEVICE_BUSY", "\(error)")
                    XCTAssertEqual(detail?.message, sentence)
                }
            }
            // Still held after the refusals: nothing the registry decides frees it.
            let after = try await c.control.getState(Leyline_V1_GetStateRequest(), metadata: testMetadata)
            XCTAssertEqual(after.devices.filter { $0.state == .inUse && $0.features["held_externally"]?.flag == true }.count, 2)
        }
    }
}
