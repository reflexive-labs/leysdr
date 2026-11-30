// SPDX-License-Identifier: GPL-3.0-or-later

// HeldTestDevice: a radio that is never there to open, for check scenes. `leylined --no-hardware
// --test-held-radio` hosts one per flag, listed as a radio another program holds (IN_USE with
// `held_externally`, `held_by` and `held_by_pid`, as the registry marks a real one), so the app's
// held-radio sentences can be seen and checked with no dongle and no second program. Every open
// is refused as a real held radio's is. Its driver is `test-held` and its descriptor carries the
// `test_fixture` flag, so nothing reading the list can take it for hardware.

import Foundation

/// A listed radio held by another program, or by the daemon itself, that refuses every open.
/// Unchecked Sendable: the descriptor is read and written under `lock`.
package final class HeldTestDevice: VirtualDevice, @unchecked Sendable {
    /// `DeviceDescriptor.driver` value every held test radio reports.
    package static let driverName = "test-held"

    /// Who the radio reads as held by.
    package enum Holder: Equatable, Sendable {
        /// Held, with nobody named (a platform without the IORegistry lookup).
        case unnamed
        /// A process that is not the daemon, by name and pid.
        case process(name: String, pid: Int32)
        /// The daemon's own process: the stale-handle case.
        case daemon
    }

    /// One `--test-held-radio` value.
    package struct Spec: Equatable, Sendable {
        package var model: String
        package var holder: Holder

        package init(model: String, holder: Holder) {
            self.model = model
            self.holder = holder
        }

        /// Parses `MODEL`, `MODEL,self` or `MODEL,NAME,PID`: `self` is the daemon's own pid under
        /// the name `leylined`. Throws INVALID_ARGUMENT for anything else.
        package static func parse(_ text: String) throws -> Spec {
            let parts = text.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let bad = EngineError.invalidArgument(
                "--test-held-radio expects MODEL, MODEL,self or MODEL,NAME,PID, got \"\(text)\"", target: text)
            guard let model = parts.first, !model.isEmpty else { throw bad }
            switch parts.count {
            case 1:
                return Spec(model: model, holder: .unnamed)
            case 2 where parts[1] == "self":
                return Spec(model: model, holder: .daemon)
            case 3:
                guard !parts[1].isEmpty, let pid = Int32(parts[2]), pid > 0 else { throw bad }
                return Spec(model: model, holder: .process(name: parts[1], pid: pid))
            default:
                throw bad
            }
        }
    }

    /// The flag a held test radio's descriptor carries, beside its `test-held` driver.
    package static let fixtureFeature = "test_fixture"

    package let spec: Spec
    private let lock = NSLock()
    private var _descriptor: DeviceDescriptor

    /// `index` tells two radios of one model apart: it is the serial's number.
    package init(spec: Spec, index: Int, ownPID: Int32 = getpid()) {
        self.spec = spec
        var features: [String: FeatureValue] = [
            "held_externally": .flag(true),
            Self.fixtureFeature: .flag(true),
        ]
        if let holder = Self.holder(spec.holder, ownPID: ownPID) {
            features[USBHolder.nameFeature] = .text(holder.name)
            features[USBHolder.pidFeature] = .integer(Int64(holder.pid))
        }
        _descriptor = DeviceDescriptor(
            id: DeviceID(),
            driver: Self.driverName,
            model: spec.model,
            serial: "test-held-\(index)",
            state: .inUse,
            // An RTL-SDR's span and rate, so every band the app lists is one it would tune.
            tuningRanges: [FrequencyRange(minHz: 24_000_000, maxHz: 1_766_000_000)],
            sampleRates: [2_400_000],
            nativeFormat: .cu8,
            features: features
        )
    }

    /// The `USBHolder` a spec's holder names; nil for an unnamed one.
    private static func holder(_ h: Holder, ownPID: Int32) -> USBHolder? {
        switch h {
        case .unnamed: nil
        case .process(let name, let pid): USBHolder(pid: pid, name: name)
        case .daemon: USBHolder(pid: ownPID, name: USBHolder.daemonName)
        }
    }

    package var descriptor: DeviceDescriptor {
        lock.lock(); defer { lock.unlock() }
        return _descriptor
    }

    package var gains: [GainState] { [] }

    package func assignID(_ id: DeviceID) {
        lock.lock(); _descriptor.id = id; lock.unlock()
    }

    /// The registry's decisions are ignored but for the id: the radio stays held whatever is said.
    package func setState(_ state: DeviceState) {}

    package func setOnStateChange(_ hook: (@Sendable (DeviceState) -> Void)?) {}

    /// Refused as a held radio's open is: `DEVICE_BUSY` with the holder's sentence.
    package func open() async throws {
        let d = descriptor
        throw EngineError.deviceHeldByOtherProgram(d.id.string, radio: d.model, holder: USBHolder(features: d.features))
    }

    package func close() async {}

    package func tune(centerHz: UInt64) async throws { try await open() }

    package func setSampleRate(_ hz: UInt64) async throws { try await open() }

    package func setGain(element: String, value: GainValue) async throws {
        throw EngineError.gainElementUnknown(element, target: descriptor.id.string)
    }

    package func startStreaming(captureID: CaptureID,
                                deliver: @escaping @Sendable (SampleBuffer, SampleTime) -> Void) async throws {
        try await open()
    }

    package func stopStreaming() async {}
}
