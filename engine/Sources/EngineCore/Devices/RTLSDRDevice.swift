// SPDX-License-Identifier: GPL-3.0-or-later

// RTLSDRDevice: librtlsdr-backed RadioDevice. See docs/dev/engine-internals.md "Devices" and
// docs/decisions/S3-usb-posture.md. The async read callback is a C function that must not touch
// Swift concurrency or take locks; it wraps the USB buffer and calls the stored deliver closure.

import CRTLSDR
import Foundation
import Logging

/// Result of enumerating one RTL-SDR dongle without claiming it for streaming.
package struct RTLSDRProbe: Hashable, Sendable {
    package var index: UInt32
    package var name: String
    package var manufacturer: String
    package var product: String
    package var serial: String
    /// Tuner name ("R820T", "E4000", ...); "unknown" when the device could not be opened.
    package var tuner: String
    /// Tuner gain table in dB (empty if unknown).
    package var gainsDB: [Double]
    package var tuningRanges: [FrequencyRange]
    /// `rtlsdr_open` return code when the probe tried to open the dongle and failed (typically the
    /// USB interface is claimed by another program: rtl_tcp, SDR++, GQRX). nil when the open
    /// succeeded or was skipped.
    package var openError: Int32?

    package init(index: UInt32, name: String, manufacturer: String, product: String, serial: String,
                tuner: String, gainsDB: [Double], tuningRanges: [FrequencyRange], openError: Int32? = nil) {
        self.index = index
        self.name = name
        self.manufacturer = manufacturer
        self.product = product
        self.serial = serial
        self.tuner = tuner
        self.gainsDB = gainsDB
        self.tuningRanges = tuningRanges
        self.openError = openError
    }

    /// The USB strings could not be read: `rtlsdr_get_device_usb_strings` failed or gave no product
    /// or no serial. A dongle that has started failing its control transfers looks like this (on
    /// 2026-11-09 one came back as "Generic RTL2832U OEM" with no serial), so the registry never
    /// opens one -- each `rtlsdr_open` of a dongle in that state can make librtlsdr reset it --
    /// and counts it as a failure to answer.
    package var descriptorsUnreadable: Bool { serial.isEmpty || product.isEmpty }
}

/// One RTL2832U dongle. Control methods run on the control plane; `deliver` runs on the USB thread.
/// Unchecked Sendable: control state is read and written under `lock`; `deliver`, `captureID` and `runningIndex` are set before the USB thread starts and read only by it until it is joined.
package final class RTLSDRDevice: RadioDevice, @unchecked Sendable {
    /// A missing native library disables only this backend; the daemon and other drivers remain usable.
    package static var backendAvailable: Bool { leyline_rtlsdr_available() != 0 }
    package static var backendLoadError: String? {
        leyline_rtlsdr_load_error().map { String(cString: $0) }
    }

    /// librtlsdr's async queue, passed to `rtlsdr_read_async`. Two bytes per complex sample in
    /// cu8, so this is 524288 samples -- 218 ms at 2.4 MSPS -- of air already captured and not yet
    /// delivered at any moment. `tune` does not flush it; see `inFlightSamples`.
    static let usbBuffers: UInt32 = 32
    static let usbBufferBytes: UInt32 = 32768

    /// `rtlsdr_get_tuner_gain` answers in tenths of a dB and works in auto mode, which is the
    /// whole point: it is the only way to learn where the tuner's own AGC settled.
    package func settledGainDB(element: String) async -> Double? {
        guard element == "TUNER" else { return nil }
        return try? withLock {
            let d = try requireDev()
            let tenths = rtlsdr_get_tuner_gain(d)
            // librtlsdr answers 0 both for a genuine 0 dB setting -- the bottom entry of the
            // R820T/R828D and FC2580 tables, exactly where a strong signal parks the AGC -- and for
            // a read it could not make. It is only a failure on a tuner whose table has no 0 dB.
            if tenths == 0, !Self.knownGainTableDB(tuner: probe.tuner).contains(0) {
                throw EngineError.deviceIO("rtlsdr_get_tuner_gain returned 0", target: _descriptor.id.string)
            }
            return Double(tenths) / 10
        }
    }

    package var inFlightSamples: UInt64 {
        UInt64(Self.usbBuffers) * UInt64(Self.usbBufferBytes) / 2
    }

    /// Sample rates librtlsdr accepts without warnings (docs/dev/engine-internals.md).
    package static let sampleRates: [UInt64] = [
        250_000, 1_024_000, 1_536_000, 1_800_000, 1_920_000, 2_048_000, 2_400_000, 2_560_000, 2_880_000, 3_200_000,
    ]

    /// Current librtlsdr enumeration index; shifts when a lower-index dongle is unplugged.
    package private(set) var index: UInt32
    /// The enumeration probe this device was built from (refreshed via `updateProbe` once a degraded
    /// probe — tuner "unknown", no gain table — is replaced by a successful one).
    package private(set) var probe: RTLSDRProbe

    private let lock = NSLock()
    private var _descriptor: DeviceDescriptor
    private static let logger = Logger(label: "leyline.rtlsdr")
    private var dev: OpaquePointer?
    private var thread: Thread?
    private var streaming = false
    /// Set by `stopStreaming` before cancelling so a non-zero read_async result is not treated as a failure.
    private var cancelRequested = false
    private let joined = DispatchSemaphore(value: 0)
    /// Signalled by the USB thread right before it enters `rtlsdr_read_async`, so `stopStreaming`
    /// never issues its first cancel against a thread that has not been scheduled yet.
    private let started = DispatchSemaphore(value: 0)
    private var _onStateChange: (@Sendable (DeviceState) -> Void)?
    private var centerHz: UInt64
    private var sampleRate: UInt64
    private var gain: GainValue = .auto
    private var features: [String: FeatureValue] = [:]

    // Written by startStreaming before the thread exists; read only by the C callback.
    private var deliver: (@Sendable (SampleBuffer, SampleTime) -> Void)?
    private var captureID = CaptureID()
    private var runningIndex: UInt64 = 0

    /// Builds a device for an enumerated dongle. `id` is the registry's stable id for this serial.
    package init(probe: RTLSDRProbe, id: DeviceID) {
        index = probe.index
        self.probe = probe
        centerHz = probe.tuningRanges.first?.minHz ?? 100_000_000
        sampleRate = 2_400_000
        features = [
            "tuner": .text(probe.tuner),
            "bias_tee": .flag(false),
            "direct_sampling": .integer(0),
            "ppm_correction": .integer(0),
            "rtl_agc": .flag(false),
        ]
        _descriptor = RTLSDRDevice.makeDescriptor(probe: probe, id: id, features: features)
    }

    /// Descriptor for a probe (shared with the registry so unopened devices advertise the same shape).
    package static func makeDescriptor(probe: RTLSDRProbe, id: DeviceID, features: [String: FeatureValue]) -> DeviceDescriptor {
        let gains = probe.gainsDB
        let element = GainElement(
            name: "TUNER",
            minDB: gains.min() ?? 0,
            maxDB: gains.max() ?? 0,
            stepDB: 0,
            supportsAuto: true,
            validDB: gains
        )
        return DeviceDescriptor(
            id: id,
            driver: "rtlsdr",
            model: probe.product.isEmpty ? probe.name : probe.product,
            serial: probe.serial,
            usbLocation: "\(probe.manufacturer)/\(probe.product)/\(probe.serial)",
            state: .available,
            tuningRanges: probe.tuningRanges,
            sampleRates: sampleRates,
            nativeFormat: .cu8,
            gainElements: [element],
            providesTimestamps: false,
            features: features
        )
    }

    package var descriptor: DeviceDescriptor {
        lock.lock(); defer { lock.unlock() }
        return _descriptor
    }

    package var gains: [GainState] {
        lock.lock(); defer { lock.unlock() }
        return [GainState(element: "TUNER", value: gain)]
    }

    /// Updates the published state (registry use: `.inUse`, `.disconnected`) without firing the
    /// state-change hook — the registry already knows.
    package func setState(_ state: DeviceState) {
        lock.lock(); _descriptor.state = state; lock.unlock()
    }

    /// Called (from the USB thread) when the device flips state on its own, e.g. `.disconnected`
    /// when `rtlsdr_read_async` dies. The registry installs this to publish `changed`.
    package func setOnStateChange(_ hook: (@Sendable (DeviceState) -> Void)?) {
        lock.lock(); _onStateChange = hook; lock.unlock()
    }

    /// Device-originated transition: updates state and fires the hook outside the lock.
    private func transition(to state: DeviceState) {
        lock.lock()
        let changed = _descriptor.state != state
        _descriptor.state = state
        let hook = _onStateChange
        lock.unlock()
        if changed { hook?(state) }
    }

    /// Registry use: re-points a not-yet-open device at its new enumeration index.
    package func setIndex(_ i: UInt32) {
        lock.lock(); index = i; lock.unlock()
    }

    /// Registry use: replaces a degraded discovery probe (device was busy when first seen) with a
    /// successful one and rebuilds the descriptor — tuner, gain table, tuning ranges — keeping state.
    package func updateProbe(_ p: RTLSDRProbe) {
        withLock { applyProbe(p) }
    }

    /// `updateProbe`'s body, for callers that already hold `lock`.
    private func applyProbe(_ p: RTLSDRProbe) {
        probe = p
        index = p.index
        features["tuner"] = .text(p.tuner)
        let state = _descriptor.state
        _descriptor = RTLSDRDevice.makeDescriptor(probe: p, id: _descriptor.id, features: features)
        _descriptor.state = state
        if !_descriptor.canTune(centerHz) { centerHz = p.tuningRanges.first?.minHz ?? centerHz }
    }

    /// What an open handle says about its tuner: the name, the tuning ranges and the gain table in
    /// dB. The table is empty when librtlsdr could not read it.
    static func readTuner(_ d: OpaquePointer) -> (name: String, ranges: [FrequencyRange], gainsDB: [Double]) {
        let info = tunerInfo(rtlsdr_get_tuner_type(d))
        var gains: [Double] = []
        let n = rtlsdr_get_tuner_gains(d, nil)
        if n > 0 {
            var table = [Int32](repeating: 0, count: Int(n))
            let got = rtlsdr_get_tuner_gains(d, &table)
            if got > 0 { gains = table.prefix(Int(got)).map { Double($0) / 10.0 } }
        }
        return (info.name, info.ranges, gains)
    }

    /// The probe this device holds, brought up to date with what an open handle reported. A dongle
    /// first seen while another program held it has tuner "unknown" and no gain table, and keeps
    /// them until something opens it; the first capture to open it is that something. A tuner the
    /// handle does not name leaves the probe as it is, and a table librtlsdr would not give is the
    /// one it hard-codes for that tuner. nil when nothing changes.
    static func refreshedProbe(_ p: RTLSDRProbe, tuner: String, ranges: [FrequencyRange],
                               gainsDB: [Double]) -> RTLSDRProbe? {
        guard tuner != "unknown" else { return nil }
        var next = p
        next.tuner = tuner
        next.tuningRanges = ranges
        next.gainsDB = gainsDB.isEmpty ? knownGainTableDB(tuner: tuner) : gainsDB
        next.openError = nil
        return next == p ? nil : next
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    /// Maps a librtlsdr return code to DEVICE_IO. Only called with `lock` held (reads `_descriptor`).
    private func check(_ rc: Int32, _ call: String) throws {
        if rc < 0 { throw EngineError.deviceIO("\(call) failed: \(rc)", target: _descriptor.id.string) }
    }

    // MARK: Enumeration

    /// Tuner name and tuning ranges for a librtlsdr tuner enum (docs/dev/engine-internals.md table).
    static func tunerInfo(_ t: rtlsdr_tuner) -> (name: String, ranges: [FrequencyRange]) {
        switch t {
        case RTLSDR_TUNER_E4000:
            return ("E4000", [FrequencyRange(minHz: 52_000_000, maxHz: 1_100_000_000),
                              FrequencyRange(minHz: 1_250_000_000, maxHz: 2_200_000_000)])
        case RTLSDR_TUNER_FC0012:
            return ("FC0012", [FrequencyRange(minHz: 22_000_000, maxHz: 948_000_000)])
        case RTLSDR_TUNER_FC0013:
            return ("FC0013", [FrequencyRange(minHz: 22_000_000, maxHz: 1_100_000_000)])
        case RTLSDR_TUNER_FC2580:
            return ("FC2580", [FrequencyRange(minHz: 146_000_000, maxHz: 924_000_000)])
        case RTLSDR_TUNER_R820T:
            return ("R820T", [FrequencyRange(minHz: 24_000_000, maxHz: 1_766_000_000)])
        case RTLSDR_TUNER_R828D:
            return ("R828D", [FrequencyRange(minHz: 24_000_000, maxHz: 1_766_000_000)])
        default:
            return ("unknown", [FrequencyRange(minHz: 24_000_000, maxHz: 1_766_000_000)])
        }
    }

    /// `tunerInfo` keyed by the raw librtlsdr enum value — the numbering rtl_tcp puts in its header
    /// (0 unknown, 1 E4000, 2 FC0012, 3 FC0013, 4 FC2580, 5 R820T, 6 R828D).
    static func tunerInfo(code: UInt32) -> (name: String, ranges: [FrequencyRange]) {
        tunerInfo(rtlsdr_tuner(rawValue: code))
    }

    /// Gain tables librtlsdr hard-codes per tuner (rtl-sdr.c `rtlsdr_get_tuner_gains`), in dB.
    /// Every tuner the driver knows has a fixed table; an unknown tuner reports the single entry 0.
    static func knownGainTableDB(tuner: String) -> [Double] {
        let tenths: [Int]
        switch tuner {
        case "R820T", "R828D":
            tenths = [0, 9, 14, 27, 37, 77, 87, 125, 144, 157, 166, 197, 207, 229, 254, 280, 297, 328,
                      338, 364, 372, 386, 402, 421, 434, 439, 445, 480, 496]
        case "E4000":
            tenths = [-10, 15, 40, 65, 90, 115, 140, 165, 190, 215, 240, 290, 340, 420]
        case "FC0012":
            tenths = [-99, -40, 71, 179, 192]
        case "FC0013":
            tenths = [-99, -73, -65, -63, -60, -58, -54, 58, 61, 63, 65, 67, 68, 70, 71, 179, 181, 182,
                      184, 186, 188, 191, 197]
        default: // FC2580 and unknown tuners: librtlsdr returns { 0 }
            tenths = [0]
        }
        return tenths.map { Double($0) / 10 }
    }

    /// Enumerates attached dongles. USB strings need no open; tuner type and gain table need a brief
    /// open (a full USB reset + tuner init, 100–300 ms on real hardware), which is skipped for indexes
    /// in `claimed` (already open for streaming) and for any probe `shouldOpen` rejects (the registry
    /// passes `false` for dongles it has already probed successfully, so the open happens once per
    /// device rather than once per poll and never races a capture's own `rtlsdr_open`). Skipped
    /// devices are reported with `tuner == "unknown"` and the caller reuses its cached probe. Never
    /// throws: an unreadable device is likewise reported with `tuner == "unknown"`.
    package static func enumerate(claimed: Set<UInt32> = [], shouldOpen: (RTLSDRProbe) -> Bool = { _ in true }) -> [RTLSDRProbe] {
        guard backendAvailable else { return [] }
        let count = rtlsdr_get_device_count()
        var out: [RTLSDRProbe] = []
        out.reserveCapacity(Int(count))
        for i in 0..<count {
            let name = rtlsdr_get_device_name(i).map { String(cString: $0) } ?? ""
            var manufact = [CChar](repeating: 0, count: 256)
            var product = [CChar](repeating: 0, count: 256)
            var serial = [CChar](repeating: 0, count: 256)
            let rc = rtlsdr_get_device_usb_strings(i, &manufact, &product, &serial)
            var probe = RTLSDRProbe(
                index: i, name: name,
                manufacturer: rc == 0 ? String(cString: manufact) : "",
                product: rc == 0 ? String(cString: product) : "",
                serial: rc == 0 ? String(cString: serial) : "",
                tuner: "unknown", gainsDB: [], tuningRanges: tunerInfo(RTLSDR_TUNER_UNKNOWN).ranges
            )
            if !claimed.contains(i), shouldOpen(probe) {
                var dev: OpaquePointer?
                let rc = rtlsdr_open(&dev, i)
                if rc != 0 || dev == nil { probe.openError = rc == 0 ? -1 : rc }
                if rc == 0, let d = dev {
                    let info = readTuner(d)
                    probe.tuner = info.name
                    probe.tuningRanges = info.ranges
                    probe.gainsDB = info.gainsDB
                    rtlsdr_close(d)
                }
            }
            out.append(probe)
        }
        return out
    }

    // MARK: Control

    /// `rtlsdr_open` return codes that mean another process owns the USB interface:
    /// LIBUSB_ERROR_ACCESS (-3, macOS exclusive access) and LIBUSB_ERROR_BUSY (-6).
    package static func isClaimFailure(_ rc: Int32) -> Bool { rc == -3 || rc == -6 }

    /// Claims the dongle. `rtlsdr_open` blocks for up to hundreds of ms (USB interface claim, EEPROM
    /// read, plus the retry sleep), so the whole sequence runs on a dedicated thread via
    /// `BlockingWork.run` rather than parking a cooperative-pool thread (docs/dev/engine-internals.md).
    package func open() async throws {
        try await BlockingWork.run { [self] in
            try withLock {
                guard dev == nil else { return }
                var d: OpaquePointer?
                var rc = rtlsdr_open(&d, index)
                if RTLSDRDevice.isClaimFailure(rc) {
                    // A transient claim (registry probe of a never-probed dongle, or another process
                    // releasing it) usually clears within tens of ms; retry once before failing.
                    // Only a claim: any other failure got past the claim, where librtlsdr's first
                    // register write resets a dongle that does not answer it ("Resetting
                    // device..."), and a second open would reset it again. The registry bounds the
                    // retries of a dongle that keeps failing (`noteFailure`).
                    Thread.sleep(forTimeInterval: 0.05)
                    d = nil
                    rc = rtlsdr_open(&d, index)
                }
                guard rc == 0, let opened = d else {
                    if RTLSDRDevice.isClaimFailure(rc) {
                        // libusb ACCESS/BUSY: the interface belongs to another process (rtl_tcp,
                        // SDR++, GQRX). The registry marks the dongle held on this error.
                        throw EngineError.deviceHeldByOtherProgram(
                            _descriptor.id.string, radio: _descriptor.model,
                            holder: USBHolder.lookup(serial: _descriptor.serial, driver: _descriptor.driver))
                    }
                    throw EngineError.deviceIO("rtlsdr_open failed: \(rc)", target: _descriptor.id.string)
                }
                // Apply the cached configuration so reopen after replug is transparent. A failure here
                // means the dongle is not usable: release it and surface DEVICE_IO instead of handing
                // out a half-configured device.
                do {
                    try check(rtlsdr_set_sample_rate(opened, UInt32(sampleRate)), "rtlsdr_set_sample_rate")
                    try check(rtlsdr_set_center_freq(opened, UInt32(truncatingIfNeeded: centerHz)), "rtlsdr_set_center_freq")
                    try check(rtlsdr_set_tuner_gain_mode(opened, 0), "rtlsdr_set_tuner_gain_mode")
                } catch {
                    rtlsdr_close(opened)
                    throw error
                }
                dev = opened
                // The handle knows the tuner and its gain table, which the registry's probe may not:
                // a dongle first seen while another program held it was listed without them, and a
                // gain set against an empty table would land on 0 dB. The registry takes the
                // refreshed descriptor when the capture marks the dongle in use.
                let info = RTLSDRDevice.readTuner(opened)
                if let next = RTLSDRDevice.refreshedProbe(probe, tuner: info.name, ranges: info.ranges,
                                                          gainsDB: info.gainsDB) {
                    RTLSDRDevice.logger.info(
                        "\(_descriptor.id.string): the open handle reports \(next.tuner) with \(next.gainsDB.count) gain steps; was \(probe.tuner) with \(probe.gainsDB.count)")
                    applyProbe(next)
                }
            }
        }
    }

    package func close() async {
        await stopStreaming()
        // `descriptor` is one of the accessors that takes `lock`, which is why it is read here and
        // not below: the lock is not recursive, so an accessor called from inside a `withLock` body
        // self-deadlocks, wedging the capture actor awaiting `close()` and every caller behind it.
        // Inside the body, read the stored `_descriptor` and its siblings directly.
        let idString = descriptor.id.string
        withLock {
            // `stopStreaming` gives up after 3 s and leaves the USB thread detached rather than
            // wedging the capture actor behind a stuck libusb loop. When that has happened, `thread`
            // is still recorded and that thread is still inside `rtlsdr_read_async` holding this
            // handle. Closing it here would free the handle underneath a running thread: a
            // use-after-free in libusb, which is not a crash confined to this process -- on macOS it
            // can take the USB controller down and every device on it with it.
            //
            // So leak the handle instead. A leaked handle costs this process a few bytes until it
            // exits; a freed one still in use costs the machine its USB bus.
            if thread != nil {
                RTLSDRDevice.logger.error(
                    "\(idString): USB thread still detached at close; leaking the librtlsdr handle rather than freeing it underneath libusb. The dongle will not be usable again until this process exits.")
                dev = nil
                deliver = nil
                return
            }
            if let d = dev { rtlsdr_close(d) }
            dev = nil
        }
    }

    private func requireDev() throws -> OpaquePointer {
        guard let d = dev else { throw EngineError.deviceDetached(_descriptor.id.string) }
        return d
    }

    package func tune(centerHz hz: UInt64) async throws {
        try withLock {
            guard _descriptor.canTune(hz) else { throw EngineError.freqOutOfRange(hz, target: _descriptor.id.string) }
            let d = try requireDev()
            try check(rtlsdr_set_center_freq(d, UInt32(truncatingIfNeeded: hz)), "rtlsdr_set_center_freq")
            let actual = rtlsdr_get_center_freq(d)
            guard actual != 0 else { throw EngineError.deviceIO("rtlsdr_get_center_freq returned 0", target: _descriptor.id.string) }
            centerHz = UInt64(actual)
        }
    }

    package func setSampleRate(_ hz: UInt64) async throws {
        guard RTLSDRDevice.sampleRates.contains(hz) else {
            throw EngineError.rateUnsupported(hz, target: descriptor.id.string)
        }
        // The dongle needs its buffers reset around a rate change, and the next `startStreaming`
        // restarts the device index at 0, so the caller stops the stream, changes the rate and
        // starts again — that restart is what re-anchors the capture timeline (docs "Timebase").
        // Changing the rate under a live stream would move the timebase with nobody to rebase it.
        try withLock {
            // A detached USB thread may still be invoking `deliver` after `streaming` cleared, so
            // this matches `startStreaming` and refuses until that thread is joined.
            if streaming || thread != nil { throw EngineError.deviceBusy(_descriptor.id.string) }
            let d = try requireDev()
            try check(rtlsdr_set_sample_rate(d, UInt32(hz)), "rtlsdr_set_sample_rate")
            sampleRate = hz
        }
    }

    package func setGain(element: String, value: GainValue) async throws {
        try withLock {
            guard element == "TUNER", let el = _descriptor.gainElement(named: element) else {
                throw EngineError.gainElementUnknown(element, target: _descriptor.id.string)
            }
            let d = try requireDev()
            switch value {
            case .auto:
                try check(rtlsdr_set_tuner_gain_mode(d, 0), "rtlsdr_set_tuner_gain_mode")
                gain = .auto
            case .db(let requested):
                guard el.isKnown else {
                    throw EngineError.gainTableUnknown(requested, model: _descriptor.model, target: _descriptor.id.string)
                }
                let db = el.snapped(requested)
                try check(rtlsdr_set_tuner_gain_mode(d, 1), "rtlsdr_set_tuner_gain_mode")
                try check(rtlsdr_set_tuner_gain(d, Int32((db * 10).rounded())), "rtlsdr_set_tuner_gain")
                gain = .db(db)
            }
        }
    }

    /// Applies one of the descriptor's settable features (`bias_tee`, `direct_sampling`,
    /// `ppm_correction`, `rtl_agc`). `tuner` is read-only. Unknown names → INVALID_ARGUMENT.
    package func setFeature(_ name: String, _ value: FeatureValue) async throws {
        try withLock {
            let d = try requireDev()
            switch (name, value) {
            case ("bias_tee", .flag(let on)):
                try check(rtlsdr_set_bias_tee(d, on ? 1 : 0), "rtlsdr_set_bias_tee")
            case ("direct_sampling", .integer(let mode)):
                guard (0...2).contains(mode) else { throw EngineError.invalidArgument("direct_sampling must be 0, 1 or 2", target: name) }
                try check(rtlsdr_set_direct_sampling(d, Int32(mode)), "rtlsdr_set_direct_sampling")
            case ("ppm_correction", .integer(let ppm)):
                // librtlsdr returns -2 when the value is unchanged; that is not an error.
                let rc = rtlsdr_set_freq_correction(d, Int32(clamping: ppm))
                if rc < 0 && rc != -2 { try check(rc, "rtlsdr_set_freq_correction") }
            case ("rtl_agc", .flag(let on)):
                try check(rtlsdr_set_agc_mode(d, on ? 1 : 0), "rtlsdr_set_agc_mode")
            case ("tuner", _):
                throw EngineError.invalidArgument("feature tuner is read-only", target: name)
            default:
                throw EngineError.invalidArgument("unknown or mistyped feature", target: name)
            }
            features[name] = value
            _descriptor.features = features
        }
    }

    // MARK: Streaming

    package func startStreaming(captureID: CaptureID, deliver: @escaping @Sendable (SampleBuffer, SampleTime) -> Void) async throws {
        let d: OpaquePointer = try withLock {
            if streaming || thread != nil { throw EngineError.deviceBusy(_descriptor.id.string) }
            let d = try requireDev()
            try check(rtlsdr_reset_buffer(d), "rtlsdr_reset_buffer")
            // Stored before the thread exists; the callback reads them without locks.
            self.deliver = deliver
            self.captureID = captureID
            streaming = true
            cancelRequested = false
            setStreamError(nil)
            // Each stream starts the device's own index at 0; the capture timeline rebases onto it.
            runningIndex = 0
            return d
        }
        // An OpaquePointer is not Sendable; the handle crosses to the USB thread as its address.
        let address = UInt(bitPattern: d)
        let t = Thread { [self] in
            self.started.signal()
            // Blocks until rtlsdr_cancel_async; each USB transfer invokes the callback once.
            let rc = rtlsdr_read_async(OpaquePointer(bitPattern: address), RTLSDRDevice.readCallback, Unmanaged.passUnretained(self).toOpaque(), RTLSDRDevice.usbBuffers, RTLSDRDevice.usbBufferBytes)
            self.readAsyncReturned(rc)
            self.joined.signal()
        }
        t.name = "leyline.rtlsdr.\(captureID.string)"
        t.qualityOfService = .userInteractive
        withLock { thread = t }
        t.start()
    }

    /// USB-thread exit: the only legitimate way out of `rtlsdr_read_async` is a cancel we asked for,
    /// so any other return means the stream died regardless of `rc`. In particular a pulled dongle
    /// is handled inside librtlsdr's own libusb callback (`dev_lost = 1` + `rtlsdr_cancel_async`),
    /// which unwinds read_async through its normal cancel path and returns 0 (or an incidental
    /// libusb code). The device clears its streaming state so `stopStreaming`/`setSampleRate`
    /// see that the stream ended, and `streamError` reports it. `thread` stays recorded: the
    /// thread still signals `joined`, and `stopStreaming` (called by the capture on
    /// `.disconnected`) consumes that signal and clears it, keeping the semaphores balanced for the
    /// next start.
    func readAsyncReturned(_ rc: Int32) {
        let died: Bool = withLock {
            guard !cancelRequested else { return false }
            streaming = false
            deliver = nil
            setStreamError(EngineError.deviceIO("rtlsdr_read_async returned unexpectedly (rc \(rc)): device lost", target: _descriptor.id.string))
            RTLSDRDevice.logger.error("rtlsdr_read_async on \(_descriptor.id.string) returned \(rc) without a requested cancel; stream stopped")
            return true
        }
        // Report the loss like a physical unplug so the capture goes `.detached` and clients see it.
        if died { transition(to: .disconnected) }
    }

    /// The error that ended the last stream unexpectedly, if any (cleared by `startStreaming`).
    package var streamError: EngineError? { withLock { _streamError } }
    private var _streamError: EngineError?

    /// Writes `_streamError` from inside an existing critical section. Callers must already hold
    /// `lock`, which is not recursive, so this cannot take it itself; keeping the setter private
    /// keeps that requirement inside this file.
    private func setStreamError(_ error: EngineError?) { _streamError = error }

    /// Cancels the USB stream and joins its thread. The wait for the thread to start, the cancel
    /// loop and the bounded join together can take about 4 s, so they run on a dedicated thread
    /// (`BlockingWork`) rather than parking a cooperative-pool thread every actor shares.
    package func stopStreaming() async {
        let (d, wasStreaming): (OpaquePointer?, Bool) = withLock {
            guard thread != nil, let d = dev else { return (nil, false) }
            cancelRequested = true
            return (d, streaming)
        }
        guard let d else { return }
        // An OpaquePointer is not Sendable; the handle crosses to the worker thread as its address.
        let address = UInt(bitPattern: d)
        try? await BlockingWork.run { [self] in
            guard let d = OpaquePointer(bitPattern: address) else { return }
            cancelAndJoin(d, wasStreaming: wasStreaming)
        }
    }

    /// The blocking half of `stopStreaming`, on a `BlockingWork` thread.
    private func cancelAndJoin(_ d: OpaquePointer, wasStreaming: Bool) {
        if wasStreaming {
            // Wait for the USB thread to be scheduled: rtlsdr_cancel_async is a no-op (returns -2)
            // until rtlsdr_read_async has set RTLSDR_RUNNING on that thread.
            _ = started.wait(timeout: .now() + .seconds(1))
            // Keep cancelling until it takes (bounded, ~1 s) unless the thread exits first.
            var attempts = 0
            while rtlsdr_cancel_async(d) != 0 && attempts < 200 {
                attempts += 1
                if joined.wait(timeout: .now() + .milliseconds(5)) == .success {
                    withLock { streaming = false; thread = nil; deliver = nil }
                    return
                }
            }
        }
        // Never block forever on the join: a stuck libusb thread would otherwise wedge the capture
        // actor and every client behind it. On timeout the thread stays recorded (later starts fail
        // DEVICE_BUSY rather than double-streaming) and the failure is logged.
        if joined.wait(timeout: .now() + .seconds(3)) == .timedOut {
            RTLSDRDevice.logger.error("rtlsdr_read_async on \(descriptor.id.string) did not return after cancel; leaving USB thread detached")
            // Leave `deliver` in place: the USB thread may still read it without the lock; it is cleared
            // when the thread is finally joined by the next stopStreaming.
            withLock { streaming = false }
            return
        }
        withLock { streaming = false; thread = nil; deliver = nil }
    }

    /// librtlsdr async callback. Runs on the USB thread: no allocation, no locks, no concurrency.
    private static let readCallback: rtlsdr_read_async_cb_t = { buf, len, ctx in
        guard let buf, let ctx else { return }
        let device = Unmanaged<RTLSDRDevice>.fromOpaque(ctx).takeUnretainedValue()
        device.onBuffer(buf, Int(len))
    }

    @inline(__always)
    private func onBuffer(_ buf: UnsafeMutablePointer<UInt8>, _ len: Int) {
        guard let cb = deliver else { return }
        let count = len / 2
        let buffer = SampleBuffer(base: UnsafeMutableRawPointer(buf), count: count, format: .cu8)
        cb(buffer, SampleTime(captureID: captureID, sampleIndex: runningIndex))
        runningIndex &+= UInt64(count)
    }
}
